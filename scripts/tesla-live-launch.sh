#!/bin/sh
# 等待 TSF_IMG 就绪后再启动实时同步，避免存储未初始化时反复重启。
set -u
CONF=/etc/tesla-sentry.conf
while :; do
    IMG=$(sed -n 's/^TSF_IMG=//p' "$CONF" 2>/dev/null | tail -1)
    [ -n "$IMG" ] || IMG=/opt/tesla-sentry/teslacam.dev
    if [ -f "$IMG" ]; then
        exec /usr/bin/python3 /opt/tesla-sentry/tesla-live-sync.py
    fi
    sleep 10
done
