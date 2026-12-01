#!/bin/sh
# tsf-hotspot.sh start|stop|restart|status
# SY910 外置 USB 无线网卡热点: hostapd(AP) + dnsmasq(DHCP) + 可选 NAT 到上行口
# 只碰 wlx* 外置网卡; 板载 sprdwl_ng 建 AP 会锁死驱动, 一律不用。
CONF=/etc/tesla-sentry/hotspot.json
RUN=/run/tsf
AP_IP=192.168.50.1
log() { echo "[hotspot] $*"; }

conf_val() {
    python3 - "$CONF" "$1" <<'PY'
import json, sys
p, k = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(p))
except Exception:
    d = {}
v = d.get(k, "")
print("True" if v is True else ("False" if v is False else v))
PY
}

iface_pick() {
    tries=${1:-12}
    n=0
    while [ $n -lt "$tries" ]; do
        for i in /sys/class/net/wlx*; do
            [ -e "$i" ] && { basename "$i"; return 0; }
        done
        n=$((n + 1)); sleep 1
    done
    return 1
}

# USB 网卡卡死(驱动 detach / 接口 EBUSY)时做一次重新枚举: authorized 0→1
reprobe_usb() {
    IF="$1"
    DEV=$(basename "$(dirname "$(readlink -f "/sys/class/net/$IF/device" 2>/dev/null)")")
    [ -n "$DEV" ] || { log "reprobe: 找不到 USB 设备号"; return 1; }
    log "reprobe $DEV (USB 重新枚举)"
    echo 0 > "/sys/bus/usb/devices/$DEV/authorized" 2>/dev/null
    sleep 2
    echo 1 > "/sys/bus/usb/devices/$DEV/authorized" 2>/dev/null
    i=0
    while [ $i -lt 15 ]; do
        sleep 1
        iface_pick >/dev/null 2>&1 && return 0
        i=$((i + 1))
    done
    return 1
}

upstream_iface() {
    ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1
}

nat_on() {
    UP=$(upstream_iface)
    [ -n "$UP" ] || { log "no upstream, skip NAT"; return 0; }
    command -v iptables >/dev/null 2>&1 || { log "iptables missing, skip NAT"; return 0; }
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
    iptables -t nat -C POSTROUTING -o "$UP" -j MASQUERADE 2>/dev/null || \
        iptables -t nat -A POSTROUTING -o "$UP" -j MASQUERADE
    iptables -C FORWARD -i "$IF" -o "$UP" -j ACCEPT 2>/dev/null || \
        iptables -A FORWARD -i "$IF" -o "$UP" -j ACCEPT
    iptables -C FORWARD -i "$UP" -o "$IF" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
        iptables -A FORWARD -i "$UP" -o "$IF" -m state --state RELATED,ESTABLISHED -j ACCEPT
    log "NAT on via $UP"
}

nat_off() {
    UP=$(upstream_iface)
    [ -n "$UP" ] || return 0
    command -v iptables >/dev/null 2>&1 || return 0
    iptables -t nat -D POSTROUTING -o "$UP" -j MASQUERADE 2>/dev/null
    iptables -D FORWARD -i "$IF" -o "$UP" -j ACCEPT 2>/dev/null
    iptables -D FORWARD -i "$UP" -o "$IF" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null
}

# 换网卡后驱动常留下同 MAC 的残留接口(wlan1/p2p0), 会让 ip link set up 报
# "Name not unique on network"; 先清掉, 实在不行给 AP 口换个 MAC。
dedup_mac() {
    IF="$1"
    MAC=$(cat "/sys/class/net/$IF/address" 2>/dev/null)
    [ -n "$MAC" ] || return 0
    for o in /sys/class/net/*; do
        n=${o##*/}
        [ "$n" = "$IF" ] && continue
        a=$(cat "$o/address" 2>/dev/null)
        [ "$a" = "$MAC" ] || continue
        log "清理同 MAC 残留接口 $n ($MAC)"
        iw dev "$n" del 2>/dev/null || ip link set "$n" down 2>/dev/null
    done
}

bump_mac() {
    IF="$1"
    MAC=$(cat "/sys/class/net/$IF/address" 2>/dev/null)
    [ -n "$MAC" ] || return 0
    O5=${MAC%:*}
    B6=${MAC##*:}
    B6=$(printf "%02x" $(( 0x$B6 ^ 0x10 )))
    ip link set "$IF" address "$O5:$B6" 2>/dev/null
    log "AP 口 MAC 改为 $O5:$B6"
}

hostapd_stop() {
    [ -f "$RUN/hostapd.pid" ] || return 0
    PID=$(cat "$RUN/hostapd.pid" 2>/dev/null)
    [ -n "$PID" ] && kill "$PID" 2>/dev/null
    i=0
    while [ $i -lt 20 ]; do
        [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null || break
        sleep 0.5
        i=$((i + 1))
    done
    [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null && kill -9 "$PID" 2>/dev/null
    rm -f "$RUN/hostapd.pid"
    sleep 2
}

# 按频宽生成 hostapd.conf: $1 = vht80 | ht40 | ht20 | g20
gen_conf() {
    case "$1" in
        vht80) HW=a; CH=149
               EXTRA="ieee80211n=1
ieee80211ac=1
vht_oper_chwidth=1
vht_oper_centr_freq_seg0_idx=155
ht_capab=[HT40+][SHORT-GI-20][SHORT-GI-40]" ;;
        ht40)  HW=a; CH=149
               EXTRA="ieee80211n=1
ht_capab=[HT40+][SHORT-GI-20][SHORT-GI-40]" ;;
        g20)   HW=g; CH=6
               EXTRA="ieee80211n=1
ht_capab=[SHORT-GI-20]" ;;
        *)     HW=a; CH=149
               EXTRA="ieee80211n=1" ;;
    esac
    cat > "$RUN/hostapd.conf" <<EOF
interface=$IF
driver=nl80211
ssid=$SSID
hw_mode=$HW
channel=$CH
$EXTRA
country_code=CN
ieee80211d=1
auth_algs=1
wpa=2
wpa_passphrase=$PASS
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
beacon_int=100
EOF
}

ap_running() {
    iw dev "$IF" info 2>/dev/null | grep -q "ssid $SSID"
}

# 起 hostapd 并确认真的在广播; 失败返回 1
try_start() {
    hostapd -B -P "$RUN/hostapd.pid" -f "$RUN/hotspot.log" "$RUN/hostapd.conf" >/dev/null 2>&1
    sleep 3
    ap_running
}

# 把网卡重新摆回 managed 并 up, 供下一次尝试
reset_iface() {
    hostapd_stop
    ip link set "$IF" down 2>/dev/null
    sleep 1
    iw dev "$IF" set type managed 2>/dev/null
    sleep 1
    dedup_mac "$IF"
    ip addr flush dev "$IF" 2>/dev/null
    ip addr add "$AP_IP/24" dev "$IF" 2>/dev/null
    ip link set "$IF" up 2>/dev/null
    sleep 1
}
# 注意: 不再预先 `iw set type __ap`——hostapd 自己会切模式, 提前切会让
# mt7921u 报 "Match already configured / Could not configure driver mode"。
prepare_iface() {
    IF="$1"
    hostapd_stop
    ip link set "$IF" down 2>/dev/null
    sleep 1
    iw dev "$IF" set type managed 2>/dev/null
    sleep 1
    dedup_mac "$IF"
    ip addr flush dev "$IF" 2>/dev/null
    ip addr add "$AP_IP/24" dev "$IF" 2>/dev/null || return 1
    if ! ip link set "$IF" up 2>/dev/null; then
        bump_mac "$IF"
        sleep 1
        ip link set "$IF" up 2>/dev/null || return 1
    fi
    iw dev "$IF" set power_save off 2>/dev/null
    return 0
}

start() {
    # 必须检测到外置 USB 无线网卡才允许开热点; 没有就安静退出, 不占位
    IF=$(iface_pick) || {
        log "未检测到 USB 无线网卡 (wlx*), 热点不启动"
        exit 0
    }
    SSID=$(conf_val ssid); PASS=$(conf_val pass); BAND=$(conf_val band); NAT=$(conf_val nat)
    [ -n "$SSID" ] || SSID=SY910-CAM
    [ -n "$PASS" ] || PASS=sy910cam
    mkdir -p "$RUN"
    rfkill unblock all 2>/dev/null

    if ! prepare_iface "$IF"; then
        log "接口拉起失败(EBUSY), 尝试 USB 重新枚举后重试"
        reprobe_usb "$IF" || { log "ERROR: 网卡重新枚举失败"; exit 1; }
        IF=$(iface_pick) || { log "ERROR: 重枚举后仍未见 wlx*"; exit 1; }
        prepare_iface "$IF" || { log "ERROR: 网卡无法进入 AP 模式"; exit 1; }
    fi

    if [ "$BAND" = "5" ]; then
        # 5G: 先冲 80MHz, 驱动不支持就退 40MHz, 再不行退 20MHz
        gen_conf vht80
        if try_start; then
            log "AP 80MHz"
        else
            log "80MHz 起不来, 回落 40MHz"
            reset_iface; gen_conf ht40
            if try_start; then
                log "AP 40MHz"
            else
                log "40MHz 起不来, 回落 20MHz"
                reset_iface; gen_conf ht20
                try_start || { log "ERROR: hostapd 起不来, 见 $RUN/hotspot.log"; exit 1; }
            fi
        fi
    else
        gen_conf g20
        try_start || { log "ERROR: hostapd 起不来, 见 $RUN/hotspot.log"; exit 1; }
    fi

    cat > "$RUN/dnsmasq.conf" <<EOF
interface=$IF
bind-interfaces
# 热点客户端也要 DNS: port=0 会让 dnsmasq 完全不做 DNS, 手机连上后域名全解析失败。
port=53
no-resolv
server=223.5.5.5
server=114.114.114.114
dhcp-range=192.168.50.10,192.168.50.100,255.255.255.0,12h
dhcp-option=3,$AP_IP
dhcp-option=6,$AP_IP
EOF
    dnsmasq --conf-file="$RUN/dnsmasq.conf" --pid-file="$RUN/dnsmasq.pid" \
        || { log "ERROR: dnsmasq 启动失败"; stop; exit 1; }

    if [ "$NAT" != "False" ] && [ "$NAT" != "0" ]; then nat_on; fi
    printf '%s\n' "$IF" > "$RUN/iface" 2>/dev/null || true
    log "started iface=$IF ssid=$SSID band=$BAND ip=$AP_IP"
    return 0
}

stop() {
    if [ -f "$RUN/hostapd.pid" ]; then
        PID=$(cat "$RUN/hostapd.pid")
        kill "$PID" 2>/dev/null
        i=0
        while [ $i -lt 20 ]; do
            kill -0 "$PID" 2>/dev/null || break
            sleep 0.5
            i=$((i + 1))
        done
        kill -0 "$PID" 2>/dev/null && kill -9 "$PID" 2>/dev/null
    fi
    [ -f "$RUN/dnsmasq.pid" ] && kill "$(cat "$RUN/dnsmasq.pid")" 2>/dev/null
    sleep 1
    # 网卡已拔出时 iface_pick 会返回空; 仍要按上次记录的接口名拆 NAT, 不能留 MASQUERADE。
    IF=$(iface_pick 1) || IF=$(cat "$RUN/iface" 2>/dev/null) || IF=""
    nat_off
    if [ -n "$IF" ]; then
        ip addr flush dev "$IF" 2>/dev/null
        ip link set "$IF" down 2>/dev/null
        iw dev "$IF" set type managed 2>/dev/null
    fi
    rm -f "$RUN/hostapd.pid" "$RUN/dnsmasq.pid"
    log "stopped"
    return 0
}

status() {
    IF=$(iface_pick 1) || IF="none"
    HP="stopped"; DP="stopped"
    [ -f "$RUN/hostapd.pid" ] && kill -0 "$(cat "$RUN/hostapd.pid")" 2>/dev/null && HP="running"
    [ -f "$RUN/dnsmasq.pid" ] && kill -0 "$(cat "$RUN/dnsmasq.pid")" 2>/dev/null && DP="running"
    CLI=0
    [ "$IF" != "none" ] && CLI=$(iw dev "$IF" station dump 2>/dev/null | grep -c '^Station')
    echo "iface=$IF hostapd=$HP dnsmasq=$DP clients=$CLI ip=$AP_IP"
}

case "$1" in
    start)   start ;;
    stop)    stop ;;
    restart) stop; start ;;
    status)  status ;;
    *) echo "用法: $0 start|stop|restart|status"; exit 2 ;;
esac
