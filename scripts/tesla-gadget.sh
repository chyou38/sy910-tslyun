#!/bin/sh
# tesla-gadget.sh - 把镜像文件导出为 USB 虚拟U盘 (mass_storage)
# 用法: tesla-gadget.sh on|off|status|restore
#
# 设计要点:
#  - 只在现有 gadget 里"追加" mass_storage 功能, 不动 ncm/acm, 所以 USB 网卡和串口不中断
#  - 绑定失败自动回滚, 避免设备从 USB 上消失
#  - 所有设备路径自动探测, 不写死

[ -f /etc/tesla-sentry.conf ] && . /etc/tesla-sentry.conf

: "${TSF_DIR:=/opt/tesla-sentry}"
: "${TSF_IMG:=$TSF_DIR/teslacam.img}"
: "${TSF_LOG_DIR:=$TSF_DIR}"
IMG="$TSF_IMG"
# backing 解析: 显式镜像文件优先; 直挂模式按 exFAT 容量找实际盘;
# 最后才兜底当前 /mnt/tesla 挂载点。不依赖卷标、UUID 或固定盘符。
resolve_img() {
    # 1) 显式配置的普通镜像文件仍可用；软链（如 tslacam.dev）不作为盘名绑定，
    #    因为盘符 sda→sdb 后软链可能过期。
    if [ -n "$TSF_IMG" ] && [ "$TSF_IMG" != "AUTO" ] && [ -e "$TSF_IMG" ] && [ ! -L "$TSF_IMG" ]; then
        readlink -f "$TSF_IMG"; return 0
    fi
    # 兼容镜像模式：软链指向普通文件仍可用；软链指向块设备则视为旧盘符，跳过。
    if [ -L "$TSF_IMG" ]; then
        tgt=$(readlink -f "$TSF_IMG" 2>/dev/null)
        if [ -n "$tgt" ] && [ -f "$tgt" ]; then echo "$tgt"; return 0; fi
    fi
    # 2) 通用 U 盘：按 exFAT 容量自动找，不依赖卷标/UUID/软链。
    #    先于 findmnt 使用，避免 /mnt/tesla 还挂着一个已经换掉的旧盘。
    if [ -x "$TSF_DIR/tsf-find-disk.sh" ]; then
        found=$(sh "$TSF_DIR/tsf-find-disk.sh" 2>/dev/null)
        if [ -n "$found" ] && [ -b "$found" ]; then echo "$found"; return 0; fi
    fi
    # 3) 兜底：当前 /mnt/tesla 实际挂载的块设备。
    src=$(findmnt -n -o SOURCE /mnt/tesla 2>/dev/null)
    if [ -n "$src" ] && [ -b "$src" ]; then readlink -f "$src"; return 0; fi
    return 1
}
LOG="$TSF_LOG_DIR/tesla-gadget.log"
CONF_NAME="${TSF_GADGET_CONFIG:-c.1}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# --- 自动探测 ---
find_gadget() {
    if [ -n "$TSF_GADGET" ] && [ -d "$TSF_GADGET" ]; then echo "$TSF_GADGET"; return 0; fi
    for d in /sys/kernel/config/usb_gadget/*/; do
        [ -d "$d/configs" ] && { echo "${d%/}"; return 0; }
    done
    return 1
}

GADGET=$(find_gadget) || { echo "ERROR: 找不到 USB gadget (configfs 未挂载?)"; exit 1; }
UDC=$(ls /sys/class/udc/ 2>/dev/null | head -1)
[ -z "$UDC" ] && { echo "ERROR: 没有 USB Device 控制器 (UDC)"; exit 1; }

# configfs 里的配置名可能不叫 c.1
[ -d "$GADGET/configs/$CONF_NAME" ] || CONF_NAME=$(ls "$GADGET/configs" 2>/dev/null | head -1)

FUNC_DIR="$GADGET/functions/mass_storage.0"
LINK="$GADGET/configs/$CONF_NAME/massstorage"

state() { cat "/sys/class/udc/$UDC/state" 2>/dev/null; }
bind()   { echo "$UDC" > "$GADGET/UDC"; }
unbind() { echo "" > "$GADGET/UDC"; }

# USB 网卡总开关: /etc/usb-gadget-mode.conf 的 USB_NET_ENABLE=0 时只保留 acm+车机U盘。
usb_net_enabled() {
    v=$(sed -n 's/^USB_NET_ENABLE=//p' /etc/usb-gadget-mode.conf 2>/dev/null | head -1)
    case "$v" in
        0|off|false|no) return 1 ;;
        *) return 0 ;;
    esac
}

strip_usb_net() {
    for link in rndis.usb0 ecm.usb0; do
        rm -f "$GADGET/configs/$CONF_NAME/$link" 2>/dev/null || true
    done
    for fn in rndis.usb0 ecm.usb0; do
        [ -d "$GADGET/functions/$fn" ] || continue
        find "$GADGET/functions/$fn" -depth -type d -exec rmdir {} \; 2>/dev/null || true
    done
    rm -f "$GADGET/os_desc/c.1" 2>/dev/null || true
    [ -e "$GADGET/os_desc/use" ] && echo 0 > "$GADGET/os_desc/use" 2>/dev/null || true
    echo 0x0102 > "$GADGET/idProduct" 2>/dev/null || true
    echo "SY910 ACM" > "$GADGET/strings/0x409/product" 2>/dev/null || true
    echo "acm" > "$GADGET/configs/$CONF_NAME/strings/0x409/configuration" 2>/dev/null || true
}

# UDC unbind/rebind 会重建 usb0，静态 IP 会被清空；每次 bind 后必须补回，
# 并让 DHCP 服务重新解析新的 ifindex。否则 Mac 会落到 169.254。
usb0_up() {
    usb_net_enabled || return 0
    i=0
    while [ $i -lt 10 ]; do
        ip link show usb0 >/dev/null 2>&1 && break
        i=$((i + 1)); sleep 1
    done
    ip link set usb0 up 2>/dev/null || true
    ip addr replace 10.10.10.2/24 dev usb0 2>/dev/null || true
    if command -v systemctl >/dev/null 2>&1; then
        systemctl restart usb0-dhcpd >/dev/null 2>&1 || true
    fi
}

status() {
    IMG=$(resolve_img 2>/dev/null) || IMG="$TSF_IMG"
    echo "gadget : $GADGET (config=$CONF_NAME)"
    echo "udc    : $UDC  state=$(state)"
    if usb_net_enabled; then echo "net    : on"; else echo "net    : off (只保留车机U盘)"; fi
    echo "lun    : $(cat "$FUNC_DIR/lun.0/file" 2>/dev/null || echo '未挂载')"
    if [ -b "$IMG" ]; then
        sz=$(cat "/sys/class/block/$(basename "$(readlink -f "$IMG")")/size" 2>/dev/null)
        echo "image  : $IMG (block device, $(( ${sz:-0} / 2097152 )) GiB)"
    else
        echo "image  : $IMG ($(du -sh "$IMG" 2>/dev/null | cut -f1) 实际占用)"
    fi
    echo "--- gadget 功能 ---"
    ls "$GADGET/configs/$CONF_NAME/" 2>/dev/null | grep -v '^max_speed$'
}

do_on() {
    # 开机时盘还没枚举出来不算服务失败：先空转，hotplug 会在盘出现后重建。
    IMG=$(resolve_img) || { echo "WAIT-DISK: 还没有可用的车机盘"; exit 0; }
    [ -b "$IMG" ] || [ -f "$IMG" ] || { echo "WAIT-DISK: 设备暂不可用: $IMG"; exit 0; }
    if [ -e "$FUNC_DIR" ] && [ "$(cat "$FUNC_DIR/lun.0/file" 2>/dev/null)" = "$IMG" ]; then
        usb0_up
        echo "ALREADY-ON"; exit 0
    fi
    log "=== ON: exporting $IMG ==="
    unbind; sleep 1
    usb_net_enabled || strip_usb_net

    mkdir -p "$FUNC_DIR"
    echo 1 > "$FUNC_DIR/lun.0/removable"
    echo "$IMG" > "$FUNC_DIR/lun.0/file"
    # 链接已存在(含悬空链接)时不要再 ln, configfs 下会报 Operation not permitted
    if [ ! -L "$LINK" ] && [ ! -e "$LINK" ]; then ln -sf "$FUNC_DIR" "$LINK"; fi

    bind; sleep 3
    usb0_up
    st=$(state)
    log "state after bind: $st"
    # 原版只认 configured / addressed —— 那是写在"设备已插在车机上"的前提下的。
    # SY910 这种可以脱离车机调试的板子, 没插主机会停在 not attached / powered,
    # 绑定其实是成功的, 不能因此回滚。真正失败时 state 为空或报错。
    case "$st" in
        configured|addressed|powered|attached|default|"not attached")
            : ;;
        *)
            log "BIND FAILED, rolling back"
            unbind 2>/dev/null
            rm -f "$LINK" 2>/dev/null
            rmdir "$FUNC_DIR" 2>/dev/null
            sleep 1
            bind; sleep 2
            usb0_up
            echo "ERROR: 绑定失败已回滚, state=$(state)"; exit 1
            ;;
    esac
    echo "TESLA-GADGET-ON (state=$st)"
}

do_off() {
    log "=== OFF: removing mass_storage ==="
    unbind; sleep 1
    rm -f "$LINK" 2>/dev/null
    rmdir "$FUNC_DIR" 2>/dev/null
    bind; sleep 2
    usb0_up
    log "state: $(state)"
    echo "TESLA-GADGET-OFF (state=$(state))"
}

# 只重新绑定 UDC (镜像管理模式结束后用)
do_restore() {
    bind; sleep 2
    usb0_up
    log "restore bind, state=$(state)"
    echo "RESTORED (state=$(state))"
}

case "$1" in
    on)      do_on ;;
    off)     do_off ;;
    restore) do_restore ;;
    status)  status ;;
    *) echo "用法: $0 on|off|restore|status"; exit 2 ;;
esac
