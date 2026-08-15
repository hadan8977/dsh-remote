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
