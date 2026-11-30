#!/bin/sh
# SY910 开机 WiFi 5G 扫描表初始化
# 冷启动时 sprdwl_ng 可能按 world 建表，只扫 2.4G/5.2G，149 的 OnePiece_5G
# 要等到 tsf-ap 的 60 秒兜底才被重载出来。这里在 NetworkManager 启动前
# 先把管制域设成 CN，再重载一次驱动，NM 就能在开机后立即看到 5.8G。
set -u

LOG=/var/log/tsf-wifi-reginit.log
log() { echo "[$(date '+%F %T')] $*" >>"$LOG"; }

iw reg set CN 2>/dev/null || true

if lsmod | awk 'NR > 1 {print $1}' | grep -qx sprdwl_ng; then
    log "sprdwl_ng 已加载，按 CN 重载以重建 5.8G 扫描表"
    rmmod sprdwl_ng 2>/dev/null || true
    sleep 1
else
    log "sprdwl_ng 未加载，直接按 CN 加载"
fi

modprobe sprdwl_ng 2>/dev/null || true

# 等 wlan0 出现，避免 NetworkManager 启动时设备还没注册
i=0
while [ "$i" -lt 20 ]; do
    [ -e /sys/class/net/wlan0 ] && break
    sleep 0.5
    i=$((i + 1))
done

iw reg set CN 2>/dev/null || true
if [ -e /sys/class/net/wlan0 ]; then
    log "完成: $(iw reg get 2>/dev/null | sed -n 's/^country //p' | head -1), wlan0 ready"
else
    log "警告: wlan0 未出现，交给 tsf-ap 兜底"
fi

exit 0
