#!/bin/sh
# TSL 哨兵云: 把车机写入链路(OTG/USB 主控/eMMC/SD)的中断钉到最后一核。
# 用户态进程(viewer/归档/转码)全部压在 0~2, 最后一核只服务 IO 中断,
# 车机往 U 盘写数据时不会被进程抢占 CPU。
# 幂等; 重启后中断号可能变化, 由 tsf-irq-affinity.service 自动重放。
set -u

NCPU=$(nproc 2>/dev/null || echo 4)
[ "$NCPU" -ge 2 ] || exit 0          # 单核无需隔离
LAST=$((NCPU - 1))
[ -w /proc/irq/0/smp_affinity_list ] || exit 0

pin() {
    tag=$1; name=$2
    for irq in $(grep -E " $tag" /proc/interrupts 2>/dev/null | awk -F: '{print $1}' | tr -d ' '); do
        f=/proc/irq/$irq/smp_affinity_list
        [ -e "$f" ] || continue
        echo "$LAST" > "$f" 2>/dev/null && echo "irq $irq ($name) -> cpu$LAST"
    done
}

pin "dwc3" "OTG"
pin "rockchip_usb2phy" "USB PHY"
pin "ehci_hcd" "USB 主控"
pin "ohci_hcd" "USB 主控"
pin "mmc0" "eMMC"
pin "dw-mci" "SD"
exit 0
