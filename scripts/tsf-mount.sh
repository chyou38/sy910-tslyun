#!/bin/sh
# tsf-mount.sh - 只读挂载车机盘到 /mnt/tesla, 并维护稳定软链
#
# 车机盘 = 物理分区 (不是镜像文件)。盒子只读并发读, 车机独占写。
# 由 mnt-tesla.service 在开机/gadget 之前执行; 车机格式化换了 UUID 也能自动找回。

TSF_DIR=/opt/tesla-sentry
MP=/mnt/tesla

# 开机竞态: USB 盘枚举 + udev 建 by-label 软链可能晚于本服务启动,
# 原厂大容量盘尤其慢。等最多 90 秒再判定"没有盘"。
DEV=""
i=0
while [ $i -lt 90 ]; do
    DEV=$(sh "$TSF_DIR/tsf-find-disk.sh" 2>/dev/null) && [ -n "$DEV" ] && break
    DEV=""
    i=$((i + 1))
    [ $i -eq 1 ] && echo "等待车机盘枚举 (最多 90s, 大容量盘可能较慢)..." >&2
    sleep 1
done
if [ -z "$DEV" ]; then
    echo "ERROR: 90 秒内没有找到车机盘, 放弃挂载 (热插拔守护会在插盘后自行接管)" >&2
    exit 1
fi
LINK="$TSF_DIR/teslacam.dev"

mkdir -p "$MP"
cur=$(findmnt -n -o SOURCE "$MP" 2>/dev/null)
if [ "$cur" != "$DEV" ]; then
    [ -n "$cur" ] && umount "$MP" 2>/dev/null
    mount -t exfat -o ro,noatime,iocharset=utf8,uid=0,gid=0,fmask=0022,dmask=0022 "$DEV" "$MP" || {
        echo "ERROR: 挂载失败 $DEV -> $MP" >&2; exit 1; }
fi

ln -sfn "$DEV" "$LINK"
echo "TESLA-DISK-MOUNTED dev=$DEV mount=$MP link=$LINK"
