#!/usr/bin/env bash
# dsh-remote — DeepSeek Harness remote-access ops CLI (macOS host)
# Same operations as the Linux CLI, backed by launchd instead of systemd.
set -u
PORT=3080
GW_PORT=8080
INSTALL_DIR="${DSH_REMOTE_DIR:-$HOME/.dsh-remote}"
DSH_HOME_DIR="${INSTALL_DIR}/dsh-home"
URL_FILE="${INSTALL_DIR}/url.txt"
CODES_DIR="${INSTALL_DIR}/codes"
EPOCH_FILE="${INSTALL_DIR}/session-epoch"
CF_LOG="${INSTALL_DIR}/cloudflared.log"
WEB_LOG="${INSTALL_DIR}/web.log"
DEVICES_FILE="${INSTALL_DIR}/devices.json"
AUDIT_FILE="${INSTALL_DIR}/audit.log"
NOTIFY_FILE="${INSTALL_DIR}/notify.json"
PREV_VER="${INSTALL_DIR}/prev-version"
PACKAGE="@deepseek-ai/dsh"
CTX="gui/$(id -u)"
PLIST_DIR="$HOME/Library/LaunchAgents"

usage() {
  cat <<EOF
Usage: dsh-remote <command> [args]

  Connection & pairing:
    pair [--label NAME] [--qr]     Generate a pairing code (names the device; QR when qrencode is installed)
    devices                        List paired devices
    devices revoke <id|name|all>   Revoke one device / all devices
    revoke                         Revoke every session (same as devices revoke all)
    url [--qr]                     Show the current tunnel URL

  Status & diagnostics:
    status                         Overall status (launchd + tunnel + health)
    health                         Four-way check: DSH + gateway + URL + pairing path
    doctor                         Full health check (versions / services / ports / URL / disk / logs)
    logs [-n N]                    DSH logs
    logs-tunnel                    cloudflared logs

  Notifications (pushed to your phone on task done/blocked):
    notify-config set --bark <URL> [--serverchan <KEY>] [--telegram-bot <T> --telegram-chat <ID>] [--webhook <URL>]
    notify-config show             Show current config (masked)
    notify test [channel]          Send a test notification (bark|serverchan|telegram|webhook; all by default)

  Updates & services:
    update [--check]               Upgrade DSH (auto backup; --check only diffs versions)
    update --version <v>           Upgrade to a specific version
    rollback                       Roll back to the pre-upgrade version
    update-cloudflared             Upgrade cloudflared (brew) and restart the tunnel
    self-update <file|URL>         Upgrade this suite (new install-macos.sh)
    backup [--restore <file>]      Backup/restore sessions + config + keys
    kit-version                    Suite + DSH + Node + cloudflared + gateway versions
    dsh-reload                     Restart only the DSH core and health-check it (after installing a plugin)
    restart | start | stop         Restart / start / stop the whole stack
    uninstall                      Remove daemons and the suite
EOF
}
need_root() { [ "$(id -u)" -eq 0 ]; }

# launchd helpers
svc_loaded() { launchctl print "$CTX/$1" >/dev/null 2>&1; }
svc_kick() {
  local label="$1"
  if svc_loaded "$label"; then
    launchctl kickstart -k "$CTX/$label" 2>/dev/null
  else
    launchctl bootstrap "$CTX" "$PLIST_DIR/$label.plist" 2>/dev/null \
      || launchctl load -w "$PLIST_DIR/$label.plist" 2>/dev/null || true
  fi
}
svc_bootout() { launchctl bootout "$CTX/$1" 2>/dev/null || launchctl unload -w "$PLIST_DIR/$1.plist" 2>/dev/null || true; }

current_url() {
  if [ -f "$CF_LOG" ]; then
    fresh=$(grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' "$CF_LOG" 2>/dev/null | tail -n1)
    if [ -n "$fresh" ]; then echo "$fresh" > "$URL_FILE"; fi
  fi
  if [ -f "$URL_FILE" ]; then cat "$URL_FILE"; return 0; fi
  return 1
}

gen_code() { tr -dc 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789' < /dev/urandom | head -c 8; }

cmd_pair() {
  need_root || { echo "Run with sudo: sudo dsh-remote pair"; exit 1; }
  label="New device"; qr=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --label) label="${2:-New device}"; shift 2 ;;
      --qr) qr=1; shift ;;
      *) shift ;;
    esac
  done
  url=$(current_url) || { echo "No URL yet — check: dsh-remote logs-tunnel"; return 1; }
  mkdir -p "$CODES_DIR"; chmod 700 "$CODES_DIR"
  code=$(gen_code)
  exp=$(( $(date +%s%3N) + 600000 ))
  h=$(printf '%s' "$code" | shasum -a 256 | awk '{print $1}')
  printf '%s' "$exp" > "${CODES_DIR}/${h}.code"
  grouped=$(printf '%s' "$code" | sed 's/\(....\)/\1-/')
  full="${url}?code=${code}&label=${label}"
  echo "Pairing code: ${grouped}   (device: ${label}, valid 10 minutes, single use)"
  echo "URL:          ${url}"
  echo
  if [ "$qr" -eq 1 ] && command -v qrencode >/dev/null 2>&1; then
    qrencode -t UTF8 -m 1 "$full"
  else
    echo "Scan-ready:   ${full}"
  fi
  echo
  echo "Scan with the phone to auto-pair; computers open the URL and type the code."
}

cmd_devices() {
  need_root || { echo "Run with sudo: sudo dsh-remote devices"; exit 1; }
  if [ "${1:-}" = "revoke" ]; then
    target="${2:-}"
    [ -n "$target" ] || { echo "Usage: sudo dsh-remote devices revoke <id|name|all>"; exit 1; }
    [ -f "$DEVICES_FILE" ] || { echo "No device records yet."; exit 1; }
    node -e '
      const fs = require("fs");
      const [file, target] = process.argv.slice(1);
      const list = JSON.parse(fs.readFileSync(file, "utf8"));
      let hit = 0;
      for (const d of list) {
        if (target === "all" || d.id === target || d.label === target) { d.active = false; hit++; }
      }
      fs.writeFileSync(file, JSON.stringify(list, null, 2));
      console.log(`Revoked ${hit} device(s)${hit === 0 ? " (no match — run dsh-remote devices first)" : ""}`);
    ' "$DEVICES_FILE" "$target"
    return
  fi
  if [ ! -f "$DEVICES_FILE" ]; then echo "No paired devices yet."; return; fi
  node -e '
    const fs = require("fs");
    const list = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    if (list.length === 0) { console.log("No paired devices yet."); process.exit(0); }
    for (const d of list) {
      console.log(`  ${d.active ? "active" : "revoked"}  ${d.label}  (id=${d.id}, last seen ${new Date(d.lastSeen).toLocaleString()})`);
    }
  ' "$DEVICES_FILE"
}

cmd_revoke() {
  need_root || { echo "Run with sudo: sudo dsh-remote revoke"; exit 1; }
  date +%s > "$EPOCH_FILE"
  if [ -f "$DEVICES_FILE" ]; then
    node -e 'const fs=require("fs");const f=process.argv[1];const l=JSON.parse(fs.readFileSync(f,"utf8"));for(const d of l)d.active=false;fs.writeFileSync(f,JSON.stringify(l,null,2));' "$DEVICES_FILE" || true
  fi
  echo "All device sessions revoked. Re-pair with sudo dsh-remote pair."
}

cmd_status() {
  echo "== launchd =="
  for label in com.dsh-remote.web com.dsh-remote.gateway com.dsh-remote.tunnel com.dsh-remote.watch; do
    if [ -f "$PLIST_DIR/$label.plist" ]; then
      if svc_loaded "$label"; then state="loaded"; else state="not loaded"; fi
      echo "  ${label}: ${state}"
    fi
  done
  echo
  cmd_health
}

cmd_logs() {
  n=200
  [ "${2:-}" = "-n" ] && n="${3:-200}"
  tail -n "$n" "$WEB_LOG" 2>/dev/null || echo "No DSH log yet ($WEB_LOG)"
}

cmd_logs_tunnel() {
  if [ -f "$CF_LOG" ]; then tail -n 100 "$CF_LOG"; else echo "No tunnel log yet"; fi
}

cmd_health() {
  rc=0
  if curl -fsS --max-time 10 "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
    echo "DSH:         ok (127.0.0.1:${PORT})"
  else
    echo "DSH:         down (try: dsh-remote logs)"
    rc=1
  fi
  if curl -fsS --max-time 10 "http://127.0.0.1:${GW_PORT}/__health" >/dev/null 2>&1; then
    echo "Gateway:     ok (127.0.0.1:${GW_PORT})"
  else
    echo "Gateway:     down (try: sudo dsh-remote restart)"
    rc=1
  fi
  url=$(current_url 2>/dev/null || true)
  if [ -n "$url" ]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$url" 2>/dev/null || true)
    case "$code" in 200|302|303|301) echo "Remote URL:  ok (${url})" ;; *) echo "Remote URL:  unreachable (HTTP ${code:-timeout})" ; rc=1 ;; esac
  fi
  if need_root && [ -n "${url:-}" ]; then
    mkdir -p "$CODES_DIR"; chmod 700 "$CODES_DIR"
    tmpcode=$(gen_code)
    exp=$(( $(date +%s%3N) + 60000 ))
    h=$(printf '%s' "$tmpcode" | shasum -a 256 | awk '{print $1}')
    printf '%s' "$exp" > "${CODES_DIR}/${h}.code"
    chain=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -L "http://127.0.0.1:${GW_PORT}/?code=${tmpcode}")
    if [ "$chain" = "200" ]; then
      echo "Pairing:     ok (scan → gateway → DSH end to end)"
    else
      echo "Pairing:     broken (HTTP ${chain})"
      rc=1
    fi
  fi
  return $rc
}

cmd_doctor() {
  need_root || { echo "Run with sudo: sudo dsh-remote doctor"; exit 1; }
  pass=0; fail=0
  check() {
    if eval "$2" >/dev/null 2>&1; then echo "  [✓] $1"; pass=$((pass+1)); else echo "  [✗] $1"; fail=$((fail+1)); fi
  }
  echo "== Versions =="
  echo "  suite: $(cat "${INSTALL_DIR}/kit-version" 2>/dev/null || echo unknown)  DSH: $(dsh --version 2>/dev/null || echo missing)  Node: $(node -v 2>/dev/null || echo missing)"
  echo "== Services =="
  check "dsh-web launchd loaded" "svc_loaded com.dsh-remote.web"
  check "gateway launchd loaded" "svc_loaded com.dsh-remote.gateway"
  check "tunnel launchd loaded" "svc_loaded com.dsh-remote.tunnel"
  check "watchdog launchd loaded" "svc_loaded com.dsh-remote.watch"
  echo "== Ports & path =="
  check "DSH on 3080" "curl -fsS --max-time 5 http://127.0.0.1:${PORT}/"
  check "gateway health on 8080" "curl -fsS --max-time 5 http://127.0.0.1:${GW_PORT}/__health"
  url=$(current_url 2>/dev/null || true)
  if [ -n "$url" ]; then
    check "remote URL reachable (${url})" "curl -s -o /dev/null --max-time 15 '${url}'"
  else
    echo "  [✗] remote URL unknown (check: dsh-remote logs-tunnel)"; fail=$((fail+1))
  fi
  echo "== Data & safety =="
  check "session data dir exists (${DSH_HOME_DIR})" "test -d '${DSH_HOME_DIR}'"
  check "device records exist" "test -f '${DEVICES_FILE}'"
  check "audit log exists" "test -f '${AUDIT_FILE}'"
  check "backups dir exists" "test -d '${INSTALL_DIR}/backups'"
  echo "== Disk =="
  df -h "$INSTALL_DIR" 2>/dev/null | tail -n1 | awk '{print "  usage: "$5" used "$3" / "$2}'
  echo
  echo "Result: ${pass} passed, ${fail} failed"
  [ "$fail" -eq 0 ]
}

cmd_url() {
  url=$(current_url) || { echo "No URL recorded yet — re-run the installer or check: dsh-remote logs-tunnel"; return 1; }
  echo "$url"
  if [ "${1:-}" = "--qr" ] && command -v qrencode >/dev/null 2>&1; then
    qrencode -t UTF8 -m 1 "$url"
  fi
}

# ------------------------------------------------------------- notifications ---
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
  need_root || { echo "Run with sudo"; exit 1; }
  if [ "${1:-}" = "show" ]; then
    if [ -f "$NOTIFY_FILE" ]; then
      node -e '
        const fs=require("fs");const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));
        const mask=s=>s?s.slice(0,4)+"…"+s.slice(-4):"(unset)";
        console.log("Bark:       "+mask(c.bark));
        console.log("ServerChan: "+mask(c.serverchan));
        console.log("Telegram:   "+mask(c.telegram?.botToken)+"  chat="+(c.telegram?.chatId||"(unset)"));
        console.log("Webhook:    "+mask(c.webhook));
      ' "$NOTIFY_FILE"
    else
      echo "Not configured. Usage: sudo dsh-remote notify-config set --bark <URL> [--serverchan <KEY>] [--telegram-bot <T> --telegram-chat <ID>] [--webhook <URL>]"
    fi
    return
  fi
  if [ "${1:-}" != "set" ]; then
    echo "Usage: sudo dsh-remote notify-config set --bark <URL> [--serverchan <KEY>] [--telegram-bot <TOKEN> --telegram-chat <ID>] [--webhook <URL>]"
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
  echo "Notification config saved (view masked: sudo dsh-remote notify-config show)"
}

cmd_notify_test() {
  need_root || { echo "Run with sudo"; exit 1; }
  channel="${1:-all}"
  for ch in bark serverchan telegram webhook; do
    if [ "$channel" = "all" ] || [ "$channel" = "$ch" ]; then
      if notify_send "$ch" "DSH notification test" "If you received this, the ${ch} channel works."; then
        echo "  [✓] ${ch} sent"
      else
        echo "  [✗] ${ch} not configured or failed"
      fi
    fi
  done
}

# ------------------------------------------------------------- updates --------
cmd_backup() {
  need_root || { echo "Run with sudo: sudo dsh-remote backup"; exit 1; }
  d="${INSTALL_DIR}/backups"
  mkdir -p "$d"; chmod 700 "$d"
  if [ "${1:-}" = "--restore" ]; then
    src="${2:-}"
    [ -n "$src" ] && [ -f "$src" ] || { echo "Usage: sudo dsh-remote backup --restore <file>"; exit 1; }
    tar xzf "$src" -C "$INSTALL_DIR"
    svc_kick com.dsh-remote.web; svc_kick com.dsh-remote.gateway
    echo "Restored from $src and restarted services."
    return 0
  fi
  f="$d/dsh-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
  tar czf "$f" -C "$INSTALL_DIR" dsh-home url.txt session-epoch gateway-key devices.json notify.json 2>/dev/null || true
  ls -1t "$d"/dsh-backup-*.tar.gz 2>/dev/null | tail -n +6 | xargs -r rm -f
  echo "Backup complete: $f"
}

cmd_update() {
  need_root || { echo "Run with sudo: sudo dsh-remote update"; exit 1; }
  if [ "${1:-}" = "--check" ]; then
    cur=$(dsh --version 2>/dev/null || echo unknown)
    latest=$(npm view "$PACKAGE" version 2>/dev/null || echo "query failed")
    echo "DSH current: $cur"
    echo "DSH latest:  $latest"
    [ "$cur" = "$latest" ] && echo "Up to date." || echo "Run: sudo dsh-remote update"
    return 0
  fi
  ver="latest"
  if [ "${1:-}" = "--version" ]; then ver="${2:-latest}"; fi
  cur=$(dsh --version 2>/dev/null || echo unknown)
  echo "Current: $cur → Target: $ver"
  echo "Backing up first ..."
  cmd_backup
  npm install -g --no-fund --no-audit "${PACKAGE}@${ver}" || { echo "Upgrade failed (backup kept; run dsh-remote rollback)"; exit 1; }
  new=$(dsh --version 2>/dev/null || echo unknown)
  [ "$cur" != "$new" ] && echo "$cur" > "$PREV_VER"
  svc_kick com.dsh-remote.web
  echo "Upgrade complete: $new"
  echo "Rollback: sudo dsh-remote rollback (to $cur)"
}

cmd_rollback() {
  need_root || { echo "Run with sudo: sudo dsh-remote rollback"; exit 1; }
  [ -f "$PREV_VER" ] || { echo "No previous version recorded."; exit 1; }
  prev=$(cat "$PREV_VER")
  echo "Rolling back to: $prev"
  cmd_backup
  npm install -g --no-fund --no-audit "${PACKAGE}@${prev}" || { echo "Rollback failed"; exit 1; }
  svc_kick com.dsh-remote.web
  echo "Rolled back to: $(dsh --version 2>/dev/null || echo unknown)"
}

cmd_update_cloudflared() {
  need_root || { echo "Run with sudo: sudo dsh-remote update-cloudflared"; exit 1; }
  brew upgrade cloudflared 2>/dev/null || brew install cloudflared
  svc_kick com.dsh-remote.tunnel
  echo "cloudflared upgraded: $(cloudflared --version 2>/dev/null)"
}

cmd_self_update() {
  need_root || { echo "Run with sudo: sudo dsh-remote self-update <install-macos.sh path or URL>"; exit 1; }
  src="${1:-}"
  [ -n "$src" ] || { echo "Usage: sudo dsh-remote self-update <install-macos.sh path or URL>"; exit 1; }
  new="${INSTALL_DIR}/install-macos.sh.new"
  case "$src" in
    http://*|https://*) curl -fsSL "$src" -o "$new" || { echo "Download failed"; exit 1; } ;;
    *) cp "$src" "$new" || { echo "Read failed"; exit 1; } ;;
  esac
  head -n1 "$new" | grep -q 'bash' && grep -q 'com.dsh-remote.web' "$new" || { echo "Does not look like a valid install-macos.sh — rejected"; exit 1; }
  cmd_backup
  bash "$new"
  [ -f "$new" ] && cp "$new" "${INSTALL_DIR}/install-macos.sh"
  echo "Suite upgrade complete."
}

cmd_kit_version() {
  echo "dsh-remote suite: $(cat "${INSTALL_DIR}/kit-version" 2>/dev/null || echo unknown)"
  echo "DeepSeek Harness: $(dsh --version 2>/dev/null || echo missing)"
  echo "Node.js:          $(node -v 2>/dev/null || echo missing)"
  echo "cloudflared:      $(cloudflared --version 2>/dev/null || echo missing)"
  gw=$(curl -s --max-time 5 "http://127.0.0.1:${GW_PORT}/__health" 2>/dev/null || echo '{"error":"gateway down"}')
  echo "Security gateway: $gw"
}

cmd_restart() {
  for label in com.dsh-remote.web com.dsh-remote.gateway com.dsh-remote.tunnel; do
    svc_kick "$label"
  done
  echo "Restarted. Check: dsh-remote health"
}
cmd_dsh_reload() {
  [ -f "$PLIST_DIR/com.dsh-remote.web.plist" ] || { echo "com.dsh-remote.web not installed — run the installer first"; exit 1; }
  echo "Restarting only the DSH core (gateway & tunnel untouched; sessions and URL unaffected) ..."
  svc_kick com.dsh-remote.web
  up=0
  for i in 1 2 3 4 5 6; do
    if curl -fsS --max-time 5 "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
      echo "DSH is responding again."
      up=1
      break
    fi
    sleep 5
  done
  [ "$up" -eq 1 ] || echo "DSH not responding yet — re-check with dsh-remote health."
  cmd_health
}
cmd_start() {
  for label in com.dsh-remote.web com.dsh-remote.gateway com.dsh-remote.tunnel; do svc_kick "$label"; done
  echo "Started."
}
cmd_stop() {
  for label in com.dsh-remote.web com.dsh-remote.gateway com.dsh-remote.tunnel; do svc_bootout "$label"; done
  echo "Stopped."
}
cmd_uninstall() {
  need_root || { echo "Run with sudo: sudo dsh-remote uninstall"; exit 1; }
  for label in com.dsh-remote.web com.dsh-remote.gateway com.dsh-remote.tunnel com.dsh-remote.watch; do
    svc_bootout "$label"
    rm -f "$PLIST_DIR/$label.plist"
  done
  rm -f /usr/local/bin/dsh-remote
  rm -rf "$INSTALL_DIR"
  echo "Removed daemons and the suite (keeps brew packages node/cloudflared and the npm dsh binary)"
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
  dsh-reload)   need_root || { echo "Run with sudo"; exit 1; }; cmd_dsh_reload ;;
  restart)      need_root || { echo "Run with sudo"; exit 1; }; cmd_restart ;;
  start)        need_root || { echo "Run with sudo"; exit 1; }; cmd_start ;;
  stop)         need_root || { echo "Run with sudo"; exit 1; }; cmd_stop ;;
  uninstall)    cmd_uninstall ;;
  -h|--help|"") usage ;;
  *)            echo "Unknown command: $1"; usage; exit 1 ;;
esac
