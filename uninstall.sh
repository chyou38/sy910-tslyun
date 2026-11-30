#!/bin/sh
# TSL哨兵云 (SY910 / RK3528) - 卸载脚本
# 用法: sudo ./uninstall.sh [--purge]
#   默认   停服务 / 恢复 USB 导出 / 删除程序与缓存 / 保留镜像和归档录像数据
#   --purge 连稀疏镜像、归档区一起删除 (不可恢复!)
set -e

PURGE=0
[ "$1" = "--purge" ] && PURGE=1

[ "$(id -u)" = "0" ] || { echo "请用 root 运行"; exit 1; }
. /etc/tesla-sentry.conf 2>/dev/null || true
: "${TSF_DIR:=/opt/tesla-sentry}"
: "${TSF_IMG:=$TSF_DIR/teslacam.img}"
: "${TSF_ARCHIVE:=/archive}"
: "${TSF_MNT:=/tmp/teslamnt}"
: "${TSF_CACHE:=$TSF_DIR/cache}"
: "${TSF_PREVIEW_CACHE:=$TSF_DIR/preview-cache}"

echo "==> 停止服务 (systemd)"
if command -v systemctl >/dev/null 2>&1; then
    for svc in sentry-viewer tesla-gadget-image.path tesla-gadget tesla-gadget-watch \
               tesla-live tsf-aic-init tsf-hotspot tsf-net-fallback tsf-powerkey \
               tsf-settings tsf-sysd mnt-tesla tsf-hotplug tsf-refresh tsf-wifi-reginit; do
        systemctl disable --now "$svc" 2>/dev/null || true
    done
    systemctl stop hostapd.service dnsmasq.service 2>/dev/null || true
fi

# 兜底收掉残留进程 (rc.local / 手动启动的实例)
for pat in sentry-viewer.py tesla-live-sync.py tesla-gadget-watch.sh tsf-ts-watchdog.sh; do
    pkill -f "$pat" 2>/dev/null || true
done

echo "==> 恢复 USB 导出 (移除 mass_storage)"
if [ -f "$TSF_DIR/tesla-gadget.sh" ]; then
    sh "$TSF_DIR/tesla-gadget.sh" off 2>/dev/null || true
fi
[ -n "$TSF_MNT" ] && umount "$TSF_MNT" 2>/dev/null || true

echo "==> 清理 systemd 单元"
rm -f /etc/systemd/system/tesla-gadget.service \
      /etc/systemd/system/tesla-gadget-image.path \
      /etc/systemd/system/tesla-gadget-watch.service \
      /etc/systemd/system/sentry-viewer.service \
      /etc/systemd/system/tesla-live.service \
      /etc/systemd/system/mnt-tesla.service \
      /etc/systemd/system/tsf-hotplug.service \
      /etc/systemd/system/tsf-refresh.service \
      /etc/systemd/system/tsf-aic-init.service \
      /etc/systemd/system/tsf-powerkey.service \
      /etc/systemd/system/tsf-settings.service \
      /etc/systemd/system/tsf-sysd.service \
      /etc/systemd/system/tsf-hotspot.service \
      /etc/systemd/system/tsf-net-fallback.service \
      /etc/systemd/system/tsf-wifi-reginit.service
rm -f /usr/local/sbin/tsf-wifi-reginit.sh

# 撤销安装时对系统的改动: Avahi 主机名 / nsswitch 的 mDNS 解析
if [ -f /etc/avahi/avahi-daemon.conf.tsf.bak ]; then
    cp -a /etc/avahi/avahi-daemon.conf.tsf.bak /etc/avahi/avahi-daemon.conf 2>/dev/null || true
    rm -f /etc/avahi/avahi-daemon.conf.tsf.bak
fi
if [ -f /etc/nsswitch.conf.tsf.bak ]; then
    cp -a /etc/nsswitch.conf.tsf.bak /etc/nsswitch.conf 2>/dev/null || true
    rm -f /etc/nsswitch.conf.tsf.bak
fi
if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload 2>/dev/null || true
    if [ -f /etc/avahi/avahi-daemon.conf ]; then
        systemctl restart avahi-daemon >/dev/null 2>&1 || true
    fi
fi

echo "==> 删除程序文件与缓存"
rm -f "$TSF_DIR/sentry-viewer.py" "$TSF_DIR/tesla-live-sync.py" \
      "$TSF_DIR/tsf-vpu-transcode.sh" \
      "$TSF_DIR/tesla-gadget.sh" "$TSF_DIR/tesla-img.sh" \
      "$TSF_DIR/tesla-gadget-watch.sh" "$TSF_DIR/tesla-live-launch.sh" \
      "$TSF_DIR/tsf-find-disk.sh" "$TSF_DIR/tsf-mount.sh" "$TSF_DIR/tsf-hotplug.sh" \
      "$TSF_DIR/tsf-refresh.sh" "$TSF_DIR/tsf-hotspot.sh" "$TSF_DIR/tsf-aic-init.sh" \
      "$TSF_DIR/tsf-ts-watchdog.sh" "$TSF_DIR/tsf-check.sh" "$TSF_DIR/tsf-ap.sh" \
      "$TSF_DIR/tsf-config.py" "$TSF_DIR/ap-portal.py" "$TSF_DIR/powerkey.py" \
      "$TSF_DIR/storage-init.sh" "$TSF_DIR/storage-use.sh" \
      "$TSF_DIR/prepare-teslacam.sh" "$TSF_DIR/mkexfat.py" \
      "$TSF_DIR/uninstall.sh" "$TSF_DIR/auth.conf" "$TSF_DIR/tsf-hotplug.service" \
      "$TSF_DIR"/*.log
rm -rf "$TSF_DIR/bin" "$TSF_DIR/fonts" "$TSF_DIR/brand" "$TSF_DIR/rga_merge" \
       "$TSF_CACHE/thumbs" "$TSF_CACHE/tel-cache" \
       "$TSF_CACHE/res-cache" "$TSF_CACHE/stitch-tmp" \
       "$TSF_PREVIEW_CACHE" /etc/hostapd/tsf-ap.conf /etc/dnsmasq.d/tsf-ap.conf
rm -f /etc/tesla-sentry.conf /etc/tsf-ap.conf

if [ "$PURGE" = "1" ]; then
    echo "==> [--purge] 删除镜像与归档录像 (不可恢复)"
    # 防呆: 配置缺失或被改坏时不要误删根目录
    case "$TSF_IMG" in ""|"/") echo "    镜像路径异常, 跳过";; *) rm -f "$TSF_IMG" || true;; esac
    case "$TSF_ARCHIVE" in ""|"/") echo "    归档路径异常, 跳过";; *) rm -rf "$TSF_ARCHIVE" || true;; esac
    rmdir "$TSF_DIR" 2>/dev/null || true
else
    echo "==> 保留录像数据: $TSF_IMG , $TSF_ARCHIVE"
    echo "    需要彻底清除请加 --purge"
    echo "    注意: 网页登录凭据 auth.conf 已删除, 重装会生成新密码"
fi

echo "==> 卸载完成"
