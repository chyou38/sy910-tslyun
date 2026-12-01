#!/bin/sh
# tsf-refresh.sh - 15 秒一次刷新块设备缓存
#
# 为什么需要: USB MSC 假设 backing 由 host 独占, 车机写完后盒子这边要等
# 页缓存/目录缓存过期才看得见新事件。定期 sync + drop_caches 把延迟压到
# 15 秒级(实测仍有 1~3 分钟残留, 属协议上限, 不是脚本问题)。
#
# 同时往 tesla-live.log 写心跳, 让网页「实时同步」指示灯保持绿色。

LOG=/root/tesla-live.log
PW=""; PM=""; STALE=0; LAST_REMOUNT=0
while :; do
    # 车机盘设备 (用于观察车机是否真的在写; 光看目录 mtime 会被陈旧缓存骗过去)
    DEV=$(findmnt -n -o SOURCE /mnt/tesla 2>/dev/null)
    BASE=$(basename "$DEV" 2>/dev/null | sed -E 's/(p)?[0-9]+$//')
    STAT=/sys/block/$BASE/stat
    # 先取"刷新前"的目录时间和块设备写扇区, 再 sync/drop_caches:
    # 如果 drop_caches 真能让新片段可见, 下一轮目录时间就会变化, STALE 自动归零。
    W=$(awk '{print $7}' "$STAT" 2>/dev/null)
    M=$(stat -c %Y /mnt/tesla/TeslaCam/RecentClips 2>/dev/null)
    case "$W" in ''|*[!0-9]*) W="" ;; esac
    if [ -n "$W" ] && [ -n "$PW" ] && [ "$W" -gt "$PW" ] && [ "$M" = "$PM" ]; then
        STALE=$((STALE + 1))
    else
        STALE=0
    fi
    # 车机连续 90 秒在写, 目录时间却一直不动: drop_caches 没刷掉陈旧目录缓存,
    # 只能重挂只读盘 (umount -l 不打断正在播放的旧文件句柄)。曾实测睡醒后
    # 页面一直停在睡眠前那一组, 重启才恢复 —— 就是这种状态。
    if [ "$STALE" -ge 6 ] && [ -n "$DEV" ] && [ $(( $(date +%s) - LAST_REMOUNT )) -ge 300 ]; then
        LAST_REMOUNT=$(date +%s)
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] 车机在写但目录 90 秒未更新, 重挂刷新 $DEV" >> "$LOG"
        umount -l /mnt/tesla 2>>"$LOG"
        if ! mount -t exfat -o ro,noatime,iocharset=utf8,uid=0,gid=0,fmask=0022,dmask=0022,errors=remount-ro "$DEV" /mnt/tesla 2>>"$LOG"; then
            sleep 1
            mount -t exfat -o ro,noatime,iocharset=utf8,uid=0,gid=0,fmask=0022,dmask=0022,errors=remount-ro "$DEV" /mnt/tesla 2>>"$LOG" || true
        fi
        if ! findmnt -q /mnt/tesla 2>/dev/null; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] 重挂失败, 交给 mnt-tesla 服务恢复" >> "$LOG"
            systemctl restart mnt-tesla 2>>"$LOG" || sh /opt/tesla-sentry/tsf-mount.sh >>"$LOG" 2>&1
        fi
        STALE=0
        M=$(stat -c %Y /mnt/tesla/TeslaCam/RecentClips 2>/dev/null)
    fi
    PW=$W; PM=$M
    # 只同步车机盘挂载点; 不能执行全局 sync: 缓存区几十 GB 的转码/缩略图脏页会被一起刷,
    # 大批量缩略图或转码时 sync 会卡在 D 状态几分钟, 播放读取也被拖死。
    sync -f /mnt/tesla 2>/dev/null || true
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] 已同步 车机盘缓存刷新" >> "$LOG"
    # 日志别无限长
    if [ -f "$LOG" ] && [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 262144 ]; then
        tail -n 500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
    fi
    sleep 15
done
