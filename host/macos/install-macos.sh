#!/usr/bin/env bash
# =============================================================================
# dsh-remote — macOS host installer (full edition)
#
# Same feature set as the Linux installer: DSH + security gateway + cloudflared
# tunnel + companion notification plugin + launchd daemons + 5-minute heartbeat
# watchdog + ops CLI. Modeled on Paseo's approach: one local daemon stack with
# native per-platform service supervision, and a QR-pairing flow for any device.
#
# Usage:
#   bash <(curl -fsSL https://raw.githubusercontent.com/hadan8977/dsh-remote/main/host/macos/install-macos.sh)
#   API_KEY=sk-... bash install-macos.sh          # optional: configure the key now
#   TUNNEL_TOKEN=... PUBLIC_URL=https://... bash install-macos.sh   # named tunnel
#   DSH_REMOTE_DIR=/custom/path bash install-macos.sh
#
# Idempotent: re-run to upgrade or repair.
# =============================================================================
set -euo pipefail

DIR="${DSH_REMOTE_DIR:-$HOME/.dsh-remote}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd 2>/dev/null || true)"
PORT=3080
GW_PORT=8080
PACKAGE="@deepseek-ai/dsh"
RAW="https://raw.githubusercontent.com/hadan8977/dsh-remote/main"

say()  { printf '\033[1;34m[dsh-remote]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[dsh-remote] ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[dsh-remote] !\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[dsh-remote] ✗\033[0m %s\n' "$*" >&2; exit 1; }

# fetch <repo-relative-path> <destination> — checkout first, raw URL fallback
fetch() {
  if [ -n "$ROOT" ] && [ -f "$ROOT/$1" ]; then
    cp "$ROOT/$1" "$2"
  else
    curl -fsSL "$RAW/$1" -o "$2" || die "failed to fetch $1"
  fi
}

command -v brew >/dev/null 2>&1 || die "Homebrew is required: https://brew.sh"

# ------------------------------------------------------------- 1. deps --------
say "Installing Node / cloudflared (idempotent) ..."
brew install node cloudflared >/dev/null 2>&1 || true
brew install qrencode >/dev/null 2>&1 || true   # optional, prettier pairing QR
command -v node >/dev/null 2>&1 || die "node not found after brew install"
command -v cloudflared >/dev/null 2>&1 || die "cloudflared not found after brew install"
command -v pnpm >/dev/null 2>&1 || npm install -g --no-fund --no-audit pnpm >/dev/null 2>&1 || true

# ------------------------------------------------------------- 2. DSH ---------
say "Installing DeepSeek Harness ..."
npm install -g --no-fund --no-audit "$PACKAGE"

# ------------------------------------------------------------- 3. files -------
mkdir -p "$DIR/codes" "$DIR/dsh-home" "$DIR/plugin/lib" "$DIR/backups"
chmod 700 "$DIR/codes"
[ -f "$DIR/session-epoch" ] || echo 1 > "$DIR/session-epoch"
fetch server/gateway.js        "$DIR/gateway.js"
fetch plugin/package.json      "$DIR/plugin/package.json"
fetch plugin/lib/index.js      "$DIR/plugin/lib/index.js"
fetch host/macos/dsh-remote.sh "$DIR/dsh-remote"
fetch host/macos/dsh-watch.sh  "$DIR/dsh-watch.sh"
chmod +x "$DIR/gateway.js" "$DIR/dsh-remote" "$DIR/dsh-watch.sh"

# ops CLI wrapper (injects DSH_REMOTE_DIR)
sudo tee /usr/local/bin/dsh-remote >/dev/null <<EOF
#!/usr/bin/env bash
export DSH_REMOTE_DIR="$DIR"
exec "$DIR/dsh-remote" "\$@"
EOF
sudo chmod +x /usr/local/bin/dsh-remote
ok "ops CLI installed: sudo dsh-remote ..."

# ------------------------------------------------------------- 4. launchd ----
say "Writing launchd daemons (start at login, restart on crash) ..."
PLIST_DIR="$HOME/Library/LaunchAgents"
mkdir -p "$PLIST_DIR"
BREW_BIN="$(brew --prefix 2>/dev/null || echo /opt/homebrew)/bin"
PATH_VALUE="$BREW_BIN:/usr/local/bin:/usr/bin:/bin"

cat > "$PLIST_DIR/com.dsh-remote.web.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.dsh-remote.web</string>
  <key>ProgramArguments</key><array><string>dsh</string><string>--profile</string><string>web</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>DSH_HOME</key><string>$DIR/dsh-home</string>
    <key>PATH</key><string>$PATH_VALUE</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$DIR/web.log</string>
  <key>StandardErrorPath</key><string>$DIR/web.log</string>
</dict></plist>
EOF

cat > "$PLIST_DIR/com.dsh-remote.gateway.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.dsh-remote.gateway</string>
  <key>ProgramArguments</key><array><string>/usr/bin/env</string><string>node</string><string>$DIR/gateway.js</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>DSH_REMOTE_DIR</key><string>$DIR</string>
    <key>PATH</key><string>$PATH_VALUE</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$DIR/gateway.log</string>
  <key>StandardErrorPath</key><string>$DIR/gateway.log</string>
</dict></plist>
EOF

if [ -n "${TUNNEL_TOKEN:-}" ]; then
  TUN_ARGS="<string>tunnel</string><string>--no-autoupdate</string><string>run</string><string>--token</string><string>$TUNNEL_TOKEN</string>"
else
  TUN_ARGS="<string>tunnel</string><string>--no-autoupdate</string><string>--url</string><string>http://127.0.0.1:$GW_PORT</string>"
fi
cat > "$PLIST_DIR/com.dsh-remote.tunnel.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.dsh-remote.tunnel</string>
  <key>ProgramArguments</key><array>
    <string>cloudflared</string>
    $TUN_ARGS
    <string>--logfile</string><string>$DIR/cloudflared.log</string>
  </array>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$PATH_VALUE</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$DIR/tunnel.log</string>
  <key>StandardErrorPath</key><string>$DIR/tunnel.log</string>
</dict></plist>
EOF

cat > "$PLIST_DIR/com.dsh-remote.watch.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.dsh-remote.watch</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$DIR/dsh-watch.sh</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>DSH_REMOTE_DIR</key><string>$DIR</string>
    <key>PATH</key><string>$PATH_VALUE</string>
  </dict>
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$DIR/watch.log</string>
  <key>StandardErrorPath</key><string>$DIR/watch.log</string>
</dict></plist>
EOF

for f in web gateway tunnel watch; do
  launchctl bootstrap "gui/$(id -u)" "$PLIST_DIR/com.dsh-remote.$f.plist" 2>/dev/null \
    || launchctl load -w "$PLIST_DIR/com.dsh-remote.$f.plist" 2>/dev/null || true
done
ok "launchd daemons registered (web / gateway / tunnel / watchdog)"

# ------------------------------------------------------------- 5. plugin ------
say "Installing the companion notification plugin ..."
if DSH_HOME="$DIR/dsh-home" dsh plugin --profile web add "file:$DIR/plugin" >/dev/null 2>&1; then
  PATCH_FILE="$DIR/dsh-home/profiles/web/cordis.patch.yml"
  if [ -f "$PATCH_FILE" ] && ! grep -q 'dsh-remote-plugin' "$PATCH_FILE" 2>/dev/null; then
    printf '\n# dsh-remote companion (auto)\n- id: dsh-remote-plugin\n  name: dsh-remote-plugin\n' >> "$PATCH_FILE"
  fi
  ok "companion plugin installed (task done/blocked → phone push)"
else
  warn "plugin install failed (non-fatal; the core stack works without it)"
fi

# ------------------------------------------------------------- 6. API key ----
if [ -n "${API_KEY:-}" ] || [ -n "${DEEPSEEK_API_KEY:-}" ] || [ -t 0 ]; then
  KEY="${API_KEY:-${DEEPSEEK_API_KEY:-}}"
  if [ -z "$KEY" ]; then
    say "Configure the DeepSeek API Key now (zero-config for the phone; enter to skip)"
    printf 'DeepSeek API Key: '
    read -rs KEY
    echo
  fi
  if [ -n "$KEY" ]; then
    say "Writing and verifying the API Key ..."
    BODY=$(API_KEY="$KEY" node -e 'console.log(JSON.stringify({type:"client-request",rpcId:"dsh-remote-setup",method:"credentials.set",payload:{ref:"DEEPSEEK_API_KEY",value:process.env.API_KEY}}))')
    RESP=$(curl -s --max-time 20 -X POST "http://127.0.0.1:$PORT/api/credentials.set" \
      -H 'content-type: application/json' --data-binary "$BODY")
    if printf '%s' "$RESP" | grep -q '"ok":true'; then
      ok "API Key stored (${KEY:0:4}…${KEY: -4}) — scan and chat, zero setup"
    else
      warn "API Key not confirmed (${RESP:0:120}). Set it later in Settings → Models."
    fi
  else
    say "Skipped; set the key later in Settings → Models."
  fi
fi

# ------------------------------------------------------------- 7. URL --------
if [ -n "${PUBLIC_URL:-}" ]; then
  echo "$PUBLIC_URL" > "$DIR/url.txt"
  URL="$PUBLIC_URL"
elif [ -n "${TUNNEL_TOKEN:-}" ]; then
  URL=""   # named tunnel: URL configured in the Cloudflare dashboard
else
  say "Waiting for the tunnel URL (first time ~10-30s) ..."
  for i in $(seq 1 20); do
    URL=$(grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' "$DIR/cloudflared.log" 2>/dev/null | tail -n1 || true)
    [ -n "$URL" ] && break
    sleep 3
  done
  [ -n "$URL" ] && echo "$URL" > "$DIR/url.txt"
fi

cat <<CARD

=============================================================
  dsh-remote (macOS host) — ready
CARD
if [ -n "${URL:-}" ]; then
  echo "  URL:        $URL"
else
  echo "  URL:        named tunnel (check the Cloudflare dashboard)"
fi
cat <<CARD
  Pair a device:   sudo dsh-remote pair
  Ops:             sudo dsh-remote doctor | health | logs | update | backup
  Logs:            $DIR/web.log / gateway.log / tunnel.log

  Clients (iPhone / iPad / Android / Mac / Windows browsers):
    scan → auto pair → enter DSH → Add to Home Screen. Zero installs.
=============================================================
CARD
