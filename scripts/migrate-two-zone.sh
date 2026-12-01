#!/bin/sh
# migrate-two-zone.sh - 把旧"归档区"并入"缓存区"两块盘结构 (幂等, 可重复执行)
# 结果: /mnt/tsf-storage/tsf-data/ 下只剩 teslacam.img(虚拟U盘) + cache/(缓存区)
set -e
DATA=/mnt/tsf-storage/tsf-data
CONF=/etc/tesla-sentry.conf
CACHE=$DATA/cache
OLD_ARC=$DATA/archive
NEW_ARC=$CACHE/archive

[ -d "$DATA" ] || { echo "存储盘未挂载: $DATA" >&2; exit 1; }

# 1) 缓存区骨架
mkdir -p "$CACHE/clips" "$CACHE/index" "$CACHE/thumbs" "$CACHE/tel-cache" \
         "$CACHE/preview-cache" "$CACHE/res-cache"

# 2) 旧归档搬进缓存区 (目标已存在则不覆盖)
if [ -d "$OLD_ARC" ] && [ ! -e "$NEW_ARC" ]; then
    systemctl stop sentry-viewer.service 2>/dev/null || true
    systemctl stop tesla-live.service 2>/dev/null || true
    mv "$OLD_ARC" "$NEW_ARC"
    echo "moved: $OLD_ARC -> $NEW_ARC"
elif [ -d "$OLD_ARC" ] && [ -e "$NEW_ARC" ]; then
    echo "skip: 两边都存在, 保留 $NEW_ARC, 旧目录未动 ($OLD_ARC)"
fi
mkdir -p "$NEW_ARC/SentryClips" "$NEW_ARC/SavedClips" "$NEW_ARC/RecentClips" \
         "$NEW_ARC/.skins" "$NEW_ARC/boombox-queue" "$NEW_ARC/boombox-done" "$NEW_ARC/files"

# 3) 配置指向新结构
sed -i "s|^TSF_ARCHIVE=.*|TSF_ARCHIVE=$NEW_ARC|; s|^TSF_CACHE=.*|TSF_CACHE=$CACHE|; s|^TSF_PREVIEW_CACHE=.*|TSF_PREVIEW_CACHE=$CACHE/preview-cache|" "$CONF"
grep -q '^TSF_CACHE=' "$CONF" || echo "TSF_CACHE=$CACHE" >> "$CONF"
grep -q '^TSF_PREVIEW_CACHE=' "$CONF" || echo "TSF_PREVIEW_CACHE=$CACHE/preview-cache" >> "$CONF"

# 4) 重启网页与同步服务让新路径生效
systemctl restart tesla-live.service 2>/dev/null || true
systemctl restart sentry-viewer.service 2>/dev/null || true
echo "migrated"
