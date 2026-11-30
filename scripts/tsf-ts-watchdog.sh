#!/bin/sh
# Tailscale 看门狗: 掉线/未运行就自愈。由 tsf-ts-watchdog.timer 每 5 分钟跑一次。
# 只在 cloud.json 里 tailscale.enabled=true 时动作 (用户主动断开后不要乱连)。
CONF=/etc/tesla-sentry/cloud.json
KEYF=/etc/tesla-sentry/tailscale.key
TS=/usr/local/bin/tailscale
log() { logger -t tsf-ts "watchdog: $*"; }

enabled=$(python3 - "$CONF" <<'PY' 2>/dev/null
import json,sys
try:
    print("1" if json.load(open(sys.argv[1])).get("tailscale",{}).get("enabled") else "0")
except Exception:
    print("0")
PY
)
[ "$enabled" = "1" ] || exit 0

if ! systemctl is-active --quiet tailscaled; then
    log "tailscaled 未运行, 尝试拉起"
    systemctl start tailscaled 2>/dev/null
    sleep 6
fi

state=$("$TS" status --json 2>/dev/null | python3 -c 'import json,sys
try:
  d=json.load(sys.stdin); print(d.get("BackendState") or "?")
except Exception: print("?")' 2>/dev/null)

host=$(python3 - "$CONF" <<'PY' 2>/dev/null
import json,sys
try:
    print((json.load(open(sys.argv[1])).get("tailscale",{}).get("hostname") or "sy910").strip().lower())
except Exception:
    print("sy910")
PY
)

case "$state" in
  Running) exit 0 ;;
esac

log "状态异常 ($state), 执行 tailscale up --hostname $host"
if [ -s "$KEYF" ]; then
    # 已登录过的节点 up 不需要 auth key; 万一 state 丢了才用存下来的 key
    "$TS" up --hostname "$host" >/dev/null 2>&1 || {
        tf=/dev/shm/ts-wd-key.$$
        ( umask 077; cat "$KEYF" > "$tf" )
        "$TS" up --auth-key "file:$tf" --hostname "$host" >/dev/null 2>&1
        rc=$?; rm -f "$tf"; [ $rc -eq 0 ] || log "up 仍失败, 等下一轮"
    }
else
    "$TS" up --hostname "$host" >/dev/null 2>&1
fi
state2=$("$TS" status --json 2>/dev/null | python3 -c 'import json,sys
try:
  d=json.load(sys.stdin); print(d.get("BackendState") or "?")
except Exception: print("?")' 2>/dev/null)
log "自愈后状态 $state2"
