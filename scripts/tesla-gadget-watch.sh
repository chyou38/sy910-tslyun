#!/bin/sh
# tesla-gadget-watch.sh - UDC 连接自愈
#
# 场景: 冷启动时 gadget 已经 bind, 但车机 USB 口当时未上电/未枚举, state 停在
#       not attached; 车机后来唤醒也不会重新枚举, 车机端表现成"看不到 U 盘"。
#       手动解绑/重绑 UDC 能立刻触发 device reset 并进入 configured。
# 做法: state 持续 60s 不是 configured 时, 解绑再重绑一次 UDC; 重绑间隔指数
#       退避 60s→600s, 避免车机休眠时反复折腾。
# 安全: configured 时绝不动作; 与 U 盘管理共用跨进程锁, 别人持锁就跳过。

[ -f /etc/tesla-sentry.conf ] && . /etc/tesla-sentry.conf

: "${TSF_DIR:=/opt/tesla-sentry}"
: "${TSF_GADGET:=/sys/kernel/config/usb_gadget/sy910}"
: "${TSF_LOG_DIR:=$TSF_DIR}"
: "${TSF_USB_LOCK:=/tmp/tsf-usb.lock}"

GADGET="$TSF_GADGET"
LOCK="$TSF_USB_LOCK"
LOG="$TSF_LOG_DIR/tesla-gadget-watch.log"
UDC=$(ls /sys/class/udc/ 2>/dev/null | head -1)

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }

[ -z "$UDC" ] && { log "no UDC found, exit"; exit 0; }
[ -d "$GADGET" ] || { log "no gadget at $GADGET, exit"; exit 0; }

# 测试用可注入: 正常运行时走真实 sysfs
: "${TSF_UDC_STATE:=}"
: "${TSF_WATCH_INTERVAL:=10}"
: "${TSF_WATCH_GRACE:=6}"
if [ -n "$TSF_UDC_STATE" ]; then STATE="$TSF_UDC_STATE"; else STATE="/sys/class/udc/$UDC/state"; fi

rebind() {
    exec 9>"$LOCK" 2>/dev/null || return 1
    flock -n 9 || return 1
    log "rebind UDC (state=$1, stuck ${2}s)"
    echo "" > "$GADGET/UDC" 2>/dev/null
    sleep 1
    echo "$UDC" > "$GADGET/UDC" 2>/dev/null
    sleep 2
    # 重绑后 usb0 会重新枚举成一张空网卡: 必须补回地址并重启 DHCP,
    # 否则车机端看到 U 盘但网络共享/网页入口断掉。
    net_on=1
    v=$(sed -n 's/^USB_NET_ENABLE=//p' /etc/usb-gadget-mode.conf 2>/dev/null | head -1)
    case "$v" in 0|off|false|no) net_on=0 ;; esac
    if [ "$net_on" = 1 ]; then
        ip link set usb0 up 2>/dev/null || true
        ip addr replace "${TSF_USB0_IP:-10.10.10.2/24}" dev usb0 2>/dev/null || true
        systemctl restart usb0-dhcpd.service 2>/dev/null || true
    fi
    exec 9>&-
    return 0
}

log "watch start (udc=$UDC)"
bad=0
cooldown=60
last=0
prev=""
while :; do
    st=$(cat "$STATE" 2>/dev/null)
    [ -z "$st" ] && st=unknown

    if [ "$st" = configured ]; then
        [ "$prev" != configured ] && log "state=configured"
        bad=0
        cooldown=60
    else
        bad=$((bad + 1))
    fi

    now=$(date +%s)
    if [ "$st" != configured ] && [ "$bad" -ge "$TSF_WATCH_GRACE" ] && [ $((now - last)) -ge "$cooldown" ]; then
        if rebind "$st" "$((bad * 10))"; then
            last=$(date +%s)
            cooldown=$((cooldown * 2))
            [ "$cooldown" -gt 600 ] && cooldown=600
        fi
        bad=0
    fi

    prev="$st"
    sleep "$TSF_WATCH_INTERVAL"
done
