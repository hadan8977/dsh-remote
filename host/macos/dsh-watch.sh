#!/usr/bin/env bash
# dsh-remote — heartbeat watchdog (macOS host)
# Runs every 5 minutes via the com.dsh-remote.watch launchd agent.
# Checks DSH and the gateway independently; restarts the failing daemon with a
# 5-minute anti-restart-storm guard.
set -u
DIR="${DSH_REMOTE_DIR:-$HOME/.dsh-remote}"
PORT=3080
GW_PORT=8080
GUARD="${TMPDIR:-/tmp}/dsh-watch.last-restart"
MIN_INTERVAL=300
CTX="gui/$(id -u)"

log() { echo "[$(date -Iseconds)] $*" >> "$DIR/watch.log" 2>/dev/null || true; }

ok_dsh=0
ok_gw=0
curl -fsS --max-time 10 "http://127.0.0.1:${PORT}/" >/dev/null 2>&1 && ok_dsh=1
curl -fsS --max-time 10 "http://127.0.0.1:${GW_PORT}/__health" >/dev/null 2>&1 && ok_gw=1

restart_unit() {
  label="$1"
  now=$(date +%s)
  last=0
  [ -f "$GUARD" ] && last=$(cat "$GUARD" 2>/dev/null || echo 0)
  if [ $(( now - last )) -lt "$MIN_INTERVAL" ]; then
    log "$label is down but the guard interval has not elapsed; skipping (waiting for launchd KeepAlive)"
    return 1
  fi
  echo "$now" > "$GUARD"
  log "$label is down; restarting"
  launchctl kickstart -k "$CTX/$label" 2>>"$DIR/watch.log" || true
}

if [ "$ok_dsh" -eq 1 ] && [ "$ok_gw" -eq 1 ]; then
  exit 0
fi

if [ "$ok_dsh" -ne 1 ]; then
  restart_unit com.dsh-remote.web
  exit 1
fi

if [ "$ok_gw" -ne 1 ]; then
  restart_unit com.dsh-remote.gateway
  exit 1
fi
