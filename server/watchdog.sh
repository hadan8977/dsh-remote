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
