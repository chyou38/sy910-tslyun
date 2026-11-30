#!/bin/sh
# tsf-find-disk.sh - 定位「车机盘」分区 (输出一个块设备路径)
#
# 优先级:
#   1) 配置里显式给出的 TSF_DISK_UUID (可选，不依赖盘名/标签)
#   2) 所有 exFAT 分区里最大的那个 (通用 U 盘，不认卷标)
#
# 不再匹配 TESLA/TeslaCam 等标签；盘符 sda→sdb、换任意品牌 U 盘都不影响。

[ -f /etc/tesla-sentry.conf ] && . /etc/tesla-sentry.conf

if [ -n "$TSF_DISK_UUID" ] && [ -e "/dev/disk/by-uuid/$TSF_DISK_UUID" ]; then
    readlink -f "/dev/disk/by-uuid/$TSF_DISK_UUID"; exit 0
fi

best=""; bestsz=0
for p in $(lsblk -l -n -o NAME,FSTYPE 2>/dev/null | awk 'tolower($2)=="exfat"{print $1}'); do
    sz=$(cat "/sys/class/block/$p/size" 2>/dev/null || echo 0)
    if [ "$sz" -gt "$bestsz" ]; then bestsz=$sz; best="/dev/$p"; fi
done
[ -n "$best" ] && { echo "$best"; exit 0; }

echo "ERROR: 找不到 exFAT 车机盘 (uuid/容量扫描都失败)" >&2
exit 1
