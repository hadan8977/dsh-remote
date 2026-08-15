#!/usr/bin/env bash
# =============================================================================
# dsh-remote — DeepSeek Harness 远程访问一键部署脚本（Paseo relay 式体验）
#
# 用法（在 Ubuntu/Debian 服务器上，以 root 运行）：
#   sudo bash install.sh                            # 快速隧道（零账号零域名）
#   sudo bash install.sh --tunnel-token <token>     # 具名隧道（固定网址，需域名）
#   sudo bash install.sh --tunnel-token <token> --public-url https://dsh.example.com
#
# 架构（服务器零入站端口，客户端零安装）：
#   DSH(127.0.0.1:3080) ← dsh-gateway(127.0.0.1:8080，扫码配对+HMAC 会话)
#        ← cloudflared 主动外连 → https://xxx.trycloudflare.com
#   手机扫码配对（零输入）后长期免登录；新设备随时 dsh-remote pair。
#
# 安全要点：
#   - 一次性配对码（8 字符 / 10 分钟 / 限流），二维码=信任锚（同 Paseo 配对）
#   - 配对后发放 HMAC-SHA256 签名的会话 Cookie（256 位密钥，1 年，可整体吊销）
#   - DSH 全程只监听回环地址；网关强制 Host 头指向回环（复用 DSH 信任栅栏）
#   - systemd 守护 + 5 分钟心跳看门狗，崩溃自动拉起
# =============================================================================
set -Eeuo pipefail

KIT_VERSION="1.0.0"
PORT=3080
GW_PORT=8080
INSTALL_DIR=/opt/dsh-remote
BIN_LINK=/usr/local/bin/dsh-remote
PACKAGE="@deepseek-ai/dsh"
API_KEY_FLAG=""
NO_API_KEY=0

TUNNEL_TOKEN=""
PUBLIC_URL=""

usage() {
  cat <<EOF
用法: sudo bash install.sh [选项]

  --tunnel-token <token>  使用 Cloudflare 具名隧道（固定网址，需域名 + Cloudflare 账号）
  --public-url <url>      具名隧道的对外网址（如 https://dsh.example.com）
  --api-key <sk-...>      安装时写入 DeepSeek API Key（不传则交互询问，--no-api-key 跳过）
  --no-api-key            跳过 API Key 配置
  -h, --help              显示本帮助
EOF
}
while [ $# -gt 0 ]; do
  case "$1" in
    --tunnel-token) TUNNEL_TOKEN="${2:-}"; shift 2 ;;
    --public-url) PUBLIC_URL="${2:-}"; shift 2 ;;
    --api-key) API_KEY_FLAG="${2:-}"; shift 2 ;;
    --no-api-key) NO_API_KEY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$1"; usage; exit 1 ;;
  esac
done

# ---------------------------------------------------------------- helpers ---
c_blue=''; c_green=''; c_yellow=''; c_red=''; c_reset=''
if [ -t 1 ]; then
  c_blue=$'\033[1;34m'; c_green=$'\033[1;32m'
  c_yellow=$'\033[1;33m'; c_red=$'\033[1;31m'; c_reset=$'\033[0m'
fi
say()  { printf '%s[dsh-remote]%s %s\n' "$c_blue" "$c_reset" "$*"; }
ok()   { printf '%s[dsh-remote] ✓%s %s\n' "$c_green" "$c_reset" "$*"; }
warn() { printf '%s[dsh-remote] !%s %s\n' "$c_yellow" "$c_reset" "$*"; }
die()  { printf '%s[dsh-remote] ✗%s %s\n' "$c_red" "$c_reset" "$*" >&2; exit 1; }

# ---------------------------------------------------------- prerequisites ---
if [ "$(id -u)" -ne 0 ]; then
  die "请以 root 运行：sudo bash install.sh"
fi
command -v curl >/dev/null 2>&1 || die "缺少 curl，请先安装：apt-get install -y curl"
command -v apt-get >/dev/null 2>&1 || die "仅支持 Ubuntu / Debian（需要 apt-get）"
command -v systemctl >/dev/null 2>&1 || die "需要 systemd（本套件依赖 systemd 做守护与看门狗）"

if [ -n "${SUDO_USER:-}" ]; then
  SERVICE_USER="$SUDO_USER"
else
  SERVICE_USER="root"
  warn "当前直接以 root 登录，服务将以 root 身份运行（可用但不如专用用户安全）"
fi
SERVICE_HOME=$(getent passwd "$SERVICE_USER" | cut -d: -f6)
[ -n "$SERVICE_HOME" ] || die "找不到用户 $SERVICE_USER 的家目录"

# 重跑保持既有隧道模式（具名隧道用户不用重复传 token）
if [ -z "$TUNNEL_TOKEN" ] && [ -f "${INSTALL_DIR}/tunnel-token.env" ]; then
  TUNNEL_TOKEN=$(sed -n 's/^TUNNEL_TOKEN=//p' "${INSTALL_DIR}/tunnel-token.env")
fi
if [ -z "$PUBLIC_URL" ] && [ -f "${INSTALL_DIR}/url.txt" ]; then
  existing=$(cat "${INSTALL_DIR}/url.txt")
  case "$existing" in https://*.trycloudflare.com*) ;; *) PUBLIC_URL="$existing" ;; esac
fi

# -------------------------------------------------------------- 1. Node.js ---
say "检查 Node.js ..."
need_node=0
if command -v node >/dev/null 2>&1; then
  NODE_MAJOR=$(node -v | sed 's/^v//' | cut -d. -f1)
  if [ "$NODE_MAJOR" -ge 20 ] 2>/dev/null; then
    ok "Node.js 已满足要求：$(node -v)"
  else
    warn "Node.js 版本过旧（$(node -v)），将升级到 22.x"
    need_node=1
  fi
else
  need_node=1
fi
if [ "$need_node" -eq 1 ]; then
  say "安装 Node.js 22.x（NodeSource）..."
  apt-get update -y >/dev/null
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null
  apt-get install -y nodejs >/dev/null
  ok "Node.js 已安装：$(node -v)"
fi
NODE_BIN=$(command -v node)

# ------------------------------------------------------------- 2. DSH -------
say "检查 DeepSeek Harness ..."
if ! command -v dsh >/dev/null 2>&1; then
  say "安装 ${PACKAGE}（npm 全局，可能需要 1-2 分钟）..."
  npm install -g --no-fund --no-audit "$PACKAGE"
fi
DSH_BIN=$(command -v dsh || true)
if [ -z "$DSH_BIN" ]; then
  NPM_PREFIX=$(npm config get prefix 2>/dev/null || echo /usr)
  DSH_BIN="$NPM_PREFIX/bin/dsh"
fi
[ -x "$DSH_BIN" ] || die "安装后仍找不到 dsh 可执行文件（查找路径：$DSH_BIN）。请手动检查 npm install -g @deepseek-ai/dsh"
ok "DeepSeek Harness：$("$DSH_BIN" --version 2>/dev/null || echo $DSH_BIN)"

mkdir -p "$INSTALL_DIR/codes" "$INSTALL_DIR/dsh-home"
chmod 700 "$INSTALL_DIR/codes"
chown "$SERVICE_USER" "$INSTALL_DIR/dsh-home"
[ -f "$INSTALL_DIR/session-epoch" ] || echo 1 > "$INSTALL_DIR/session-epoch"
echo "$KIT_VERSION" > "$INSTALL_DIR/kit-version"

# ----------------------------------------------------------- 3. systemd -----
say "写入 systemd 守护单元 ..."
cat > /etc/systemd/system/dsh-web.service <<EOF
[Unit]
Description=DeepSeek Harness Web GUI (dsh web)
Documentation=https://github.com/deepseek-ai/deepseek-harness
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Environment=HOME=${SERVICE_HOME}
Environment=DSH_HOME=${INSTALL_DIR}/dsh-home
ExecStart=${DSH_BIN} --profile web
Restart=always
RestartSec=3
TimeoutStopSec=20

[Install]
WantedBy=multi-user.target
EOF

# ----------------------------------------------------------- 4. 安全网关 ----
say "部署安全网关（扫码配对 + HMAC 会话）..."
cat > "${INSTALL_DIR}/gateway.js" <<'EOF'
#!/usr/bin/env node
'use strict';
// =============================================================================
// dsh-gateway — security gateway for remote DSH access (Paseo-style QR pairing)
// + PWA + device management
//
// Listens on 127.0.0.1:8080:
//   1. Pairing: one-time code (8 chars / 10 min / rate limited) -> device ->
//      long-lived session cookie
//   2. Sessions: HMAC-SHA256 signed (256-bit key / 1 year), per-device and
//      global revocation
//   3. Device admin page: /devices (paired devices only): list, revoke one,
//      issue a new pairing code
//   4. Audit: audit.log records pairing / revocation / rate limiting / invalid
//      sessions (sanitized — no codes or cookie contents)
//   5. Reverse proxy: HTTP and WebSocket passthrough to 127.0.0.1:3080 (DSH)
//   6. PWA: manifest / icons / iOS metadata injected into the index page;
//      /__health returns JSON
//
// Zero third-party dependencies (Node built-ins only).
// Test overrides via env: DSH_REMOTE_DIR, DSH_REMOTE_UPSTREAM(host:port).
// =============================================================================
const http = require('http');
const crypto = require('crypto');
const net = require('net');
const fs = require('fs');
const path = require('path');
const zlib = require('zlib');

const PORT = 8080;
const UPSTREAM = (() => {
  const raw = process.env.DSH_REMOTE_UPSTREAM || '127.0.0.1:3080';
  const i = raw.lastIndexOf(':');
  return { host: raw.slice(0, i), port: Number(raw.slice(i + 1)) };
})();
const DIR = process.env.DSH_REMOTE_DIR || '/opt/dsh-remote';
const KIT_VERSION = process.env.DSH_REMOTE_VERSION || '1.0.0';
const KEY_FILE = path.join(DIR, 'gateway-key');
const CODES_DIR = path.join(DIR, 'codes');
const EPOCH_FILE = path.join(DIR, 'session-epoch');
const DEVICES_FILE = path.join(DIR, 'devices.json');
const AUDIT_FILE = path.join(DIR, 'audit.log');
const COOKIE_NAME = 'dsh_session';
const CODE_TTL_MS = 10 * 60 * 1000;
const SESSION_TTL_MS = 365 * 24 * 3600 * 1000;
const MAX_FAILS = 5;
const FAIL_WINDOW_MS = 5 * 60 * 1000;
const LASTSEEN_MIN_MS = 60 * 1000; // persist lastSeen at most once per minute per device
const HOP_HEADERS = new Set(['connection', 'keep-alive', 'proxy-authenticate',
  'proxy-authorization', 'te', 'trailers', 'transfer-encoding', 'upgrade',
  'content-length', 'content-encoding']);

// ------------------------------------------------------------- key & epoch --
if (!fs.existsSync(KEY_FILE)) {
  fs.writeFileSync(KEY_FILE, crypto.randomBytes(32), { mode: 0o600 });
}
const KEY = fs.readFileSync(KEY_FILE);
if (KEY.length !== 32) { console.error('gateway: gateway-key must be 32 bytes'); process.exit(1); }
if (!fs.existsSync(EPOCH_FILE)) fs.writeFileSync(EPOCH_FILE, '1\n');
function epoch() {
  try { return Number(fs.readFileSync(EPOCH_FILE, 'utf8').trim()) || 0; } catch { return 0; }
}
function hmacHex(s) { return crypto.createHmac('sha256', KEY).update(s).digest('hex'); }

// ------------------------------------------------------------------ devices --
let devicesCache = null; let devicesMtime = 0;
function readDevices() {
  try {
    const st = fs.statSync(DEVICES_FILE);
    if (devicesCache === null || st.mtimeMs !== devicesMtime) {
      devicesCache = JSON.parse(fs.readFileSync(DEVICES_FILE, 'utf8'));
      devicesMtime = st.mtimeMs;
    }
    return devicesCache;
  } catch { return []; }
}
function writeDevices(list) {
  fs.writeFileSync(DEVICES_FILE, JSON.stringify(list, null, 2));
  devicesCache = list; devicesMtime = fs.statSync(DEVICES_FILE).mtimeMs;
}
function addDevice(label) {
  const list = readDevices();
  const dev = {
    id: crypto.randomBytes(6).toString('hex'),
    label: String(label || 'Device').slice(0, 32) || 'Device',
    created: Date.now(), lastSeen: Date.now(), active: true,
  };
  list.push(dev);
  writeDevices(list);
  return dev;
}
function touchDevice(id) {
  const list = readDevices();
  const dev = list.find((d) => d.id === id);
  if (!dev) return;
  if (Date.now() - dev.lastSeen < LASTSEEN_MIN_MS) return;
  dev.lastSeen = Date.now();
  writeDevices(list);
}
function deviceActive(id) {
  return readDevices().some((d) => d.id === id && d.active === true);
}

// ------------------------------------------------------------------- audit ---
function audit(event, extra) {
  try {
    fs.appendFileSync(AUDIT_FILE, JSON.stringify({ ts: Date.now(), event, ...extra }) + '\n');
  } catch { /* audit failure must never break the gate */ }
}

// ------------------------------------------------------------------ session --
function makeCookie(deviceId) {
  const exp = Date.now() + SESSION_TTL_MS;
  const rnd = crypto.randomBytes(12).toString('hex');
  const ep = epoch();
  const payload = `${exp}.${rnd}.${ep}.${deviceId}`;
  return `${payload}.${hmacHex(payload)}`;
}
function verifyCookie(raw) {
  let val = '';
  for (const part of String(raw || '').split(';')) {
    const t = part.trim();
    if (t.startsWith(COOKIE_NAME + '=')) { val = t.slice(COOKIE_NAME.length + 1); break; }
  }
  if (!val) return { ok: false };
  const m = /^(\d+)\.([0-9a-f]{24})\.(\d+)\.([0-9a-f]{12})\.([0-9a-f]{64})$/.exec(val);
  if (!m) return { ok: false };
  const [, exp, rnd, ep, deviceId, sig] = m;
  if (Date.now() > Number(exp)) return { ok: false };
  if (Number(ep) !== epoch()) return { ok: false };
  const a = Buffer.from(sig, 'hex');
  const b = Buffer.from(hmacHex(`${exp}.${rnd}.${ep}.${deviceId}`), 'hex');
  if (!(a.length === b.length && crypto.timingSafeEqual(a, b))) return { ok: false };
  if (!deviceActive(deviceId)) return { ok: false, revoked: deviceId };
  touchDevice(deviceId);
  return { ok: true, deviceId };
}
function cookieHeader(deviceId, forwardedProto) {
  // Add Secure over the HTTPS tunnel (defense in depth: the browser will not send the cookie over plain HTTP)
  const secure = String(forwardedProto || '').toLowerCase().startsWith('https') ? '; Secure' : '';
  return `${COOKIE_NAME}=${makeCookie(deviceId)}; Path=/; HttpOnly; SameSite=Lax; Max-Age=${Math.floor(SESSION_TTL_MS / 1000)}${secure}`;
}

// ---------------------------------------------------------------- codes ------
function codeHash(code) {
  return crypto.createHash('sha256').update(String(code).toUpperCase().replace(/[^A-Z0-9]/g, '')).digest('hex');
}
function consumeCode(code) {
  const file = path.join(CODES_DIR, codeHash(code) + '.code');
  try {
    const exp = Number(fs.readFileSync(file, 'utf8').trim());
    if (Date.now() > exp) { fs.unlinkSync(file); return false; }
    fs.unlinkSync(file);
    return true;
  } catch { return false; }
}

// ------------------------------------------------------------- rate limiting --
const fails = new Map();
const throttled = new Map(); // ip -> last audit ts (invalid-cookie audit throttling)
// Real client IP: the gateway binds loopback only, so the only thing that can connect is the local cloudflared; the Cloudflare
// edge writes the real IP into CF-Connecting-IP before forwarding to loopback, so the header is trustworthy (otherwise every remote
// request would appear as 127.0.0.1 and per-IP rate limiting and auditing would be useless). Falls back to the socket address for direct local debugging.
function clientIp(req) {
  const raw = req.headers['cf-connecting-ip'];
  const v = Array.isArray(raw) ? raw[0] : raw;
  if (typeof v === 'string' && v !== '' && /^[0-9a-fA-F:.]{7,45}$/.test(v)) return v;
  return req.socket.remoteAddress || 'unknown';
}
function tooManyFails(ip) {
  const rec = fails.get(ip);
  return !!rec && (Date.now() - rec.ts < FAIL_WINDOW_MS) && rec.n >= MAX_FAILS;
}
function recordFail(ip) {
  const now = Date.now();
  const rec = fails.get(ip);
  if (!rec || now - rec.ts >= FAIL_WINDOW_MS) {
    if (fails.size > 4096) { // bound the table: a public IP space must not grow it without limit
      for (const key of fails.keys()) {
        const r = fails.get(key);
        if (!r || now - r.ts >= FAIL_WINDOW_MS) fails.delete(key);
        if (fails.size <= 2048) break;
      }
    }
    fails.set(ip, { ts: now, n: 1 });
  } else rec.n++;
}
function clearFails(ip) { fails.delete(ip); }

// ------------------------------------------------------------- login page ----
const LOGIN_HTML = `<!doctype html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>DeepSeek Harness · Pairing</title>
<style>
  body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;
       background:#0f1115;color:#e6e8ec;font-family:-apple-system,'Segoe UI',Roboto,'PingFang SC','Microsoft YaHei',sans-serif}
  .card{background:#171a21;border:1px solid #262b36;border-radius:16px;padding:32px 28px;
        width:min(92vw,360px);text-align:center;box-shadow:0 8px 40px rgba(0,0,0,.4)}
  h1{font-size:20px;margin:0 0 6px}
  p{color:#9aa3b2;font-size:14px;margin:0 0 22px;line-height:1.6}
  input{width:100%;box-sizing:border-box;background:#0f1115;border:1px solid #333a48;
        border-radius:10px;color:#fff;font-size:22px;letter-spacing:6px;text-align:center;
        padding:14px 10px;text-transform:uppercase;outline:none}
  input:focus{border-color:#4d6bfe}
  button{margin-top:14px;width:100%;background:#4d6bfe;border:0;border-radius:10px;
         color:#fff;font-size:16px;padding:13px 0;cursor:pointer}
  button:active{opacity:.85}
  .err{color:#ff6b6b;font-size:13px;margin-top:12px;min-height:18px}
  .hint{margin-top:18px;color:#5b6472;font-size:12px;line-height:1.7}
</style></head><body>
<div class="card">
  <h1>DeepSeek Harness</h1>
  <p>Run <b>dsh-remote pair</b> on the server to get a pairing code,<br>then enter it below to start.</p>
  <form id="f" method="post" action="/login" autocomplete="off">
    <input id="c" name="code" placeholder="XXXXXXXX" maxlength="10" autocapitalize="characters" inputmode="text">
    <button type="submit">Connect</button>
    <div class="err" id="e"></div>
  </form>
  <div class="hint">No camera? Paste the full invite link (ends with<br><code>?code=…</code>) into your browser to pair instantly —<br>or type the 8-character code above.<br><br>After pairing, tap <b>Add to Home Screen</b> to use it like an app.</div>
</div>
<script>
  var p = new URLSearchParams(location.search);
  if (p.has('code')) {
    document.getElementById('c').value = p.get('code');
    document.getElementById('f').submit();
  } else if (p.has('bad')) {
    document.getElementById('e').textContent = 'Invalid or expired code — request a new one';
  }
</script>
</body></html>`;

// ------------------------------------------------------------ devices page ---
function devicesPage(url, devices) {
  const rows = devices.map((d) => `
    <tr>
      <td>${escapeHtml(d.label)}</td>
      <td><code>${escapeHtml(d.id)}</code></td>
      <td>${d.active ? 'active' : '<span style="color:#ff6b6b">revoked</span>'}</td>
      <td>${new Date(d.lastSeen).toLocaleString()}</td>
      <td>${d.active ? `<form method="post" action="/devices/revoke" style="display:inline">
          <input type="hidden" name="id" value="${escapeHtml(d.id)}">
          <button class="mini danger" type="submit">Revoke</button></form>` : '—'}</td>
    </tr>`).join('');
  return `<!doctype html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>DSH · Devices</title>
<style>
  body{margin:0;min-height:100vh;background:#0f1115;color:#e6e8ec;
       font-family:-apple-system,'Segoe UI',Roboto,'PingFang SC','Microsoft YaHei',sans-serif}
  .wrap{max-width:640px;margin:0 auto;padding:28px 16px}
  h1{font-size:20px;margin:0 0 4px}
  .sub{color:#9aa3b2;font-size:13px;margin:0 0 20px}
  .card{background:#171a21;border:1px solid #262b36;border-radius:14px;padding:20px;margin-bottom:16px}
  table{width:100%;border-collapse:collapse;font-size:14px}
  th,td{text-align:left;padding:10px 8px;border-bottom:1px solid #232936}
  th{color:#9aa3b2;font-weight:500;font-size:12px}
  code{background:#0f1115;border:1px solid #232936;border-radius:6px;padding:2px 6px;font-size:12px}
  button{background:#4d6bfe;border:0;border-radius:8px;color:#fff;padding:10px 18px;font-size:14px;cursor:pointer}
  button.mini{padding:5px 12px;font-size:12px}
  button.danger{background:#b3261e}
  .code{font-size:26px;letter-spacing:6px;color:#7c9cff;margin:12px 0}
  .note{color:#5b6472;font-size:12px;line-height:1.7;margin-top:8px}
</style></head><body>
<div class="wrap">
  <h1>DeepSeek Harness · Devices</h1>
  <p class="sub">URL: <code>${escapeHtml(url)}</code> | Opening this page means you are a paired device</p>
  <div class="card">
    <h1 style="font-size:15px">Add a device</h1>
    <form method="post" action="/devices/newcode">
      <label style="font-size:13px;color:#9aa3b2">Device name (e.g. iPhone, Office PC)</label><br>
      <input name="label" placeholder="iPhone" maxlength="32"
             style="margin-top:6px;width:60%;background:#0f1115;border:1px solid #333a48;border-radius:8px;color:#fff;padding:10px 12px;font-size:14px">
      <button type="submit" style="margin-left:8px">Generate code</button>
    </form>
  </div>
  <div class="card">
    <h1 style="font-size:15px">Paired devices</h1>
    <table><tr><th>Name</th><th>ID</th><th>Status</th><th>Last seen</th><th></th></tr>${rows || '<tr><td colspan="5" style="color:#5b6472">No devices yet</td></tr>'}</table>
    <p class="note">Revoking a device takes effect immediately. If you lose a phone, revoke it here or run sudo dsh-remote revoke to revoke everything.</p>
  </div>
</div>
</body></html>`;
}
function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

// --------------------------------------------------------------- PWA icons ---
const CRC_TABLE = (() => {
  const t = new Int32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    t[n] = c;
  }
  return t;
})();
function crc32(buf) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xFF] ^ (c >>> 8);
  return (c ^ 0xFFFFFFFF) >>> 0;
}
function pngChunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const body = Buffer.concat([Buffer.from(type, 'ascii'), data]);
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(body), 0);
  return Buffer.concat([len, body, crc]);
}
function makeIcon(size) {
  const cx = size / 2, cy = size / 2;
  const half = size * 0.26;
  const radius = size * 0.10;
  const dotR = size * 0.048;
  const barW = size * 0.30, barH = size * 0.085, barR = barH / 2;
  const rows = [];
  for (let y = 0; y < size; y++) {
    const row = Buffer.alloc(1 + size * 4);
    row[0] = 0;
    for (let x = 0; x < size; x++) {
      const o = 1 + x * 4;
      const t = (x + y) / (2 * size);
      let R = Math.round(11 + t * 30), G = Math.round(15 + t * 41), B = Math.round(27 + t * 66);
      const inSquare = (dx, dy, hw) => Math.abs(dx) <= hw && Math.abs(dy) <= hw;
      let inRounded = inSquare(x - cx, y - cy, half);
      if (inRounded) {
        const ax = Math.abs(x - cx) - (half - radius);
        const ay = Math.abs(y - cy) - (half - radius);
        if (ax > 0 && ay > 0 && ax * ax + ay * ay > radius * radius) inRounded = false;
      }
      if (inRounded) {
        const dx = x - cx, dy = y - cy;
        const inDot = (dotCx, dotCy) => {
          const ddx = dx - dotCx, ddy = dy - dotCy;
          return ddx * ddx + ddy * ddy <= dotR * dotR;
        };
        const inBar = Math.abs(dx) <= barW / 2 && Math.abs(dy - half * 0.42) <= barH / 2;
        if (inDot(-half * 0.30, -half * 0.32) || inDot(half * 0.30, -half * 0.32) || inBar) {
          R = 236; G = 240; B = 255;
        } else {
          R = 77; G = 107; B = 254;
        }
      }
      row[o] = R; row[o + 1] = G; row[o + 2] = B; row[o + 3] = 255;
    }
    rows.push(row);
  }
  const raw = Buffer.concat(rows);
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(size, 0);
  ihdr.writeUInt32BE(size, 4);
  ihdr[8] = 8; ihdr[9] = 6; ihdr[10] = 0; ihdr[11] = 0; ihdr[12] = 0;
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
    pngChunk('IHDR', ihdr),
    pngChunk('IDAT', zlib.deflateSync(raw, { level: 9 })),
    pngChunk('IEND', Buffer.alloc(0)),
  ]);
}
const ICONS = { 'icon-192.png': makeIcon(192), 'icon-512.png': makeIcon(512), 'icon-180.png': makeIcon(180) };

const MANIFEST = JSON.stringify({
  name: 'DeepSeek Harness',
  short_name: 'DSH',
  description: 'DeepSeek Harness Remote Console',
  start_url: '/',
  display: 'standalone',
  background_color: '#0d1322',
  theme_color: '#0d1322',
  icons: [
    { src: '/pwa/icon-192.png', sizes: '192x192', type: 'image/png', purpose: 'any' },
    { src: '/pwa/icon-512.png', sizes: '512x512', type: 'image/png', purpose: 'any' },
  ],
}, null, 2);

const PWA_HEAD_INJECT = `
<link rel="manifest" href="/pwa/manifest.webmanifest">
<link rel="icon" type="image/png" href="/pwa/icon-192.png">
<link rel="apple-touch-icon" href="/pwa/icon-180.png">
<meta name="theme-color" content="#0d1322">
<meta name="mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="apple-mobile-web-app-title" content="DSH">`;

// ------------------------------------------------------------- proxy utils ---
function stripHop(headers) {
  const out = {};
  for (const [k, v] of Object.entries(headers)) {
    if (!HOP_HEADERS.has(String(k).toLowerCase())) out[k] = v;
  }
  out.host = `${UPSTREAM.host}:${UPSTREAM.port}`;
  return out;
}
function proxyRequest(req, res) {
  const preq = http.request({
    host: UPSTREAM.host, port: UPSTREAM.port,
    method: req.method, path: req.url,
    headers: stripHop(req.headers),
  }, (pres) => {
    res.writeHead(pres.statusCode || 502, stripHop(pres.headers));
    pres.pipe(res);
  });
  preq.on('error', () => {
    if (!res.headersSent) { res.writeHead(502, { 'content-type': 'text/plain' }); res.end('upstream unavailable'); }
    else res.destroy();
  });
  req.pipe(preq);
}
function proxyIndexWithPwa(req, res) {
  const h = stripHop(req.headers);
  h.accept = 'text/html';
  const preq = http.request({
    host: UPSTREAM.host, port: UPSTREAM.port,
    method: req.method, path: req.url, headers: h,
  }, (pres) => {
    const chunks = [];
    pres.on('data', (c) => chunks.push(c));
    pres.on('end', () => {
      let html = Buffer.concat(chunks).toString('utf8');
      if (html.includes('<head>')) {
        html = html.replace('<head>', '<head>' + PWA_HEAD_INJECT);
      } else if (html.includes('</head>')) {
        html = html.replace('</head>', PWA_HEAD_INJECT + '</head>');
      } else {
        html = PWA_HEAD_INJECT + html;
      }
      const body = Buffer.from(html, 'utf8');
      const headers = stripHop(pres.headers);
      headers['content-length'] = String(body.length);
      res.writeHead(pres.statusCode || 200, headers);
      res.end(body);
    });
  });
  preq.on('error', () => {
    if (!res.headersSent) { res.writeHead(502, { 'content-type': 'text/plain' }); res.end('upstream unavailable'); }
    else res.destroy();
  });
  req.pipe(preq);
}

// ------------------------------------------------------------ url & helpers --
function currentUrl() {
  try { return fs.readFileSync(path.join(DIR, 'url.txt'), 'utf8').trim(); } catch { return ''; }
}

// ----------------------------------------------------------------- server ----
const server = http.createServer((req, res) => {
  const ip = clientIp(req);
  const url = new URL(req.url, 'http://gateway.local');
  const auth = verifyCookie(req.headers.cookie || '');
  const urlText = currentUrl();

  // health check (JSON, for the watchdog and ops CLI)
  if (url.pathname === '/__health') {
    res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' });
    res.end(JSON.stringify({ ok: true, service: 'dsh-gateway', version: KIT_VERSION }));
    return;
  }
  // PWA static assets (public, no pairing required)
  if (url.pathname === '/pwa/manifest.webmanifest') {
    res.writeHead(200, { 'content-type': 'application/manifest+json', 'cache-control': 'no-store' });
    res.end(MANIFEST);
    return;
  }
  if (url.pathname === '/apple-touch-icon.png') {
    res.writeHead(200, { 'content-type': 'image/png', 'cache-control': 'max-age=86400' });
    res.end(ICONS['icon-180.png']);
    return;
  }
  const iconMatch = /^\/pwa\/icon-(\d+)\.png$/.exec(url.pathname);
  if (iconMatch && ICONS[`icon-${iconMatch[1]}.png`]) {
    res.writeHead(200, { 'content-type': 'image/png', 'cache-control': 'max-age=86400' });
    res.end(ICONS[`icon-${iconMatch[1]}.png`]);
    return;
  }

  // ---- device admin page (paired session required) ----
  if (url.pathname === '/devices' && req.method === 'GET') {
    if (!auth.ok) { res.writeHead(302, { location: '/login' }); res.end(); return; }
    res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' });
    res.end(devicesPage(urlText || '(unknown)', readDevices()));
    return;
  }
  if (url.pathname === '/devices/newcode' && req.method === 'POST') {
    if (!auth.ok) { res.writeHead(403); res.end('forbidden'); return; }
    let body = '';
    req.on('data', (c) => { body += c; if (body.length > 512) req.destroy(); });
    req.on('end', () => {
      const label = decodeURIComponent(String(body).replace(/^label=/, '').replace(/\+/g, ' ').trim()).slice(0, 32) || 'New device';
      const code = Array.from(crypto.randomBytes(8)).map((b) => 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'[b % 32]).join('');
      const exp = Date.now() + CODE_TTL_MS;
      fs.writeFileSync(path.join(CODES_DIR, codeHash(code) + '.code'), String(exp));
      audit('code-issued', { ip, byDevice: auth.deviceId, label });
      const inviteLink = `${urlText || ''}?code=${code}&label=${encodeURIComponent(label)}`;
      res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' });
      res.end(`<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Pairing code</title><style>body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0f1115;color:#e6e8ec;font-family:-apple-system,'Segoe UI',Roboto,'PingFang SC','Microsoft YaHei',sans-serif}
.card{background:#171a21;border:1px solid #262b36;border-radius:16px;padding:32px 28px;width:min(92vw,400px);text-align:center}
h1{font-size:18px;margin:0 0 6px}p{color:#9aa3b2;font-size:13px;line-height:1.7;margin:0 0 14px}
.code{font-size:28px;letter-spacing:8px;color:#7c9cff;margin:14px 0}
input.link{width:100%;box-sizing:border-box;background:#0f1115;border:1px solid #333a48;border-radius:8px;color:#9aa3b2;font-size:11px;padding:9px 10px;margin:8px 0;text-align:center}
button{background:#4d6bfe;border:0;border-radius:8px;color:#fff;padding:9px 16px;font-size:13px;cursor:pointer;margin-top:6px}
.note{color:#5b6472;font-size:12px;line-height:1.7;margin-top:12px}a{color:#4d6bfe}</style></head><body>
<div class="card"><h1>Pairing code for a new device</h1>
<p>Device: ${escapeHtml(label)}<br>Valid for 10 minutes, single use.</p>
<div class="code">${escapeHtml(code.replace(/(.{4})/, '$1-'))}</div>
<p><b>Option A — scan:</b> scan the QR printed by<br><code>sudo dsh-remote pair</code> on the server.<br>
<b>Option B — copy &amp; paste:</b> send the invite link below<br>to the new device and open it there.</p>
<input class="link" id="link" readonly value="${escapeHtml(inviteLink)}">
<button id="cp" onclick="copyLink()">Copy invite link</button>
<div class="note"><a href="/devices">Back to devices</a></div>
</div><script>
function copyLink(){
  var t=document.getElementById('link').value;
  var done=function(){var b=document.getElementById('cp');b.textContent='Copied!';};
  if(navigator.clipboard&&navigator.clipboard.writeText){navigator.clipboard.writeText(t).then(done);}
  else{var ta=document.getElementById('link');ta.focus();ta.select();try{document.execCommand('copy');done();}catch(e){}}
}
</script></body></html>`);
    });
    return;
  }
  if (url.pathname === '/devices/revoke' && req.method === 'POST') {
    if (!auth.ok) { res.writeHead(403); res.end('forbidden'); return; }
    let body = '';
    req.on('data', (c) => { body += c; if (body.length > 256) req.destroy(); });
    req.on('end', () => {
      const id = decodeURIComponent(String(body).replace(/^id=/, '').trim());
      const list = readDevices();
      const dev = list.find((d) => d.id === id);
      if (dev) {
        dev.active = false;
        writeDevices(list);
        audit('device-revoked', { ip, byDevice: auth.deviceId, device: id, label: dev.label });
      }
      res.writeHead(302, { location: '/devices' });
      res.end();
    });
    return;
  }

  // pairing-code entry (GET ?code=…&label=…, scan-direct)
  if (url.searchParams.has('code')) {
    const code = url.searchParams.get('code');
    const label = (url.searchParams.get('label') || 'New device').slice(0, 32);
    if (tooManyFails(ip)) { res.writeHead(429, { 'content-type': 'text/plain' }); res.end('too many attempts'); audit('rate-limited', { ip }); return; }
    if (consumeCode(code)) {
      clearFails(ip);
      const dev = addDevice(label);
      audit('paired', { ip, device: dev.id, label });
      res.writeHead(302, { location: '/', 'set-cookie': cookieHeader(dev.id, req.headers['x-forwarded-proto']),
        'cache-control': 'no-store', 'content-type': 'text/html' });
      res.end('paired, redirecting…');
    } else {
      recordFail(ip);
      audit('pair-failed', { ip });
      res.writeHead(302, { location: '/login?bad=1', 'cache-control': 'no-store' });
      res.end();
    }
    return;
  }

  // login page
  if (url.pathname === '/login' && req.method === 'GET') {
    res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store',
      'x-content-type-options': 'nosniff', 'referrer-policy': 'no-referrer' });
    res.end(LOGIN_HTML);
    return;
  }
  if (url.pathname === '/login' && req.method === 'POST') {
    if (tooManyFails(ip)) { res.writeHead(429); res.end('too many attempts'); return; }
    let body = '';
    req.on('data', (c) => { body += c; if (body.length > 256) req.destroy(); });
    req.on('end', () => {
      const code = decodeURIComponent(String(body).replace(/^code=/, '').trim());
      if (consumeCode(code)) {
        clearFails(ip);
        const dev = addDevice('Web login');
        audit('paired', { ip, device: dev.id, label: 'Web login' });
        res.writeHead(302, { location: '/', 'set-cookie': cookieHeader(dev.id, req.headers['x-forwarded-proto']), 'cache-control': 'no-store' });
        res.end();
      } else {
        recordFail(ip);
        audit('pair-failed', { ip });
        res.writeHead(302, { location: '/login?bad=1', 'cache-control': 'no-store' });
        res.end();
      }
    });
    return;
  }

  // everything else: verify the session cookie first
  if (auth.ok) {
    if (req.method === 'GET' && (url.pathname === '/' || url.pathname === '/index.html')) {
      proxyIndexWithPwa(req, res);
    } else {
      proxyRequest(req, res);
    }
    return;
  }
  if (auth.revoked) {
    const last = throttled.get(ip) || 0;
    if (Date.now() - last > FAIL_WINDOW_MS) {
      throttled.set(ip, Date.now());
      audit('revoked-session', { ip, device: auth.revoked });
    }
  }
  res.writeHead(302, { location: '/login', 'cache-control': 'no-store' });
  res.end();
});

// WebSocket upgrade
server.on('upgrade', (req, socket, head) => {
  const auth = verifyCookie(req.headers.cookie || '');
  if (!auth.ok) {
    socket.write('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n');
    socket.destroy();
    return;
  }
  const target = net.connect(UPSTREAM.port, UPSTREAM.host, () => {
    let headStr = `${req.method} ${req.url} HTTP/1.1\r\n`;
    for (const [k, v] of Object.entries(stripHop(req.headers))) {
      headStr += `${k}: ${Array.isArray(v) ? v.join(', ') : v}\r\n`;
    }
    headStr += '\r\n';
    target.write(headStr);
    if (head && head.length) target.write(head);
    socket.pipe(target);
    target.pipe(socket);
  });
  target.on('error', () => socket.destroy());
  socket.on('error', () => target.destroy());
});

server.listen(PORT, '127.0.0.1', () => {
  console.log(`dsh-gateway v${KIT_VERSION} listening on 127.0.0.1:${PORT} → ${UPSTREAM.host}:${UPSTREAM.port}`);
});

EOF
cat > /etc/systemd/system/dsh-gateway.service <<EOF
[Unit]
Description=dsh-gateway: pairing + session auth in front of DSH
After=dsh-web.service

[Service]
Type=simple
User=${SERVICE_USER}
ExecStart=${NODE_BIN} ${INSTALL_DIR}/gateway.js
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

# 网关与 dsh-web 同用户运行；状态文件统一归该用户所有（含旧版 root 文件的迁移）
chown -R "$SERVICE_USER" "${INSTALL_DIR}/codes" "${INSTALL_DIR}/gateway-key" \
  "${INSTALL_DIR}/session-epoch" "${INSTALL_DIR}/devices.json" \
  "${INSTALL_DIR}/audit.log" "${INSTALL_DIR}/notify.json" 2>/dev/null || true
ok "安全网关已部署（以 ${SERVICE_USER} 运行，与 DSH 同用户）"

# ---------------------------------------------------------- 5. cloudflared --
if ! command -v cloudflared >/dev/null 2>&1; then
  say "安装 cloudflared ..."
  ARCH=$(dpkg --print-architecture)
  case "$ARCH" in amd64|arm64) ;; *) die "不支持的架构：$ARCH" ;; esac
  curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}.deb" -o /tmp/cloudflared.deb
  apt-get install -y /tmp/cloudflared.deb >/dev/null
fi
CLOUDFLARED_BIN=$(command -v cloudflared)

if [ -n "$TUNNEL_TOKEN" ]; then
  printf 'TUNNEL_TOKEN=%s\n' "$TUNNEL_TOKEN" > "${INSTALL_DIR}/tunnel-token.env"
  chmod 600 "${INSTALL_DIR}/tunnel-token.env"
  cat > /etc/systemd/system/dsh-tunnel.service <<EOF
[Unit]
Description=cloudflared named tunnel for DSH
After=network-online.target dsh-gateway.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${INSTALL_DIR}/tunnel-token.env
ExecStart=${CLOUDFLARED_BIN} tunnel --no-autoupdate run --logfile ${INSTALL_DIR}/cloudflared.log
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
else
  cat > /etc/systemd/system/dsh-tunnel.service <<EOF
[Unit]
Description=cloudflared quick tunnel for DSH
After=network-online.target dsh-gateway.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=${CLOUDFLARED_BIN} tunnel --no-autoupdate --url http://127.0.0.1:${GW_PORT} --logfile ${INSTALL_DIR}/cloudflared.log
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
fi

systemctl daemon-reload
systemctl enable dsh-web.service dsh-gateway.service dsh-tunnel.service >/dev/null 2>&1
systemctl restart dsh-web.service dsh-gateway.service dsh-tunnel.service
ok "DSH + 网关 + 隧道已启动（均开机自启、崩溃自动重启）"

# ----------------------------------------------------------- 6. watchdog ----
cat > "${INSTALL_DIR}/watchdog.sh" <<'EOF'
#!/usr/bin/env bash
# dsh-remote 心跳看门狗：每 5 分钟由 dsh-watch.timer 触发。
# DSH / 网关异常 → 自动重启对应服务（带 5 分钟防重启风暴护栏）。
set -u
PORT=3080
GW_PORT=8080
GUARD=/var/tmp/dsh-watch.last-restart
MIN_INTERVAL=300

log() { logger -t dsh-watch "$*"; }

ok_dsh=0
ok_gw=0
curl -fsS --max-time 10 "http://127.0.0.1:${PORT}/" >/dev/null 2>&1 && ok_dsh=1
curl -fsS --max-time 10 "http://127.0.0.1:${GW_PORT}/__health" >/dev/null 2>&1 && ok_gw=1

restart_unit() {
  unit="$1"
  now=$(date +%s)
  last=0
  [ -f "$GUARD" ] && last=$(cat "$GUARD" 2>/dev/null || echo 0)
  if [ $(( now - last )) -lt "$MIN_INTERVAL" ]; then
    log "${unit} 异常，但距上次自动重启不足 ${MIN_INTERVAL}s，本次跳过（等待 systemd 自行恢复）"
    return 1
  fi
  echo "$now" > "$GUARD"
  log "${unit} 异常，自动重启"
  systemctl restart "$unit" 2>&1 | logger -t dsh-watch || true
}

if [ "$ok_dsh" -eq 1 ] && [ "$ok_gw" -eq 1 ]; then
  exit 0
fi

if [ "$ok_dsh" -ne 1 ]; then
  restart_unit dsh-web.service
  exit 1
fi

if [ "$ok_gw" -ne 1 ]; then
  restart_unit dsh-gateway.service
  exit 1
fi

EOF
chmod +x "${INSTALL_DIR}/watchdog.sh"

cat > /etc/systemd/system/dsh-watch.service <<EOF
[Unit]
Description=DeepSeek Harness watchdog (health check + auto restart)

[Service]
Type=oneshot
ExecStart=${INSTALL_DIR}/watchdog.sh
EOF
cat > /etc/systemd/system/dsh-watch.timer <<EOF
[Unit]
Description=Run DeepSeek Harness watchdog every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now dsh-watch.timer >/dev/null 2>&1
ok "心跳看门狗已启用（每 5 分钟一次）"

# ---------------------------------------------------------- 日志轮转 --------
cat > /etc/logrotate.d/dsh-remote <<EOF
${INSTALL_DIR}/cloudflared.log {
    daily
    rotate 7
    missingok
    notifempty
    compress
    copytruncate
}
${INSTALL_DIR}/audit.log {
    weekly
    rotate 12
    missingok
    notifempty
    compress
    copytruncate
}
EOF
ok "日志轮转已配置（cloudflared.log 每日 / audit.log 每周，copytruncate 无中断）"

# --------------------------------------------------------- 7. 运维 CLI ------
if [ -f "$(dirname "$0")/dsh-remote" ]; then
  cp "$(dirname "$0")/dsh-remote" "${INSTALL_DIR}/dsh-remote"
else
  cat > "${INSTALL_DIR}/dsh-remote" <<'DSHREMOTE'
#!/usr/bin/env bash
# dsh-remote — DeepSeek Harness 远程访问运维命令（Paseo ops 风格）
set -u
PORT=3080
GW_PORT=8080
INSTALL_DIR="${DSH_REMOTE_DIR:-/opt/dsh-remote}"
DSH_HOME_DIR="${INSTALL_DIR}/dsh-home"
URL_FILE="${INSTALL_DIR}/url.txt"
CODES_DIR="${INSTALL_DIR}/codes"
EPOCH_FILE="${INSTALL_DIR}/session-epoch"
CF_LOG="${INSTALL_DIR}/cloudflared.log"
DEVICES_FILE="${INSTALL_DIR}/devices.json"
AUDIT_FILE="${INSTALL_DIR}/audit.log"
NOTIFY_FILE="${INSTALL_DIR}/notify.json"
PREV_VER="${INSTALL_DIR}/prev-version"
PACKAGE="@deepseek-ai/dsh"

usage() {
  cat <<EOF
用法: dsh-remote <命令> [参数]

  连接与配对:
    pair [--label 名称] [--qr]    生成配对码（--label 给设备起名；默认打印二维码）
    devices                      列出已配对设备
    devices revoke <id|名称|all> 吊销单台 / 全部设备
    revoke                       吊销所有设备会话（同 devices revoke all）
    url [--qr]                   显示访问网址（自动刷新最新值）

  状态与诊断:
    status                       整体状态（systemd + 隧道 + 健康检查）
    health                       健康检查（DSH+网关+网址+配对链路）
    doctor                       一键体检（版本/服务/端口/隧道/磁盘/日志）
    logs [-n 行数]               查看 DSH 服务日志
    logs-tunnel                  查看隧道(cloudflared)日志

  通知（任务完成/阻塞时推送到手机）:
    notify-config set --bark <URL> [--serverchan <KEY>] [--telegram-bot <TOKEN> --telegram-chat <ID>] [--webhook <URL>]
    notify-config show           查看当前通知配置（密钥脱敏）
    notify test [通道]           发送测试通知（通道: bark|serverchan|telegram|webhook，缺省全部）

  更新与备份:
    update [--check]             升级 DSH（升级前自动备份；--check 只看版本差）
    update --version <v>         升级到指定版本
    rollback                     回滚到上次升级前的版本
    update-cloudflared           升级 cloudflared 并重启隧道
    self-update <文件|URL>       升级本套件（传入新的 install.sh）
    backup [--restore <文件>]    备份/恢复会话与配置
    kit-version                  查看套件/DSH/Node/cloudflared/网关版本

  服务控制:
    dsh-reload                   仅重启 DSH 本体并体检（安装新插件后用它生效，不动网关/隧道）
    restart | start | stop       重启 / 启动 / 停止整套服务
    uninstall                    卸载本套件
EOF
}
need_root() { [ "$(id -u)" -eq 0 ]; }
service_user() { systemctl show -p User --value dsh-web.service 2>/dev/null || echo root; }

ALL_UNITS="dsh-web.service dsh-gateway.service dsh-tunnel.service"

current_url() {
  if [ -f "$CF_LOG" ]; then
    fresh=$(grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' "$CF_LOG" 2>/dev/null | tail -n1)
    if [ -n "$fresh" ]; then
      echo "$fresh" > "$URL_FILE"
    fi
  fi
  if [ -f "$URL_FILE" ]; then
    cat "$URL_FILE"
    return 0
  fi
  return 1
}

gen_code() {
  tr -dc 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789' < /dev/urandom | head -c 8
}

cmd_pair() {
  need_root || { echo "请用 sudo 运行：sudo dsh-remote pair"; exit 1; }
  label="新设备"
  qr=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --label) label="${2:-新设备}"; shift 2 ;;
      --qr) qr=1; shift ;;
      *) shift ;;
    esac
  done
  url=$(current_url) || { echo "暂无网址，请先运行 install.sh 或检查隧道：dsh-remote logs-tunnel"; return 1; }
  mkdir -p "$CODES_DIR"
  chmod 700 "$CODES_DIR"
  chown "$(service_user)" "$CODES_DIR" 2>/dev/null || true
  code=$(gen_code)
  exp=$(( $(date +%s%3N) + 600000 ))
  h=$(printf '%s' "$code" | sha256sum | awk '{print $1}')
  printf '%s' "$exp" > "${CODES_DIR}/${h}.code"
  grouped=$(printf '%s' "$code" | sed 's/\(....\)/\1-/')
  full="${url}?code=${code}&label=${label}"
  echo "配对码:   ${grouped}   （设备名: ${label}，10 分钟内有效，一次性）"
  echo "网址:     ${url}"
  echo
  if [ "$qr" -eq 1 ] && command -v qrencode >/dev/null 2>&1; then
    qrencode -t UTF8 -m 1 "$full"
  else
    echo "扫码直达: ${full}"
  fi
  echo
  echo "手机扫码后自动配对并进入 DSH；电脑可打开网址手动输入配对码。"
}

cmd_devices() {
  need_root || { echo "请用 sudo 运行：sudo dsh-remote devices"; exit 1; }
  if [ "${1:-}" = "revoke" ]; then
    target="${2:-}"
    [ -n "$target" ] || { echo "用法: sudo dsh-remote devices revoke <id|名称|all>"; exit 1; }
    if [ ! -f "$DEVICES_FILE" ]; then echo "暂无设备记录"; exit 1; fi
    node -e '
      const fs = require("fs");
      const [file, target] = process.argv.slice(1);
      const list = JSON.parse(fs.readFileSync(file, "utf8"));
      let hit = 0;
      for (const d of list) {
        if (target === "all" || d.id === target || d.label === target) { d.active = false; hit++; }
      }
      fs.writeFileSync(file, JSON.stringify(list, null, 2));
      console.log(`已吊销 ${hit} 台设备${hit === 0 ? "（未匹配到目标，先 dsh-remote devices 查看）" : ""}`);
    ' "$DEVICES_FILE" "$target"
    return
  fi
  if [ ! -f "$DEVICES_FILE" ]; then echo "暂无已配对设备。"; return; fi
  node -e '
    const fs = require("fs");
    const list = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    if (list.length === 0) { console.log("暂无已配对设备。"); process.exit(0); }
    for (const d of list) {
      console.log(`  ${d.active ? "在用" : "已吊销"}  ${d.label}  (id=${d.id}, 最近活跃 ${new Date(d.lastSeen).toLocaleString()})`);
    }
  ' "$DEVICES_FILE"
}

cmd_revoke() {
  need_root || { echo "请用 sudo 运行：sudo dsh-remote revoke"; exit 1; }
  date +%s > "$EPOCH_FILE"
  if [ -f "$DEVICES_FILE" ]; then
    node -e 'const fs=require("fs");const f=process.argv[1];const l=JSON.parse(fs.readFileSync(f,"utf8"));for(const d of l)d.active=false;fs.writeFileSync(f,JSON.stringify(l,null,2));' "$DEVICES_FILE" || true
  fi
  echo "已吊销所有设备的会话。下次访问会回到配对页，重新 dsh-remote pair 即可。"
}

cmd_status() {
  echo "== systemd =="
  for u in $ALL_UNITS; do
    if systemctl cat "$u" >/dev/null 2>&1; then
      state=$(systemctl is-active "$u" 2>/dev/null || echo unknown)
      enabled=$(systemctl is-enabled "$u" 2>/dev/null || echo unknown)
      echo "  ${u}: ${state} (开机自启: ${enabled})"
    fi
  done
  echo
  echo "== 看门狗定时器 =="
  systemctl --no-pager list-timers dsh-watch.timer --all 2>/dev/null | head -n 3 || echo "dsh-watch.timer 不存在"
  echo
  cmd_health
}

cmd_logs() {
  n=200
  [ "${2:-}" = "-n" ] && n="${3:-200}"
  journalctl -u dsh-web.service -n "$n" --no-pager
}

cmd_logs_tunnel() {
  if [ -f "$CF_LOG" ]; then
    tail -n 100 "$CF_LOG"
  else
    journalctl -u dsh-tunnel.service -n 100 --no-pager 2>/dev/null || echo "无隧道日志"
  fi
}

cmd_health() {
  rc=0
  if curl -fsS --max-time 10 "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
    echo "DSH 服务:   正常 (127.0.0.1:${PORT})"
  else
    echo "DSH 服务:   异常（试试 dsh-remote logs）"
    rc=1
  fi
  if curl -fsS --max-time 10 "http://127.0.0.1:${GW_PORT}/__health" >/dev/null 2>&1; then
    echo "安全网关:   正常 (127.0.0.1:${GW_PORT})"
  else
    echo "安全网关:   异常（试试 sudo dsh-remote restart）"
    rc=1
  fi
  url=$(current_url 2>/dev/null || true)
  if [ -n "$url" ]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$url" 2>/dev/null || true)
    case "$code" in 200|302|303|301) echo "远程网址:   正常 (${url})" ;; *) echo "远程网址:   异常（HTTP ${code:-超时}，检查隧道）" ; rc=1 ;; esac
  fi
  if need_root && [ -n "${url:-}" ]; then
    mkdir -p "$CODES_DIR"; chmod 700 "$CODES_DIR"; chown "$(service_user)" "$CODES_DIR" 2>/dev/null || true
    tmpcode=$(gen_code)
    exp=$(( $(date +%s%3N) + 60000 ))
    h=$(printf '%s' "$tmpcode" | sha256sum | awk '{print $1}')
    printf '%s' "$exp" > "${CODES_DIR}/${h}.code"
    chain=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -L "http://127.0.0.1:${GW_PORT}/?code=${tmpcode}")
    if [ "$chain" = "200" ]; then
      echo "配对链路:   正常（扫码配对 → 网关 → DSH 全通）"
    else
      echo "配对链路:   异常（HTTP ${chain}）"
      rc=1
    fi
  fi
  return $rc
}

cmd_doctor() {
  need_root || { echo "请用 sudo 运行：sudo dsh-remote doctor"; exit 1; }
  pass=0; fail=0
  check() {
    if eval "$2" >/dev/null 2>&1; then echo "  [✓] $1"; pass=$((pass+1)); else echo "  [✗] $1"; fail=$((fail+1)); fi
  }
  echo "== 版本 =="
  echo "  套件: $(cat "${INSTALL_DIR}/kit-version" 2>/dev/null || echo 未知)  DSH: $(dsh --version 2>/dev/null || echo 未安装)  Node: $(node -v 2>/dev/null || echo 未安装)"
  echo "== 服务 =="
  check "dsh-web 在运行" "systemctl is-active -q dsh-web.service"
  check "dsh-gateway 在运行" "systemctl is-active -q dsh-gateway.service"
  check "dsh-tunnel 在运行" "systemctl is-active -q dsh-tunnel.service"
  check "看门狗定时器启用" "systemctl is-active -q dsh-watch.timer"
  echo "== 端口与链路 =="
  check "DSH 3080 可达" "curl -fsS --max-time 5 http://127.0.0.1:${PORT}/"
  check "网关 8080 健康" "curl -fsS --max-time 5 http://127.0.0.1:${GW_PORT}/__health"
  url=$(current_url 2>/dev/null || true)
  if [ -n "$url" ]; then
    check "远程网址可达 (${url})" "curl -s -o /dev/null --max-time 15 '${url}'"
  else
    echo "  [✗] 远程网址未知（查看 dsh-remote logs-tunnel）"; fail=$((fail+1))
  fi
  echo "== 数据与安全 =="
  check "会话数据目录存在 (${DSH_HOME_DIR})" "test -d '${DSH_HOME_DIR}'"
  check "设备记录存在" "test -f '${DEVICES_FILE}'"
  dev_count=$(node -e 'try{console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).filter(d=>d.active).length)}catch(e){console.log(0)}' "$DEVICES_FILE" 2>/dev/null || echo 0)
  echo "  在用设备数: ${dev_count}"
  check "审计日志存在" "test -f '${AUDIT_FILE}'"
  check "日志轮转已配置" "test -f /etc/logrotate.d/dsh-remote"
  check "备份目录存在" "test -d '${INSTALL_DIR}/backups'"
  echo "== 磁盘 =="
  df -h "$INSTALL_DIR" 2>/dev/null | tail -n1 | awk '{print "  用量: "$5" 已用 "$3" / "$2}'
  echo
  echo "结果: ${pass} 项通过, ${fail} 项失败"
  [ "$fail" -eq 0 ]
}

cmd_url() {
  url=$(current_url) || { echo "暂无网址记录，请重新运行 install.sh"; return 1; }
  echo "$url"
  if [ "${1:-}" = "--qr" ] && command -v qrencode >/dev/null 2>&1; then
    qrencode -t UTF8 -m 1 "$url"
  fi
}

# ------------------------------------------------------------- 通知体系 ------
notify_send() {
  channel="$1"; title="$2"; body="$3"
  cfg=$(cat "$NOTIFY_FILE" 2>/dev/null || echo '{}')
  case "$channel" in
    bark)
      bark=$(printf '%s' "$cfg" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).bark||"")}catch{console.log("")}})')
      [ -n "$bark" ] || return 1
      case "$bark" in
        http*) curl -fsS --max-time 10 -X POST "${bark%/}/${title}/${body}" >/dev/null ;;
        *) curl -fsS --max-time 10 -X POST "https://api.day.app/${bark}/${title}/${body}" >/dev/null ;;
      esac ;;
    serverchan)
      key=$(printf '%s' "$cfg" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).serverchan||"")}catch{console.log("")}})')
      [ -n "$key" ] || return 1
      curl -fsS --max-time 10 -X POST "https://sctapi.ftqq.com/${key}.send" --data-urlencode "title=${title}" --data-urlencode "desp=${body}" >/dev/null ;;
    telegram)
      bot=$(printf '%s' "$cfg" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).telegram?.botToken||"")}catch{console.log("")}})')
      chat=$(printf '%s' "$cfg" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).telegram?.chatId||"")}catch{console.log("")}})')
      [ -n "$bot" ] && [ -n "$chat" ] || return 1
      curl -fsS --max-time 10 -X POST "https://api.telegram.org/bot${bot}/sendMessage" --data-urlencode "chat_id=${chat}" --data-urlencode "text=${title}%0A${body}" >/dev/null ;;
    webhook)
      hook=$(printf '%s' "$cfg" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).webhook||"")}catch{console.log("")}})')
      [ -n "$hook" ] || return 1
      curl -fsS --max-time 10 -X POST "$hook" -H 'content-type: application/json' -d "{\"title\":\"${title}\",\"body\":\"${body}\"}" >/dev/null ;;
    *) return 1 ;;
  esac
}

cmd_notify_config() {
  need_root || { echo "请用 sudo 运行"; exit 1; }
  if [ "${1:-}" = "show" ]; then
    if [ -f "$NOTIFY_FILE" ]; then
      node -e '
        const fs=require("fs");const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));
        const mask=s=>s?s.slice(0,4)+"…"+s.slice(-4):"(未配置)";
        console.log("Bark:       "+mask(c.bark));
        console.log("Server酱:   "+mask(c.serverchan));
        console.log("Telegram:   "+mask(c.telegram?.botToken)+"  chat="+(c.telegram?.chatId||"(未配置)"));
        console.log("Webhook:    "+mask(c.webhook));
      ' "$NOTIFY_FILE"
    else
      echo "尚未配置通知。用法: sudo dsh-remote notify-config set --bark <URL> [--serverchan <KEY>] [--telegram-bot <T> --telegram-chat <ID>] [--webhook <URL>]"
    fi
    return
  fi
  if [ "${1:-}" != "set" ]; then
    echo "用法: sudo dsh-remote notify-config set --bark <URL> [--serverchan <KEY>] [--telegram-bot <TOKEN> --telegram-chat <ID>] [--webhook <URL>]"
    exit 1
  fi
  shift
  cfg="{}"
  [ -f "$NOTIFY_FILE" ] && cfg=$(cat "$NOTIFY_FILE")
  while [ $# -gt 0 ]; do
    case "$1" in
      --bark) cfg=$(printf '%s' "$cfg" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const c=JSON.parse(s);c.bark=process.argv[1];console.log(JSON.stringify(c,null,2))})' "$2"); shift 2 ;;
      --serverchan) cfg=$(printf '%s' "$cfg" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const c=JSON.parse(s);c.serverchan=process.argv[1];console.log(JSON.stringify(c,null,2))})' "$2"); shift 2 ;;
      --telegram-bot) BOT="$2"; shift 2 ;;
      --telegram-chat) CHAT="$2"; shift 2 ;;
      --webhook) cfg=$(printf '%s' "$cfg" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const c=JSON.parse(s);c.webhook=process.argv[1];console.log(JSON.stringify(c,null,2))})' "$2"); shift 2 ;;
      *) shift ;;
    esac
  done
  if [ -n "${BOT:-}" ] || [ -n "${CHAT:-}" ]; then
    cfg=$(printf '%s' "$cfg" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const c=JSON.parse(s);c.telegram={...(c.telegram||{})};if(process.argv[1])c.telegram.botToken=process.argv[1];if(process.argv[2])c.telegram.chatId=process.argv[2];console.log(JSON.stringify(c,null,2))})' "${BOT:-}" "${CHAT:-}")
  fi
  printf '%s\n' "$cfg" > "$NOTIFY_FILE"
  chmod 600 "$NOTIFY_FILE"
  chown "$(service_user)" "$NOTIFY_FILE" 2>/dev/null || true
  echo "通知配置已保存（脱敏查看: sudo dsh-remote notify-config show）"
}

cmd_notify_test() {
  need_root || { echo "请用 sudo 运行"; exit 1; }
  channel="${1:-all}"
  for ch in bark serverchan telegram webhook; do
    if [ "$channel" = "all" ] || [ "$channel" = "$ch" ]; then
      if notify_send "$ch" "DSH 通知测试" "如果你收到这条消息，说明 ${ch} 通道配置成功。"; then
        echo "  [✓] ${ch} 发送成功"
      else
        echo "  [✗] ${ch} 未配置或发送失败"
      fi
    fi
  done
}

# ------------------------------------------------------------- 更新体系 ------
cmd_backup() {
  need_root || { echo "请用 sudo 运行"; exit 1; }
  d="${INSTALL_DIR}/backups"
  mkdir -p "$d"
  chmod 700 "$d"
  if [ "${1:-}" = "--restore" ]; then
    src="${2:-}"
    [ -n "$src" ] && [ -f "$src" ] || { echo "用法: sudo dsh-remote backup --restore <备份文件>"; exit 1; }
    tar xzf "$src" -C "$INSTALL_DIR"
    systemctl restart dsh-web.service dsh-gateway.service 2>/dev/null || true
    echo "已从 $src 恢复并重启服务。"
    return 0
  fi
  f="$d/dsh-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
  tar czf "$f" -C "$INSTALL_DIR" dsh-home url.txt session-epoch gateway-key devices.json notify.json 2>/dev/null || true
  ls -1t "$d"/dsh-backup-*.tar.gz 2>/dev/null | tail -n +6 | xargs -r rm -f
  echo "备份完成: $f"
}

cmd_update() {
  need_root || { echo "请用 sudo 运行：sudo dsh-remote update"; exit 1; }
  if [ "${1:-}" = "--check" ]; then
    cur=$(dsh --version 2>/dev/null || echo 未知)
    latest=$(npm view "$PACKAGE" version 2>/dev/null || echo 查询失败)
    echo "DSH 当前版本: $cur"
    echo "最新可用版本: $latest"
    [ "$cur" = "$latest" ] && echo "已是最新。" || echo "可运行: sudo dsh-remote update"
    return 0
  fi
  ver="latest"
  if [ "${1:-}" = "--version" ]; then ver="${2:-latest}"; fi
  cur=$(dsh --version 2>/dev/null || echo 未知)
  echo "当前版本: $cur → 目标版本: $ver"
  echo "升级前自动备份 ..."
  cmd_backup
  npm install -g --no-fund --no-audit "${PACKAGE}@${ver}" || { echo "升级失败（备份已保留，可 dsh-remote rollback）"; exit 1; }
  new=$(dsh --version 2>/dev/null || echo 未知)
  [ "$cur" != "$new" ] && echo "$cur" > "$PREV_VER"
  systemctl restart dsh-web.service
  echo "升级完成: $new"
  echo "回滚命令: sudo dsh-remote rollback（回到 $cur）"
}

cmd_rollback() {
  need_root || { echo "请用 sudo 运行：sudo dsh-remote rollback"; exit 1; }
  [ -f "$PREV_VER" ] || { echo "没有可回滚的旧版本记录"; exit 1; }
  prev=$(cat "$PREV_VER")
  echo "回滚到: $prev"
  cmd_backup
  npm install -g --no-fund --no-audit "${PACKAGE}@${prev}" || { echo "回滚失败"; exit 1; }
  systemctl restart dsh-web.service
  echo "已回滚到: $(dsh --version 2>/dev/null || echo 未知)"
}

cmd_update_cloudflared() {
  need_root || { echo "请用 sudo 运行：sudo dsh-remote update-cloudflared"; exit 1; }
  ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m)
  curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}.deb" -o /tmp/cloudflared.deb \
    || { echo "下载失败（架构: $ARCH）"; exit 1; }
  apt-get install -y /tmp/cloudflared.deb >/dev/null
  systemctl restart dsh-tunnel.service
  echo "cloudflared 已升级: $(cloudflared --version 2>/dev/null)"
}

cmd_self_update() {
  need_root || { echo "请用 sudo 运行：sudo dsh-remote self-update <install.sh 路径或 URL>"; exit 1; }
  src="${1:-}"
  [ -n "$src" ] || { echo "用法: sudo dsh-remote self-update <install.sh 路径或 URL>"; exit 1; }
  new="${INSTALL_DIR}/install.sh.new"
  case "$src" in
    http://*|https://*) curl -fsSL "$src" -o "$new" || { echo "下载失败"; exit 1; } ;;
    *) cp "$src" "$new" || { echo "读取失败"; exit 1; } ;;
  esac
  head -n1 "$new" | grep -q 'bash' && grep -q 'dsh-web.service' "$new" || { echo "文件不像有效的 install.sh，已拒绝执行"; exit 1; }
  cmd_backup
  bash "$new"
  [ -f "$new" ] && cp "$new" "${INSTALL_DIR}/install.sh"
  echo "套件升级完成。"
}

cmd_kit_version() {
  echo "dsh-remote 套件: $(cat "${INSTALL_DIR}/kit-version" 2>/dev/null || echo 未知)"
  echo "DeepSeek Harness: $(dsh --version 2>/dev/null || echo 未安装)"
  echo "Node.js:          $(node -v 2>/dev/null || echo 未安装)"
  echo "cloudflared:      $(cloudflared --version 2>/dev/null || echo 未安装)"
  gw=$(curl -s --max-time 5 "http://127.0.0.1:${GW_PORT}/__health" 2>/dev/null || echo '{"error":"网关未运行"}')
  echo "安全网关:         $gw"
}

cmd_restart() {
  for u in $ALL_UNITS; do
    systemctl cat "$u" >/dev/null 2>&1 && systemctl restart "$u"
  done
  echo "已重启。稍候可运行 dsh-remote health 确认。"
}
cmd_dsh_reload() {
  systemctl cat dsh-web.service >/dev/null 2>&1 || { echo "dsh-web.service 不存在，请先运行 install.sh"; exit 1; }
  echo "仅重启 dsh-web.service（DSH 本体；网关与隧道不动，配对会话与网址不受影响）..."
  systemctl restart dsh-web.service
  up=0
  for i in 1 2 3 4 5 6; do
    if curl -fsS --max-time 5 "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
      echo "DSH 已恢复响应。"
      up=1
      break
    fi
    sleep 5
  done
  [ "$up" -eq 1 ] || echo "DSH 尚未恢复响应，稍后请运行 dsh-remote health 复查。"
  cmd_health
}
cmd_start() {
  for u in $ALL_UNITS; do
    systemctl cat "$u" >/dev/null 2>&1 && systemctl start "$u"
  done
  echo "已启动。"
}
cmd_stop() {
  for u in $ALL_UNITS; do
    systemctl cat "$u" >/dev/null 2>&1 && systemctl stop "$u"
  done
  echo "已停止。"
}

cmd_uninstall() {
  need_root || { echo "请用 sudo 运行：sudo dsh-remote uninstall"; exit 1; }
  systemctl disable --now dsh-watch.timer dsh-tunnel.service dsh-gateway.service dsh-web.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/dsh-web.service /etc/systemd/system/dsh-watch.service /etc/systemd/system/dsh-watch.timer \
        /etc/systemd/system/dsh-gateway.service /etc/systemd/system/dsh-tunnel.service \
        /etc/logrotate.d/dsh-remote
  systemctl daemon-reload
  rm -rf "$INSTALL_DIR"
  rm -f /usr/local/bin/dsh-remote
  echo "已卸载守护、网关与隧道（保留 cloudflared 与 npm 上的 dsh 本体）"
}

case "${1:-}" in
  status)       cmd_status ;;
  pair)         cmd_pair "${@:2}" ;;
  devices)      cmd_devices "${2:-}" "${3:-}" ;;
  revoke)       cmd_revoke ;;
  logs)         cmd_logs "$@" ;;
  logs-tunnel)  cmd_logs_tunnel ;;
  health)       cmd_health ;;
  doctor)       cmd_doctor ;;
  url)          cmd_url "${2:-}" ;;
  notify-config) cmd_notify_config "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}" ;;
  notify)       cmd_notify_test "${2:-}" ;;
  update)       cmd_update "${2:-}" "${3:-}" ;;
  rollback)     cmd_rollback ;;
  update-cloudflared) cmd_update_cloudflared ;;
  self-update)  cmd_self_update "${2:-}" ;;
  backup)       cmd_backup "${2:-}" "${3:-}" ;;
  kit-version)  cmd_kit_version ;;
  dsh-reload)   need_root || { echo "请用 sudo 运行"; exit 1; }; cmd_dsh_reload ;;
  restart)      need_root || { echo "请用 sudo 运行"; exit 1; }; cmd_restart ;;
  start)        need_root || { echo "请用 sudo 运行"; exit 1; }; cmd_start ;;
  stop)         need_root || { echo "请用 sudo 运行"; exit 1; }; cmd_stop ;;
  uninstall)    cmd_uninstall ;;
  -h|--help|"") usage ;;
  *)            echo "未知命令：$1"; usage; exit 1 ;;
esac

DSHREMOTE
fi
ln -sf "${INSTALL_DIR}/dsh-remote" "$BIN_LINK"
chmod +x "${INSTALL_DIR}/dsh-remote"
ok "运维命令已就绪：dsh-remote"

# ---------------------------------------------------------- 8. 健康检查 -----
say "等待服务就绪（首次启动约 10-30 秒）..."
HTTP_OK=0
for i in $(seq 1 60); do
  if curl -fsS --max-time 5 "http://127.0.0.1:${PORT}/" >/dev/null 2>&1 \
     && curl -fsS --max-time 5 "http://127.0.0.1:${GW_PORT}/__health" >/dev/null 2>&1; then
    HTTP_OK=1; break
  fi
  sleep 2
done
if [ "$HTTP_OK" -eq 0 ]; then
  warn "服务暂未就绪，请稍后运行：dsh-remote health 与 dsh-remote logs"
else
  ok "本机服务健康（DSH + 网关）"
fi

# --------------------------------------------- 8.5 DeepSeek API Key 配置 ------
# 在服务器本机把 API Key 配好 → 手机扫码后零配置直接可用（绕开官方回环限制）
if [ "$NO_API_KEY" -eq 0 ]; then
  API_KEY="${API_KEY_FLAG:-}"
  if [ -z "$API_KEY" ] && [ -n "${DEEPSEEK_API_KEY:-}" ]; then API_KEY="$DEEPSEEK_API_KEY"; fi
  if [ -z "$API_KEY" ] && [ -t 0 ]; then
    say "配置 DeepSeek API Key（手机零配置的关键一步，输入不可见；回车跳过，之后可在网页 设置→模型 填写）"
    printf '请输入 DeepSeek API Key: '
    read -rs API_KEY
    echo
  fi
  if [ -n "$API_KEY" ]; then
    say "写入 API Key 并验证 ..."
    BODY=$(API_KEY="$API_KEY" node -e 'console.log(JSON.stringify({type:"client-request",rpcId:"dsh-remote-setup",method:"credentials.set",payload:{ref:"DEEPSEEK_API_KEY",value:process.env.API_KEY}}))')
    RESP=$(curl -s --max-time 20 -X POST "http://127.0.0.1:${PORT}/api/credentials.set" \
      -H 'content-type: application/json' --data-binary "$BODY")
    if printf '%s' "$RESP" | grep -q '"ok":true'; then
      ok "API Key 已写入（${API_KEY:0:4}…${API_KEY: -4}）"
      VERIFY=$(curl -s --max-time 20 -X POST "http://127.0.0.1:${PORT}/api/credentials.describe" \
        -H 'content-type: application/json' \
        -d '{"type":"client-request","rpcId":"dsh-remote-check","method":"credentials.describe","payload":{"refs":["DEEPSEEK_API_KEY"]}}')
      if printf '%s' "$VERIFY" | grep -q '"configured":true'; then
        ok "API Key 已验证可用（服务器已配置，手机扫码后直接对话）"
      else
        warn "API Key 验证未确认（${VERIFY:0:120}）"
      fi
    else
      warn "API Key 写入未确认（${RESP:0:120}）。稍后在网页 设置→模型 手动填写亦可。"
    fi
  else
    say "已跳过 API Key 配置（首次打开网页后在 设置→模型 填写）"
  fi
fi

URL=""
if [ -n "$PUBLIC_URL" ]; then
  URL="$PUBLIC_URL"
elif [ -z "$TUNNEL_TOKEN" ]; then
  say "等待隧道网址分配（首次约 10-30 秒）..."
  for i in $(seq 1 45); do
    URL=$(grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' "${INSTALL_DIR}/cloudflared.log" 2>/dev/null | tail -n1 || true)
    [ -n "$URL" ] && break
    sleep 2
  done
  if [ -z "$URL" ]; then
    warn "未检测到隧道网址，稍后运行 dsh-remote url 获取；或 dsh-remote logs-tunnel 查看原因"
  fi
fi

# ---------------------------------------------------- 8.6 配套通知插件 --------
say "安装配套通知插件（任务完成/阻塞 → 手机推送）..."
mkdir -p "${INSTALL_DIR}/plugin/lib"
cat > "${INSTALL_DIR}/plugin/package.json" <<'EOF'
{
  "name": "dsh-remote-plugin",
  "version": "1.0.0",
  "description": "dsh-remote companion for DeepSeek Harness: sends task notifications (goal completed / blocked) to your phone via Bark, ServerChan, Telegram or a custom webhook.",
  "type": "module",
  "main": "lib/index.js",
  "exports": {
    ".": "./lib/index.js"
  },
  "files": [
    "lib"
  ],
  "keywords": [
    "dsh",
    "dsh-plugin",
    "deepseek-harness",
    "remote",
    "notify",
    "bark",
    "serverchan"
  ],
  "license": "MIT"
}

EOF
cat > "${INSTALL_DIR}/plugin/lib/index.js" <<'EOF'
// dsh-remote-plugin — dsh-remote 配套通知插件（host 平面）
// 监听 goal/changed：任务完成 / 阻塞时，把通知推送到已配置的通道
// （Bark / Server酱 / Telegram / 自定义 webhook，配置由 dsh-remote notify-config 管理，
//   文件位于 ${DSH_REMOTE_DIR:-/opt/dsh-remote}/notify.json）
import fs from 'node:fs';
import path from 'node:path';

export const name = 'dsh-remote-plugin';
export const inject = [];

function readConfig() {
  const dir = process.env.DSH_REMOTE_DIR || '/opt/dsh-remote';
  try {
    return JSON.parse(fs.readFileSync(path.join(dir, 'notify.json'), 'utf8'));
  } catch {
    return {};
  }
}

async function send(cfg, title, body) {
  const jobs = [];
  if (cfg.bark) {
    const base = cfg.bark.startsWith('http')
      ? cfg.bark.replace(/\/+$/, '')
      : `https://api.day.app/${cfg.bark}`;
    jobs.push(fetch(`${base}/${encodeURIComponent(title)}/${encodeURIComponent(body)}`, { method: 'POST' }).catch(() => {}));
  }
  if (cfg.serverchan) {
    jobs.push(fetch(`https://sctapi.ftqq.com/${cfg.serverchan}.send`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ title, desp: body }),
    }).catch(() => {}));
  }
  if (cfg.telegram?.botToken && cfg.telegram?.chatId) {
    jobs.push(fetch(`https://api.telegram.org/bot${cfg.telegram.botToken}/sendMessage`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ chat_id: cfg.telegram.chatId, text: `${title}\n${body}` }),
    }).catch(() => {}));
  }
  if (cfg.webhook) {
    jobs.push(fetch(cfg.webhook, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ title, body, ts: Date.now() }),
    }).catch(() => {}));
  }
  await Promise.allSettled(jobs);
}

export function apply(ctx) {
  let lastPhase = new Map(); // goal id -> phase，避免重复推送

  const off = ctx.on('goal/changed', (ev) => {
    try {
      const id = ev?.goal?.id ?? ev?.id ?? ev?.snapshot?.id;
      const phase = ev?.snapshot?.phase ?? ev?.goal?.phase ?? ev?.phase;
      const reason = ev?.snapshot?.blockedReason ?? ev?.blockedReason ?? '';
      if (!id || !phase || lastPhase.get(id) === phase) return;
      lastPhase.set(id, phase);
      if (lastPhase.size > 64) { // 简单防泄漏
        const first = lastPhase.keys().next().value;
        lastPhase.delete(first);
      }

      const cfg = readConfig();
      const hasChannel = cfg.bark || cfg.serverchan || cfg.webhook
        || (cfg.telegram?.botToken && cfg.telegram?.chatId);
      if (!hasChannel) return;

      if (phase === 'complete') {
        send(cfg, '✅ DSH 任务完成', `目标已完成：${String(id)}\n（配置通知：sudo dsh-remote notify-config set --help 查看用法）`);
      } else if (phase === 'blocked') {
        send(cfg, '⚠️ DSH 任务阻塞', `目标被阻塞：${String(id)}${reason ? `\n原因：${reason}` : ''}`);
      }
    } catch (e) {
      console.error('[dsh-remote-plugin] notification error:', e);
    }
  });

  return () => off();
}

EOF
export DSH_HOME="${INSTALL_DIR}/dsh-home"
# 插件安装经 pnpm 转发：缺失则先补装，避免通知插件静默缺席
command -v pnpm >/dev/null 2>&1 || npm install -g --no-fund --no-audit pnpm >/dev/null 2>&1 || true
PLUGIN_OK=0
for i in 1 2 3; do
  if [ -d "$DSH_HOME/profiles/web" ] && dsh plugin --profile web add "file:${INSTALL_DIR}/plugin" >/dev/null 2>&1; then
    PLUGIN_OK=1; break
  fi
  sleep 3
done
if [ "$PLUGIN_OK" -eq 1 ]; then
  PATCH_FILE="$DSH_HOME/profiles/web/cordis.patch.yml"
  if ! grep -q 'dsh-remote-plugin' "$PATCH_FILE" 2>/dev/null; then
    printf '\n# dsh-remote companion (auto)\n- id: dsh-remote-plugin\n  name: dsh-remote-plugin\n' >> "$PATCH_FILE"
  fi
  systemctl restart dsh-web.service
  ok "配套插件已安装（通知配置：sudo dsh-remote notify-config set --help 查看）"
else
  warn "配套插件安装失败（不影响核心功能；稍后可在 DSH 插件市场搜索 dsh-remote-plugin 安装）"
fi

# --------------------------------------------------- 9. 配对码 + 输出卡片 ---
CODE=""
if [ -n "$URL" ]; then
  echo "$URL" > "${INSTALL_DIR}/url.txt"
  if command -v qrencode >/dev/null 2>&1 || apt-get install -y qrencode >/dev/null 2>&1; then
    CODE=$(tr -dc 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789' < /dev/urandom | head -c 8)
    EXP=$(( $(date +%s%3N) + 600000 ))
    CH=$(printf '%s' "$CODE" | sha256sum | awk '{print $1}')
    printf '%s' "$EXP" > "${INSTALL_DIR}/codes/${CH}.code"
  fi
fi

cat <<CARD

${c_green}=============================================================${c_reset}
  DSH 远程访问已就绪（零安装，扫码即用）
CARD
if [ -n "$URL" ]; then
  if [ -n "$CODE" ]; then
    cat <<CARD
  手机（现在就用，全程零输入）：
    扫下方二维码 → 自动配对 → 进入对话 → 浏览器菜单"添加到主屏幕"
  （配对码 10 分钟内有效，过期后服务器运行 sudo dsh-remote pair 重新生成）

CARD
    qrencode -t UTF8 -m 1 "${URL}?code=${CODE}" 2>/dev/null || true
    cat <<CARD
  电脑：打开 ${c_blue}${URL}${c_reset}
        输入配对码：${c_blue}$(printf '%s' "$CODE" | sed 's/\(....\)/\1-/')${c_reset}

CARD
  else
    cat <<CARD
  访问网址：${c_blue}${URL}${c_reset}
  在服务器运行 ${c_blue}sudo dsh-remote pair${c_reset} 生成配对二维码，手机扫码即用。
CARD
  fi
else
  cat <<CARD
  隧道网址暂未分配成功。请稍后在服务器运行：
      dsh-remote logs-tunnel    查看原因
      sudo dsh-remote pair      网址就绪后生成配对二维码
CARD
fi
cat <<CARD

  以后每天：手机点主屏图标 / 电脑点书签，直接对话，无需再登录。
  新设备 / 网址变化：服务器运行 sudo dsh-remote pair 重新扫码。
  丢手机踢下线：   sudo dsh-remote revoke

  首次打开网页后：设置(Settings) → 模型(Models)，填入 DeepSeek API Key（只需一次）。

  维护：dsh-remote status / logs / health / url / update
  ${c_yellow}快速隧道在服务器重启后网址会变，dsh-remote pair 重新扫码即可；
  想要永久固定网址见 README「固定网址」一节。${c_reset}
${c_green}=============================================================${c_reset}
CARD

ok "部署完成。"
