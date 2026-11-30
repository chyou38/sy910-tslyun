#!/bin/sh
# tsf-aic-init.sh  AIC8800D80 外置 USB WiFi 开机初始化
# 流程: a69c:5721 (MSC 存储模式) -> usb_modeswitch -> a69c:8d80 (Wlan) ->
#       aic_load_fw (下载固件, 设备重枚举为 368b:8d81) -> aic8800_fdrv 绑定 -> wlx* 接口
log() { echo "[aic-init] $*"; }

# 没插 AIC 卡就不要挡热点启动
if ! lsusb 2>/dev/null | grep -qi "a69c\|368b:8d81"; then
    log "无 AIC 网卡, 跳过"
    exit 0
fi

modprobe aic_load_fw 2>/dev/null || true

n=0
while [ $n -lt 40 ]; do
    IDS=$(lsusb 2>/dev/null | grep -i "a69c" | head -1)
    case "$IDS" in
        *5721*)
            log "MSC 模式, 执行 usb_modeswitch"
            usb_modeswitch -KQ -v a69c -p 5721 >/dev/null 2>&1
            sleep 3
            ;;
        *8d80*)
            log "已是 Wlan 模式, 载入 fdrv"
            break
            ;;
    esac
    if lsusb 2>/dev/null | grep -qi "368b:8d81"; then
        log "运行时形态 368b:8d81"
        break
    fi
    n=$((n + 1)); sleep 1
done

modprobe aic8800_fdrv 2>/dev/null || true

n=0
while [ $n -lt 25 ]; do
    for i in /sys/class/net/wlx*; do
        [ -e "$i" ] && { log "接口就绪 $(basename "$i")"; exit 0; }
    done
    n=$((n + 1)); sleep 1
done
log "未出现 wlx* 接口"
exit 0
