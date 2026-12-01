#!/bin/sh
# 板载 wlan0 配网 AP（不依赖外置 USB 网卡）
# 用法: tsf-ap.sh up | down | boot | status | led-on | led-off
#   up      : 起配网 AP（SY910-Setup / 192.168.4.1:8080；WiFi 灯快闪）
#   down    : 拆 AP，重载驱动，把 wlan0 交回 NetworkManager（之后由调用方 nmcli con up）
#   boot    : 常驻网络引导（systemd 里跑，一直不退出）
#             · 有已保存 WiFi: 一直搜索/重连，能连上就连
#             · 无默认路由且无有线 IPv4 持续 120 秒: 自动起配网 AP（没有 WiFi、没有 USB 有线网卡时兜底）
#             · AP 模式下（/run/tsf-ap.on 存在）只待机，不碰接口
#   status  : 输出 ap / sta
#   led-on  : 只开 AP 模式指示灯（调试用，不动网络）
#   led-off : 只关 AP 模式指示灯（调试用，不动网络）
set -u

IFACE=wlan0
CONF=/opt/tesla-sentry/ap.json
STATE=/run/tsf-ap.on
PENDING=/run/tsf-ap.pending
PIDFILE=/run/tsf-ap-watch.pid
LEDSTATE=/run/tsf-ap.led
HPC=/run/tsf-ap-hostapd.conf
DMC=/run/tsf-ap-dnsmasq.conf
LOG=/var/log/tsf-ap.log
HPLOG=/var/log/tsf-ap-hostapd.log
PORTAL=/opt/tesla-sentry/ap-portal.py
# 无默认路由（没有 WiFi、没有 USB 有线网卡/DHCP）多久后自动起配网 AP。
# 必须晚于无线固件安全窗口，避免开机早期切 __ap 把 sprdwl 卡死。
AUTO_AP_AFTER=120

log() { echo "[$(date '+%F %T')] $*" >>"$LOG"; }

get() {
  python3 - "$CONF" "$1" "$2" <<'PY' 2>/dev/null
import json, sys
p, k, d = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    v = json.load(open(p, encoding="utf-8")).get(k, d)
except Exception:
    v = d
print(v)
PY
}

[ -f "$CONF" ] || cat >"$CONF" <<'EOF'
{
  "ssid": "SY910-Setup",
  "psk": "244466666",
  "channel": 6,
  "ip": "192.168.4.1",
  "prefix": 24,
  "mode": "auto"
}
EOF

SSID=$(get ssid SY910-Setup)
PSK=$(get psk 244466666)
CH=$(get channel 6)
IP=$(get ip 192.168.4.1)
PFX=$(get prefix 24)

# ---------------- AP 模式指示灯 ----------------
# 语义（与 /usr/local/bin/sy910-led.sh 一致）:
#   白灯 net-green = WiFi 侧白灯, 红灯 ir = WiFi 侧红灯
#   AP 模式: 白灯 0.2s 快闪, 红灯灭; sy910-led.sh 在 AP 期间不接管
_led_pick() { for c in "$@"; do [ -e "/sys/class/leds/$c/brightness" ] && { echo "/sys/class/leds/$c"; return 0; }; done; return 1; }

ap_led_on() {
  W=$(_led_pick net-green wifi-green)
  R=$(_led_pick ir wifi-red)
  if [ -z "$W" ]; then
    log "没找到 WiFi 白灯节点, 跳过指示灯"
    return 1
  fi
  echo none >"$W/trigger" 2>/dev/null
  echo timer >"$W/trigger" 2>/dev/null
  echo 200 >"$W/delay_on" 2>/dev/null
  echo 200 >"$W/delay_off" 2>/dev/null
  echo 1 >"$W/brightness" 2>/dev/null
  if [ -n "$R" ]; then
    echo none >"$R/trigger" 2>/dev/null
    echo 0 >"$R/brightness" 2>/dev/null
  fi
  touch "$LEDSTATE"
  log "AP 模式指示灯: WiFi 灯快闪"
  return 0
}

ap_led_off() {
  rm -f "$LEDSTATE"
  W=$(_led_pick net-green wifi-green)
  R=$(_led_pick ir wifi-red)
  if [ -n "$W" ]; then
    echo none >"$W/trigger" 2>/dev/null
    echo 0 >"$W/brightness" 2>/dev/null
  fi
  if [ -n "$R" ]; then
    echo none >"$R/trigger" 2>/dev/null
    echo 0 >"$R/brightness" 2>/dev/null
  fi
  [ -x /usr/local/bin/sy910-led.sh ] && /usr/local/bin/sy910-led.sh >/dev/null 2>&1
  log "AP 模式指示灯已关闭, 状态灯交还 sy910-led"
  return 0
}

ap_stop_soft() {
  pkill -f "$PORTAL" 2>/dev/null
  [ -f /run/tsf-ap-dnsmasq.pid ] && kill "$(cat /run/tsf-ap-dnsmasq.pid)" 2>/dev/null
  pkill -x hostapd 2>/dev/null
  rm -f /run/tsf-ap-dnsmasq.pid "$STATE" "$PENDING"
  sleep 1
  ap_led_off
}

# 起 hostapd: mode=up 先自己把链路拉起来; mode=down 留给 hostapd 自己拉
# (sprdwl 在"链路已被拉起"的状态下偶发 "Failed to set beacon parameters",
#  换一种顺序再试一次比直接放弃成功率高)
_hp_try() {
  _mode=$1
  pkill -x hostapd 2>/dev/null
  sleep 1
  ip link set "$IFACE" down 2>/dev/null
  ip addr flush dev "$IFACE" >/dev/null 2>&1
  iw dev "$IFACE" set type managed 2>/dev/null
  sleep 1
  iw dev "$IFACE" set type __ap 2>/dev/null
  if [ "$_mode" = up ]; then
    ip link set "$IFACE" up 2>/dev/null
    ip addr add "$IP/$PFX" dev "$IFACE" 2>/dev/null
  fi
  : >"$HPLOG"
  hostapd -B -f "$HPLOG" "$HPC" >/dev/null 2>&1
  sleep 3
  if ! pgrep -x hostapd >/dev/null; then
    return 1
  fi
  if [ "$_mode" = down ]; then
    ip link set "$IFACE" up 2>/dev/null
    ip addr add "$IP/$PFX" dev "$IFACE" 2>/dev/null
  fi
  # 光有进程不算成功: 接口上必须真挂着 ssid
  iw dev "$IFACE" info 2>/dev/null | grep -qF "ssid $SSID" || return 1
  return 0
}

# 切 AP 前先把常驻网络引导进程停掉: 它在重试时会对 wlan0 做 rescan / con up,
# 正好撞上 hostapd 起 AP 的窗口, 会把接口和 beacon 打坏 (实测: AP 灯亮了但 SSID 不广播)
_kill_watcher() {
  _wp=$(cat "$PIDFILE" 2>/dev/null)
  [ -n "$_wp" ] || return 0
  [ "$_wp" = "$$" ] && return 0
  if tr '\0' ' ' <"/proc/$_wp/cmdline" 2>/dev/null | grep -q "tsf-ap.sh boot"; then
    log "暂停网络引导进程 (pid $_wp) 以切 AP"
    kill "$_wp" 2>/dev/null
    sleep 1
  fi
}

ap_up() {
  if [ -f "$STATE" ] && pgrep -x hostapd >/dev/null; then
    log "AP 已在运行"
    ap_led_on
    return 0
  fi
  # WiFi 已连接时不启动热点：用户要求有 WiFi 就优先用 WiFi
  if _wifi_associated; then
    log "已有 WiFi 连接 ($(_cur_ssid)), 不启动热点"
    return 1
  fi
  log "切换板载 $IFACE 到 AP 模式 ssid=$SSID ch=$CH ip=$IP"
  # 先立 PENDING 标记: 网络引导进程任何网络操作前都会看它, 不会再来抢接口
  touch "$PENDING"
  _kill_watcher
  iw reg set CN 2>/dev/null
  rfkill unblock wifi 2>/dev/null
  nmcli dev set "$IFACE" managed no >/dev/null 2>&1
  # wpa_supplicant 还占着 nl80211 时，sprdwl 的 set type __ap 会静默失败，
  # hostapd 随后报 "Interface wlan0 wasn't started"。切 AP 前必须停掉它。
  systemctl stop wpa_supplicant 2>/dev/null
  pkill -x wpa_supplicant 2>/dev/null
  sleep 1
  ip link set "$IFACE" down 2>/dev/null
  ip addr flush dev "$IFACE" >/dev/null 2>&1
  # sprdwl 驱动必须先把接口类型切成 __ap, 否则 hostapd 报
  # "Registration to specific type not supported / Could not set channel", AP 起不来
  iw dev "$IFACE" set type __ap 2>/dev/null

  if [ "$CH" -gt 14 ] 2>/dev/null; then HWMODE=a; else HWMODE=g; fi
  cat >"$HPC" <<EOF
interface=$IFACE
driver=nl80211
ssid=$SSID
hw_mode=$HWMODE
channel=$CH
wpa=2
wpa_passphrase=$PSK
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
auth_algs=1
ieee80211n=1
ignore_broadcast_ssid=0
EOF

  if _hp_try up; then
    :
  elif _hp_try down; then
    log "首试失败(链路已 up), 改由 hostapd 自己拉起链路后成功"
  else
    log "hostapd 启动失败: $(tail -3 "$HPLOG" 2>/dev/null | tr '\n' ' ')"
    # 失败后必须把接口从 __ap / managed=no 状态拉回来, 否则会一直卡死,
    # 连原来的 WiFi 也回不去 (只能断电)。ap_down 会重载驱动交回 NetworkManager。
    ap_down
    return 1
  fi

  # DNS 必须真跑起来: 所有域名都解析到盒子自己, iPhone/安卓一连上就会弹"登录"页
  # (原来的 port=0 等于不提供 DNS, iOS 只会报"无互联网", 不会跳转)
  cat >"$DMC" <<EOF
interface=$IFACE
bind-interfaces
port=53
no-resolv
no-hosts
address=/#/$IP
dhcp-range=192.168.4.100,192.168.4.150,12h
dhcp-option=3,$IP
dhcp-option=6,$IP
dhcp-option=114,http://$IP/
EOF
  dnsmasq --conf-file="$DMC" --pid-file=/run/tsf-ap-dnsmasq.pid >/dev/null 2>&1
  [ -f "$PORTAL" ] && { nohup python3 "$PORTAL" "$IP" >/dev/null 2>&1 & }

  touch "$STATE"
  rm -f "$PENDING"
  ap_led_on
  log "AP 就绪: ssid=$SSID ip=$IP"
  return 0
}

ap_down() {
  # 没有真正在跑 AP 时绝不能碰 wlan0：以前这里无条件重载 sprdwl_ng，
  # 网页把热点切到“自动/关闭”时即使 AP 没起来也会把正常 WiFi 打断。
  if [ ! -f "$STATE" ] && ! pgrep -x hostapd >/dev/null 2>&1; then
    _itype=$(iw dev "$IFACE" info 2>/dev/null | sed -n 's/^[[:space:]]*type //p' | head -1)
    if [ "$_itype" != "AP" ] && [ "$_itype" != "__ap" ]; then
      rm -f "$PENDING"
      log "AP 未运行, 跳过拆 AP (保护当前 WiFi: type=${_itype:-unknown})"
      return 0
    fi
  fi
  log "拆 AP, 重载 sprdwl_ng 交回 NetworkManager"
  ap_stop_soft
  ip addr flush dev "$IFACE" >/dev/null 2>&1
  ip link set "$IFACE" down 2>/dev/null
  # 顺序关键: 先设 CN 再 modprobe, 否则驱动按 country 00 建扫描表, 149-165 还是没有
  iw reg set CN 2>/dev/null
  modprobe -r sprdwl_ng 2>/dev/null
  sleep 1
  modprobe sprdwl_ng 2>/dev/null
  sleep 5
  iw reg set CN 2>/dev/null
  nmcli dev set "$IFACE" managed yes >/dev/null 2>&1
  sleep 2
  log "STA 模式已恢复 (交换: $(nmcli -t -f DEVICE,STATE dev status 2>/dev/null | grep "^$IFACE:" | cut -d: -f2))"
  # 网络引导进程若被停过(切 AP 时 kill), 这里把它拉回来
  if command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet tsf-net-fallback || systemctl start tsf-net-fallback >/dev/null 2>&1
  fi
  return 0
}

# 等到开机 uptime 达到 N 秒再动无线: 固件就绪前 start_ap 必失败且会把接口卡死
_wait_radio_ready() {
  _need=${1:-95}
  _up=$(cut -d' ' -f1 /proc/uptime | cut -d. -f1)
  [ -z "$_up" ] && return 0
  if [ "$_up" -ge "$_need" ]; then return 0; fi
  log "等待无线固件就绪 (uptime ${_up}s, 目标 ${_need}s)"
  while [ "$_up" -lt "$_need" ]; do
    sleep 3
    _up=$(cut -d' ' -f1 /proc/uptime | cut -d. -f1)
    [ -z "$_up" ] && break
  done
  log "无线固件等待结束 (uptime ${_up}s)"
}

_route_ok() { ip -4 route show default dev "$IFACE" 2>/dev/null | grep -q .; }

# 任意默认路由都算有网络：WiFi、USB 有线网卡、甚至车机 USB 网卡。
# 只看 wlan0 会把"USB 网卡已经上网"误判成没网，从而错误地起 AP。
_any_uplink() { ip -4 route show default 2>/dev/null | grep -q .; }

# wlan0 已经关联某个 WiFi（即使还没拿到 DHCP/默认路由）也算“有 WiFi”。
# 自动热点必须让位于 STA，绝不能为了起 AP 把正在连接/已连上的 WiFi 打断。
_wifi_associated() {
  # NetworkManager 认为 connected/connecting 时也算有 WiFi：
  # 尤其是刚连上还没拿到 DHCP 的窗口，绝不能切 __ap。
  nmcli -t -f DEVICE,TYPE,STATE dev status 2>/dev/null \
    | grep -qE "^$IFACE:.*:(connected|connecting)$" && return 0
  iw dev "$IFACE" info 2>/dev/null | grep -qE '^[[:space:]]*ssid[[:space:]]+[^[:space:]]'
}

# 有线网卡（含 USB enx00e04c...）是否已经拿到 IPv4。
# 有 IP 但没有默认路由时仍算"本地有网"，不要抢 wlan0 去起 AP。
_wired_has_ipv4() {
  for _d in /sys/class/net/en* /sys/class/net/eth*; do
    [ -e "$_d" ] || continue
    _n=${_d##*/}
    ip -4 -o addr show dev "$_n" 2>/dev/null | grep -q "inet " && return 0
  done
  return 1
}

_saved_count() {
  nmcli -t -f NAME,TYPE con show 2>/dev/null | grep -c ":802-11-wireless$"
}

# 已保存的无线配置名单（nmcli -t 会把名字里的冒号转义成 \:，最后一段类型字段不带转义）
_saved_profiles() {
  nmcli -t -f NAME,TYPE con show 2>/dev/null | sed -n 's/:802-11-wireless$//p'
}

_profile_ssid() {
  nmcli -t -f 802-11-wireless.ssid con show "$1" 2>/dev/null \
    | sed -n '1s/^802-11-wireless.ssid:/ /p' | sed 's/^ //'
}

# 生成按 autoconnect-priority 从高到低排序的名单文件（名字里可能有空格，必须按行读）
# 输出的是文件路径，调用方按行读
_profile_file() {
  _pf=/tmp/tsf-profiles.$$.txt
  : >"$_pf"
  _saved_profiles | while IFS= read -r n; do
    [ -n "$n" ] || continue
    pr=$(nmcli -t -f connection.autoconnect-priority con show "$n" 2>/dev/null | sed -n '1s/^connection.autoconnect-priority:/ /p' | tr -d ' ')
    case "$pr" in ''|*[!0-9]*) pr=0 ;; esac
    printf '%03d|%s\n' "$pr" "$n" >>"$_pf"
  done
  sort -t'|' -k1,1nr "$_pf" | cut -d'|' -f2- >"$_pf.sorted"
  mv "$_pf.sorted" "$_pf"
  echo "$_pf"
}

_scan_has() {
  _want=$1
  [ -n "$_want" ] || return 1
  nmcli -t -f SSID dev wifi list 2>/dev/null | sed 's/^SSID://' | grep -Fqx -- "$_want"
}

_cur_ssid() {
  iw dev "$IFACE" info 2>/dev/null | sed -n 's/^\tssid //p'
}

# NetworkManager 正在连接/已激活时不要再去 con up，否则会拆掉正在建立的链路
_nm_busy() {
  nmcli -t -f GENERAL.STATE dev show "$IFACE" 2>/dev/null \
    | grep -qE 'connecting|activated|deactivating'
}

# 坑: 开机时驱动按 country 00 初始化, 扫不到 UNII-3(149/5745), 表现为「5G 又不见了」。
# 只要扫不到 5745-5825 就重载一次 sprdwl_ng (此时 reg 已是 CN), 5G 立刻回来。
_heal_5g() {
  # 已经连上/正在连接就不能重载驱动: 会把用户正在用的 WiFi 直接打断
  [ -n "$(_cur_ssid)" ] && return 1
  _nm_busy && return 1
  _freqs=$(nmcli -t -f FREQ dev wifi list 2>/dev/null)
  # 开机早期扫描表为空是固件没就绪，不是"没有 5G"; 此时重载只会制造断网
  [ -z "$_freqs" ] && { log "扫描表为空, 暂不重载驱动"; return 1; }
  echo "$_freqs" | grep -qE "^5(7[0-9]{2}|8[0-2][0-9]) MHz" && return 1
  log "扫不到 5G 高频段 149-165 -> 重载驱动自愈"
  iw reg set CN 2>/dev/null
  modprobe -r sprdwl_ng 2>/dev/null
  sleep 1
  modprobe sprdwl_ng 2>/dev/null
  sleep 6
  iw reg set CN 2>/dev/null
  nmcli dev set "$IFACE" managed yes >/dev/null 2>&1
  sleep 4
  return 0
}

# 扫一遍，把当前能看见的已保存网络按优先级逐个试连
# force=1 时即使扫描表里一条都看不见，也硬试优先级最高的一条（隐藏 SSID 兜底）
_try_saved() {
  _rescan=${1:-1}
  _force=${2:-0}
  # AP 正在起/已在跑时绝不能扫网或 con up: 会把 hostapd 的 beacon 打断
  [ -f "$STATE" ] || [ -f "$PENDING" ] && return 0
  # 接口已经关联上时不要再 nmcli con up: 会拆掉当前连接再重连,
  # 用户看到的就是"WiFi 连上又断一下再连上"
  if [ -n "$(_cur_ssid)" ] || _nm_busy; then return 0; fi
  if [ "$_rescan" = 1 ]; then
    # sprdwl 的扫描可能卡很久; 加超时, 避免扫描期间把整个引导流程拖住
    timeout -k 5 20 nmcli dev wifi rescan >/dev/null 2>&1
    sleep 4
  fi
  # 扫描期间 NetworkManager 可能已经自己连上了; 这里必须再查一次,
  # 否则扫描一结束就 con up，正好把刚建立的连接拆掉
  if [ -n "$(_cur_ssid)" ] || _nm_busy; then return 0; fi
  _pf=$(_profile_file)
  [ -f "$_pf" ] || return 0
  _hit=0
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    [ -f "$STATE" ] && break
    _s=$(_profile_ssid "$n")
    [ -z "$_s" ] && _s=$n
    if _scan_has "$_s" || _scan_has "$n"; then
      _hit=1
      log "尝试连接已保存网络: $n"
      timeout 30 nmcli con up "$n" >/dev/null 2>&1
      sleep 3
      _route_ok && break
    fi
  done <"$_pf"
  if [ "$_hit" -eq 0 ] && [ "$_force" = 1 ] && [ ! -f "$STATE" ]; then
    n=$(sed -n '1p' "$_pf")
    if [ -n "$n" ]; then
      log "扫描表里没有可见的已保存网络, 仍试一次: $n"
      timeout 30 nmcli con up "$n" >/dev/null 2>&1
      sleep 3
    fi
  fi
  rm -f "$_pf"
}

# 一条已保存 WiFi 都没有: 按旧逻辑直接起 AP
_ap_when_no_saved() {
  # 坑: 上电 30s 左右 sprdwl_ng 的固件还没就绪, start_ap 必然报
  #     nl80211: Beacon set failed -12 (ENOMEM) + sprdwl_change_beacon failed
  # 而且失败一次接口就 wedge (set type managed 返回 EINVAL), 之后任何重试都不会成功, 只能断电。
  # 实测: uptime 30s 必失败, uptime 104s 一次就成。
  # 折中: 先做一次「预热扫描」把固件射频走通; 即使扫通也必须等到 uptime>=110s
  # 再切 AP, 否则 hostapd 仍可能报 "Interface wlan0 wasn't started" 并把 SDIO 卡死。
  _up=$(cut -d' ' -f1 /proc/uptime | cut -d. -f1)
  if [ -z "$_up" ] || [ "$_up" -lt 90 ]; then
    log "预热扫描 (uptime ${_up:-?}s)"
    i=0
    while [ "$i" -lt 2 ]; do
      nmcli dev wifi rescan >/dev/null 2>&1
      sleep 9
      if nmcli -t -f SSID dev wifi list 2>/dev/null | grep -q .; then
        log "预热扫描成功 -> 等待固件完全就绪再切 AP"
        break
      fi
      i=$((i + 1))
    done
    log "预热扫描未扫到任何 AP -> 继续等待固件就绪后切 AP"
  fi
  _wait_radio_ready 110
  # 预热/等待期间 WiFi 可能已经关联上（哪怕 DHCP 还没回来），不能抢接口
  if _wifi_associated || _any_uplink || _wired_has_ipv4; then
    log "等待期间已发现 WiFi 或有线网络, 取消自动 AP"
    return 0
  fi
  ap_up
  return 0
}

# 无默认路由持续 AUTO_AP_AFTER 秒 -> 自动起配网 AP。
# AP 只由引导进程触发一次；失败不反复重试，避免把 sprdwl 接口反复切坏。
_maybe_auto_ap() {
  [ -f "$STATE" ] || [ -f "$PENDING" ] && return 0
  # 网页把热点设为“关闭”时不自动起；只有 auto（默认）才允许无网兜底。
  # 每次循环重新读，网页改完不用重启守护进程。
  _mode=$(get mode auto)
  [ "$_mode" = "auto" ] || { _auto_ap_since=0; _auto_ap_tried=0; return 0; }
  # 有 WiFi 就优先用 WiFi：自动热点只在“没有任何 WiFi 关联/有线网络”时才计时
  if _wifi_associated || _any_uplink || _wired_has_ipv4; then
    _auto_ap_since=0
    _auto_ap_tried=0
    return 0
  fi
  _up=$(cut -d' ' -f1 /proc/uptime | cut -d. -f1)
  [ -z "$_up" ] && return 0
  if [ "${_auto_ap_since:-0}" -eq 0 ]; then
    _auto_ap_since=$_up
    log "无默认路由且无有线 IPv4: 开始计时 ${AUTO_AP_AFTER}s 后自动起配网 AP (uptime ${_up}s)"
    return 0
  fi
  _elapsed=$((_up - _auto_ap_since))
  [ "$_elapsed" -lt "$AUTO_AP_AFTER" ] && return 0
  [ "${_auto_ap_tried:-0}" -eq 1 ] && return 0
  _auto_ap_tried=1
  log "连续 ${_elapsed}s 无网络(无默认路由且无有线 IP)，自动开启配网热点"
  _ap_when_no_saved || log "自动热点启动失败，等待手动启用"
  return 0
}

boot_check() {
  log "开机网络引导启动 (常驻)"
  echo $$ >"$PIDFILE"
  iw reg set CN 2>/dev/null
  _ap_tries=0
  _healed=0
  _round=0
  _auto_ap_since=0
  _auto_ap_tried=0

  # 开机先让 NetworkManager 自己连已保存 WiFi，最多等 60 秒。
  # 以前这里立刻做 5G 自愈 + 扫描 + nmcli con up，会在 NM 已经连上之后再拆一次连接，
  # 表现就是"上电先连上 WiFi，红灯闪一下，再重新连上"。
  _gup=$(cut -d' ' -f1 /proc/uptime | cut -d. -f1)
  _gend=$((_gup + 60))
  while [ "$_gup" -lt "$_gend" ]; do
    if [ -f "$STATE" ] || [ -f "$PENDING" ]; then
      break
    fi
    if _any_uplink; then
      log "已有默认网络 (wlan0=$(_cur_ssid)), 引导进程不干预"
      break
    fi
    sleep 5
    _gup=$(cut -d' ' -f1 /proc/uptime | cut -d. -f1)
  done

  while :; do
    # 手动/配网 AP 运行中: 不碰接口，只待机 (PENDING 表示 AP 正在起, 同样不许动)
    if [ -f "$STATE" ] || [ -f "$PENDING" ]; then
      if [ -f "$STATE" ]; then
        # 健康检查: hostapd 进程没了 / 接口没在广播 SSID -> 自动拆 AP 回 STA,
        # 绝不把盒子永久留在"灯在闪但连不上"的 AP 状态
        if ! pgrep -x hostapd >/dev/null; then
          log "AP 进程已不在 -> 自动拆 AP, 回 STA 重连"
          ap_down
        elif ! iw dev "$IFACE" info 2>/dev/null | grep -qF "ssid $SSID"; then
          log "AP 没在广播 SSID -> 自动拆 AP, 回 STA 重连"
          ap_down
        fi
      fi
      sleep 8
      continue
    fi
    if _any_uplink; then
      _auto_ap_since=0
      _auto_ap_tried=0
      _ap_tries=0
      _round=0
      sleep 12
      continue
    fi

    # 没有任何默认路由（没有 WiFi、没有 USB 有线网卡/DHCP）时，
    # 持续 AUTO_AP_AFTER 秒后自动起配网 AP；只触发一次。
    _maybe_auto_ap

    nsaved=$(_saved_count)
    if [ "${nsaved:-0}" -eq 0 ]; then
      _round=0
      # 干净首启没有已保存 WiFi，也先把 5.8G 扫描表校一次。
      # 否则驱动按 world 初始化，网页扫描只看到 2.4/5.2，
      # 用户选不到 149 信道的 OnePiece_5G。
      if [ "${_healed:-0}" -eq 0 ] && [ -n "$(nmcli -t -f FREQ dev wifi list 2>/dev/null)" ]; then
        _heal_5g || true
        _healed=1
      fi
      # 没有已保存 WiFi 时不立刻切 AP：等无线固件安全窗口，并给自动热点计时。
      # 早期切 __ap 会触发 WCN CMD_RSP_TIMEOUT / SDIO probe -123，只能断电恢复。
      if [ "${_ap_tries:-0}" -eq 0 ]; then
        log "无已保存 WiFi: 等待自动热点(无网络 ${AUTO_AP_AFTER}s 后)或网页手动启用"
        _ap_tries=1
      fi
      sleep 30
      continue
    fi

    _ap_tries=0

    _round=$((_round + 1))
    if [ $((_round % 3)) -eq 1 ]; then
      _try_saved 1
    elif [ $((_round % 6)) -eq 0 ]; then
      _try_saved 0 1
    else
      _try_saved 0
    fi
    if _route_ok; then
      log "已连上 ($(_cur_ssid)), 进入守护"
      sleep 10
      continue
    fi
    # 先正常试连；确实没连上、且接口还没关联时才做 5G 自愈。
    # 已连上时重载 sprdwl 会把用户正在用的 WiFi 直接打断。
    if [ "$_healed" -eq 0 ] && [ -z "$(_cur_ssid)" ]; then
      _heal_5g && _healed=1
    fi
    if [ $((_round % 8)) -eq 0 ]; then
      log "第 ${_round} 轮仍无网络, 继续搜索已保存 WiFi (持续无网络将自动起 AP)"
    fi
    sleep 6
  done
}

case "${1:-status}" in
  up) ap_up ;;
  down) ap_down ;;
  boot) boot_check ;;
  status) [ -f "$STATE" ] && echo ap || echo sta ;;
  led-on) ap_led_on ;;
  led-off) ap_led_off ;;
  *) echo "用法: $0 up|down|boot|status|led-on|led-off" >&2; exit 2 ;;
esac
