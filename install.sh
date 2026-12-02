#!/bin/sh
# TSL哨兵云 (SY910 / RK3528) - 一键安装脚本
# 用法: sudo ./install.sh [选项]
#   --size GB        可选: 安装时预先创建虚拟U盘镜像; 不填则装完后到网页选择硬盘创建
#   --port PORT      网页端口, 默认 80
#   --archive DIR    归档目录, 默认 <cache>/archive; 单盘建议 /mnt/tsf-storage/tsf-data/cache/archive
#   --cache DIR      缓存目录, 默认 <安装目录>/cache; 单盘建议 /mnt/tsf-storage/tsf-data/cache
#   --dir DIR        安装目录, 默认 /opt/tesla-sentry
#   --mdns NAME      mDNS 主机名 (默认 tsl, 即 http://tsl.local)
#   -h, --help       显示帮助
set -e

SIZE_GB=
PORT=80
ARCHIVE=
TSF_DIR=/opt/tesla-sentry
CACHE_DIR=
MDNS_NAME=tsl

while [ $# -gt 0 ]; do
    case "$1" in
        --size)    SIZE_GB="$2"; shift 2 ;;
        --port)    PORT="$2"; shift 2 ;;
        --archive) ARCHIVE="$2"; shift 2 ;;
        --cache)   CACHE_DIR="$2"; shift 2 ;;
        --dir)     TSF_DIR="$2"; shift 2 ;;
        --mdns)    MDNS_NAME="$2"; shift 2 ;;
        -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
        *) echo "未知参数: $1 (用 --help 查看)"; exit 1 ;;
    esac
done

[ -n "$CACHE_DIR" ] || CACHE_DIR="$TSF_DIR/cache"
# 两块盘结构: 归档目录默认落在缓存区内 (cache/archive), 与虚拟U盘镜像同盘不同区
[ -n "$ARCHIVE" ] || ARCHIVE="$CACHE_DIR/archive"
# 作品库 (合成/导出成品, 网页「我的作品」): 默认和归档同盘; 归档不在数据盘时放安装目录
case "$ARCHIVE" in
    /mnt/tsf-storage/*) LIB_DIR="$(dirname "$ARCHIVE")/exports" ;;
    *) LIB_DIR="$TSF_DIR/exports" ;;
esac
IMG="$TSF_DIR/teslacam.img"
CONF=/etc/tesla-sentry.conf

say() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

case "$MDNS_NAME" in
    *[!A-Za-z0-9-]*|'') die "mDNS 主机名只能包含字母、数字和短横线: $MDNS_NAME" ;;
    -*|*-) die "mDNS 主机名不能以短横线开头或结尾" ;;
esac
[ "${#MDNS_NAME}" -le 63 ] || die "mDNS 主机名最长 63 个字符"

if [ -n "$SIZE_GB" ]; then
    case "$SIZE_GB" in
        *[!0-9]*|'') die "--size 需要整数 GB" ;;
    esac
    [ "$SIZE_GB" -ge 4 ] || die "--size 至少 4G"
fi

# ---------------- 0. 权限与环境 ----------------
[ "$(id -u)" = "0" ] || die "请用 root 运行 (sudo ./install.sh)"
SRC_DIR=$(cd "$(dirname "$0")" && pwd)
[ -f "$SRC_DIR/sentry-viewer.py" ] || die "找不到 sentry-viewer.py, 请在项目根目录运行"

MODEL=$(tr -d '\000' < /proc/device-tree/model 2>/dev/null || true)
case "$MODEL" in
    *RK3528*|*SY910*) ;;
    *) die "本脚本仅适配 SY910 (RK3528), 当前主板: ${MODEL:-未知}" ;;
esac
say "机型: ${MODEL:-未知} (SY910 / RK3528)"

PYTHON=$(command -v python3 || true)
[ -n "$PYTHON" ] || die "需要 python3 (apt install python3)"

say "检查 USB Gadget 支持..."
GADGET=""
for d in /sys/kernel/config/usb_gadget/*/; do
    [ -d "$d/configs" ] && { GADGET="${d%/}"; break; }
done
[ -n "$GADGET" ] || die "未发现 USB gadget (configfs 未挂载或设备不支持 Device 模式)"
[ -n "$(ls /sys/class/udc/ 2>/dev/null | head -1)" ] || die "未发现 UDC 控制器"

if ! grep -qw exfat /proc/filesystems 2>/dev/null; then
    modprobe exfat 2>/dev/null || true
    grep -qw exfat /proc/filesystems 2>/dev/null || die "内核不支持 exFAT (需要 CONFIG_EXFAT_FS)"
fi
if ! command -v mkfs.exfat >/dev/null 2>&1; then
    echo "  [提示] 虚拟盘超过 128G 时需要 exfatprogs (apt install exfatprogs); 小容量无需"
fi

if [ -r /proc/config.gz ]; then
    zcat /proc/config.gz 2>/dev/null | grep -q "CONFIG_USB_F_MASS_STORAGE=y" \
        || echo "  [警告] 内核配置未见 CONFIG_USB_F_MASS_STORAGE, 仍会尝试 (见 README 硬件要求)"
fi

FREE_MB=$(df -Pm "$(dirname "$TSF_DIR")" 2>/dev/null | awk 'NR==2{print $4}')
if [ -z "$FREE_MB" ]; then
    FREE_MB="?"
fi
if [ -n "$SIZE_GB" ]; then
    say "存储空闲: ${FREE_MB}MB, 计划镜像 ${SIZE_GB}G (稀疏文件, 按实际写入占用)"
else
    say "存储空闲: ${FREE_MB}MB, 安装时不预建镜像, 由网页选择 USB 硬盘后创建"
fi

# 容量余量: 镜像是稀疏文件, 预置文件系统后初始只占几十 KB; 但车机持续录像会
# 逐步把它写满, 镜像 + 归档 + 系统必须留出余量, 否则磁盘写满后块设备返回
# I/O 错误, 车机会把 U 盘判为「读不出/需要格式化」。
if [ -n "$SIZE_GB" ] && [ "$FREE_MB" != "?" ]; then
    NEED_MB=$((SIZE_GB * 1024 + 20480))    # 镜像满容量 + 至少 20G 归档/系统余量
    if [ "$FREE_MB" -lt "$NEED_MB" ]; then
        echo "  [警告] 空闲 ${FREE_MB}MB 可能放不下 ${SIZE_GB}G 镜像+归档余量(约 ${NEED_MB}MB)"
        echo "         车机录像会逐步写满镜像; 空间紧张请降低容量, 例如:"
        echo "           sudo ./install.sh --size 32"
    fi
fi

# 缓存目录 (缩略图/遥测/合成临时文件/预缓冲): 默认安装目录, 建议放数据盘
mkdir -p "$CACHE_DIR/thumbs" "$CACHE_DIR/tel-cache" 2>/dev/null || true

# ---------------- 0.5 ffmpeg-rockchip (硬解 / 硬编 / RGA 缩放) ----------------
# 设备自带的 /opt/ffmpeg-rockchip 提供 h264_rkmpp/hevc_rkmpp 硬解、h264_rkmpp 硬编
# 与 scale_rkrga 零拷贝缩放; 缺失时退回系统 ffmpeg, 功能都在但没有硬解硬编。
for d in /opt/ffmpeg-rkmpp/bin /opt/ffmpeg-rockchip/bin /opt/rkmpp/bin; do
    if [ -x "$d/ffmpeg" ]; then
        FFMPEG="$d/ffmpeg"; FFPROBE="$d/ffprobe"; break
    fi
done
[ -n "$FFMPEG" ] || { FFMPEG="$(command -v ffmpeg 2>/dev/null || true)"; FFPROBE="$(command -v ffprobe 2>/dev/null || true)"; }
if [ -n "$FFMPEG" ]; then
    say "ffmpeg: $FFMPEG"
    case "$("$FFMPEG" -hide_banner -encoders 2>/dev/null || true)" in
        *h264_rkmpp*) say "硬件编码可用 (h264_rkmpp)" ;;
        *) echo "  [提示] 当前 ffmpeg 不带 rkmpp, 缩略图/合成走软件, 速度慢一些" ;;
    esac
else
    echo "  [提示] 没有可用 ffmpeg, 缩略图/水印/合成不可用 (apt install ffmpeg)"
fi

# ---------------- 1. 目录与文件 ----------------
say "安装到 $TSF_DIR ..."
mkdir -p "$TSF_DIR"
cp "$SRC_DIR/sentry-viewer.py"      "$TSF_DIR/sentry-viewer.py"
cp "$SRC_DIR/tesla-live-sync.py"    "$TSF_DIR/tesla-live-sync.py"
cp "$SRC_DIR/imgsrc.py"             "$TSF_DIR/imgsrc.py"
cp "$SRC_DIR/tsf-vpu-transcode.sh"  "$TSF_DIR/tsf-vpu-transcode.sh"
for f in storage-use.sh storage-init.sh prepare-teslacam.sh mkexfat.py \
         ap-portal.py powerkey.py tsf-config.py \
         tsf-find-disk.sh tsf-hotplug.sh tsf-hotspot.sh tsf-mount.sh tsf-refresh.sh \
         tsf-aic-init.sh tsf-ts-watchdog.sh tesla-gadget-watch.sh tesla-live-launch.sh \
         tsf-irq-affinity.sh \
         tesla-gadget.sh tesla-gadget-watch.sh usbgadget.sh tesla-img.sh tsf-check.sh tsf-ap.sh; do
    cp "$SRC_DIR/scripts/$f" "$TSF_DIR/$f"
done
mkdir -p "$TSF_DIR/bin"
for b in tsf-doctor tsf-settings tsf-sysd; do
    install -Dm755 "$SRC_DIR/dist/sy910-bin/$b" "$TSF_DIR/bin/$b"
done
install -Dm755 "$SRC_DIR/scripts/tsf-wifi-reginit.sh" /usr/local/sbin/tsf-wifi-reginit.sh
chmod +x "$TSF_DIR"/*.sh "$TSF_DIR"/*.py 2>/dev/null || true

mkdir -p "$ARCHIVE"/SentryClips "$ARCHIVE"/SavedClips "$ARCHIVE"/RecentClips \
         "$ARCHIVE"/.skins "$ARCHIVE"/boombox-queue "$ARCHIVE"/boombox-done "$ARCHIVE"/files
mkdir -p "$LIB_DIR"

# ---------------- 2. 镜像 ----------------
# 已经在跑的设备: 复用当前正在导出的镜像, 避免重装后车机看到一块空盘
CUR_EXPORT=""
for f in "$GADGET"/functions/mass_storage*/lun.0/file; do
    [ -f "$f" ] || continue
    CUR_EXPORT=$(cat "$f" 2>/dev/null)
    [ -n "$CUR_EXPORT" ] && break
done
if [ -n "$CUR_EXPORT" ] && [ -f "$CUR_EXPORT" ]; then
    IMG="$CUR_EXPORT"
    say "检测到已在导出的镜像, 沿用它: $IMG"
fi

# 默认不创建镜像: 装完服务后由用户在网页主页面选择 USB 硬盘、拖动容量占比,
# 再输入序列号格式化创建。只有显式 --size 才在安装阶段预建。
if [ -f "$IMG" ]; then
    MAGIC=$(dd if="$IMG" bs=1 skip=3 count=5 2>/dev/null)
    if [ "$MAGIC" = "EXFAT" ]; then
        say "镜像已存在且有 exFAT, 跳过: $IMG"
    else
        IMG_GB=$(($(stat -c %s "$IMG" 2>/dev/null || echo 0) / 1073741824))
        if [ "$IMG_GB" -ge 1 ]; then
            say "镜像没有文件系统 (旧版空盘), 补写 exFAT + TeslaCam: $IMG"
            sh "$SRC_DIR/scripts/prepare-teslacam.sh" "$IMG" "$IMG_GB" "$SRC_DIR/scripts/mkexfat.py"
            sync
        else
            say "旧镜像为空且无法判断容量, 跳过补写; 请在网页「个性化 → 车机U盘」重新选择 USB 硬盘创建"
        fi
    fi
elif [ -n "$SIZE_GB" ]; then
    say "按 --size ${SIZE_GB}G 创建稀疏镜像并预置 exFAT + TeslaCam 目录 ..."
    sh "$SRC_DIR/scripts/prepare-teslacam.sh" "$IMG" "$SIZE_GB" "$SRC_DIR/scripts/mkexfat.py"
    sync
else
    say "跳过虚拟U盘创建 (未指定 --size)"
    echo "         装完打开网页 → 「个性化 → 车机U盘」→ 插入任意容量 USB 硬盘 → 选择并格式化创建"
fi
if [ -f "$IMG" ]; then
    ls -lh "$IMG"
fi

# ---------------- 3. 配置 ----------------
say "写入配置 $CONF ..."
cat > "$CONF" <<EOF
# TSL哨兵云 (SY910 / RK3528) 配置 (由 install.sh 生成)
TSF_DIR=$TSF_DIR
TSF_SETTINGS=$TSF_DIR/settings.json
TSF_AUTH_FILE=$TSF_DIR/auth.conf
TSF_IMG=$IMG
TSF_ARCHIVE=$ARCHIVE
TSF_MNT=/tmp/teslamnt
TSF_LOOP=/dev/loop3
TSF_PORT=$PORT
TSF_IDLE=600
TSF_USB_TIMEOUT=300
TSF_LOSETUP=
TSF_GADGET=$GADGET
TSF_CACHE=$CACHE_DIR
TSF_PREVIEW_CACHE=$CACHE_DIR/preview-cache
TSF_FFMPEG=$FFMPEG
TSF_FFPROBE=$FFPROBE
TSF_MDNS_NAME=$MDNS_NAME
TSF_USB_LOCK=/tmp/tsf-usb.lock
# USB 自愈狗: 1=启用; 只按 dwc3 reset/disconnect、LUN 丢失、UDC 断开来动作
# 注意: 不再按「连上后多少秒没读写」拔插；停车不录时车机不写盘是正常状态
TSF_USB_GUARD=1
TSF_USB_SILENT_GUARD=0

# ---- 转码 / 作品库 ----
# 单路硬转 / 多路合成导出都走 ffmpeg-rockchip; 性能模式全开 4 并发
TSF_VPU_TRANSCODE_ON=1
TSF_TR_CODES=4
# 作品库(网页「我的作品」): 合成/导出成品落这里; 保留天数在网页里改(1~180 天, 默认 7)
TSF_LIB=$LIB_DIR
LIB_TTL_DAYS_DEFAULT=7

# ---- 归档清理 / 在线同步参数 (改完重启服务生效; 0 = 关闭对应策略) ----
TSF_RECENT_ROLL_MIN=60
TSF_RECENT_KEEP_MIN=60
TSF_BOX_KEEP_DAYS=0
TSF_BOX_MAX_GB=0
TSF_FREE_MIN_MB=4096
TSF_FREE_TARGET_MB=10240
TSF_LIVE_INTERVAL=15
EOF

# ---------------- 3.4 热点默认配置 ----------------
# 热点三态: auto = 既没连上 WiFi 也没有有线 IP 时自动开; 1 = 常开; 0 = 关闭
if [ ! -f /etc/tsf-ap.conf ]; then
    cat > /etc/tsf-ap.conf <<EOF
AP_ENABLE=auto
AP_SSID=TeslaSentry
AP_PSK=12345678
AP_HW_MODE=g
AP_CHANNEL=6
AP_BAND=auto
AP_CH_MODE=auto
AP_CH_MANUAL=6
EOF
    chmod 600 /etc/tsf-ap.conf
    say "已生成热点配置 /etc/tsf-ap.conf (默认 auto, SSID TeslaSentry, 密码 12345678)"
fi

# ---------------- 3.5 访问认证 ----------------
AUTH_CONF="$TSF_DIR/auth.conf"
if [ -f "$AUTH_CONF" ]; then
    say "认证配置已存在, 保持不动: $AUTH_CONF"
else
    AUTH_PASS=$(head -c 96 /dev/urandom | tr -dc 'a-z2-9' | head -c 10)
    cat > "$AUTH_CONF" <<EOF
# 网页登录凭据 (改完执行 systemctl restart sentry-viewer 生效)
# 删掉本文件 = 关闭认证, 只有内网使用时才建议这么干
user=admin
pass=$AUTH_PASS
ttl=2592000
EOF
    chmod 600 "$AUTH_CONF"
    say "已生成网页登录账号 -> admin / $AUTH_PASS   (已写入 $AUTH_CONF, 请记好)"
fi

# ---------------- 3.6 mDNS 内网固定域名 ----------------
MDNS_OK=0
if ! command -v avahi-daemon >/dev/null 2>&1; then
    say "安装 Avahi mDNS ..."
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
            avahi-daemon avahi-utils libnss-mdns >/dev/null 2>&1 || true
    fi
fi
if command -v avahi-daemon >/dev/null 2>&1 && [ -f /etc/avahi/avahi-daemon.conf ]; then
    [ -f /etc/avahi/avahi-daemon.conf.tsf.bak ] || \
        cp -a /etc/avahi/avahi-daemon.conf /etc/avahi/avahi-daemon.conf.tsf.bak 2>/dev/null || true
    if grep -q '^[#[:space:]]*host-name=' /etc/avahi/avahi-daemon.conf; then
        sed -i "s/^[#[:space:]]*host-name=.*/host-name=$MDNS_NAME/" /etc/avahi/avahi-daemon.conf
    elif grep -q '^\[server\]' /etc/avahi/avahi-daemon.conf; then
        sed -i "/^\[server\]/a host-name=$MDNS_NAME" /etc/avahi/avahi-daemon.conf
    else
        printf '\n[server]\nhost-name=%s\n' "$MDNS_NAME" >> /etc/avahi/avahi-daemon.conf
    fi
    if [ -f /etc/nsswitch.conf ] && ! grep -q '^hosts:.*mdns4_minimal' /etc/nsswitch.conf; then
        [ -f /etc/nsswitch.conf.tsf.bak ] || \
            cp -a /etc/nsswitch.conf /etc/nsswitch.conf.tsf.bak 2>/dev/null || true
        if grep -q '^hosts:.*files' /etc/nsswitch.conf; then
            sed -i '/^hosts:/ s/files/files mdns4_minimal [NOTFOUND=return]/' /etc/nsswitch.conf
        else
            sed -i '/^hosts:/ s/^hosts:/hosts: mdns4_minimal [NOTFOUND=return]/' /etc/nsswitch.conf
        fi
    fi
    systemctl enable avahi-daemon >/dev/null 2>&1 || true
    systemctl restart avahi-daemon >/dev/null 2>&1 || true
    if systemctl is-active --quiet avahi-daemon; then
        MDNS_OK=1
        say "mDNS 已启用: http://${MDNS_NAME}.local (仅同一局域网)"
    else
        echo "  [提示] Avahi 未能启动, mDNS 暂不可用; 不影响其它功能"
    fi
else
    echo "  [提示] Avahi 未安装或配置缺失, 跳过 mDNS; 不影响其它功能"
fi

# ---------------- 4. 服务 ----------------
[ -d /etc/systemd/system ] || die "本脚本仅支持 systemd"
say "安装 systemd 服务 ..."
# USB 复合设备 (acm+usbnet) 由本仓库脚本建立；提前到 local-fs 之前，
# 让 OTG/网卡先就绪，虚拟盘等数据盘挂载后再由 attach 服务追加。
cat > /etc/systemd/system/usbgadget.service <<EOF
[Unit]
Description=SY910 USB gadget acm+usbnet
DefaultDependencies=no
After=systemd-modules-load.service
Before=local-fs.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$TSF_DIR/usbgadget.sh
TimeoutStartSec=30
[Install]
WantedBy=local-fs.target
EOF
cat > /etc/systemd/system/usb0-dhcpd.service <<EOF
[Unit]
Description=DHCP server for SY910 gadget NIC
After=usbgadget.service
ConditionPathExists=/sys/class/net/usb0
[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/sbin/usb0-dhcpd.py
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
# 虚拟盘必须排在复合设备之后；数据盘未挂载时先退出，由 image.path 触发 attach。
cat > /etc/systemd/system/tesla-gadget.service <<EOF
[Unit]
Description=TSL Sentry virtual USB drive
DefaultDependencies=no
After=usbgadget.service
Wants=usbgadget.service
Before=local-fs.target
[Service]
Type=oneshot
RemainAfterExit=yes
EnvironmentFile=-$CONF
ExecStart=/bin/sh $TSF_DIR/tesla-gadget.sh on
ExecStop=/bin/sh $TSF_DIR/tesla-gadget.sh off
[Install]
WantedBy=local-fs.target
EOF
# 数据盘挂载后，再把镜像追加到已经就绪的 USB 复合设备。
cat > /etc/systemd/system/tesla-gadget-attach.service <<EOF
[Unit]
Description=TSL Sentry attach virtual USB drive when image appears
After=local-fs.target tesla-gadget.service
Wants=tesla-gadget.service
[Service]
Type=oneshot
EnvironmentFile=-$CONF
ExecStart=/bin/sh $TSF_DIR/tesla-gadget.sh on
EOF
cat > /etc/systemd/system/sentry-viewer.service <<EOF
[Unit]
Description=TSL Sentry web viewer
After=network.target tesla-gadget.service tesla-gadget-attach.service local-fs.target
[Service]
Type=simple
EnvironmentFile=-$CONF
ExecStart=$PYTHON $TSF_DIR/sentry-viewer.py
Restart=always
RestartSec=5
# 用户要求性能优先: 网页/转码可用 0-3 全部四核; 车机写入仍由运行期闸门降级
CPUAffinity=0-3
Nice=5
IOSchedulingClass=best-effort
IOSchedulingPriority=6
[Install]
WantedBy=multi-user.target
EOF
# 在线同步: 等虚拟盘就绪后再拉起, 最低优先级, 车机写入期间整轮让路
cat > /etc/systemd/system/tesla-live.service <<EOF
[Unit]
Description=TSL Sentry live sync (waits for virtual disk)
After=tesla-gadget-attach.service local-fs.target
Wants=tesla-gadget-attach.service
[Service]
Type=simple
ExecStart=/bin/sh $TSF_DIR/tesla-live-launch.sh
Restart=always
RestartSec=8
Nice=19
IOSchedulingClass=idle
[Install]
WantedBy=multi-user.target
EOF
# 个人热点 (oneshot + 外置网卡条件)
sed "s|/opt/tesla-sentry|$TSF_DIR|g" "$SRC_DIR/systemd/tsf-hotspot.service" > /etc/systemd/system/tsf-hotspot.service
# 盘挂载/热插拔/缓存刷新/AIC 网卡/电源键/设置网关/系统状态/gadget 守护/网络引导/法规初始化
for u in mnt-tesla.service tsf-hotplug.service tsf-refresh.service tsf-aic-init.service \
         tsf-powerkey.service tsf-settings.service tsf-sysd.service \
         tesla-gadget-watch.service tsf-net-fallback.service tsf-wifi-reginit.service \
         tsf-irq-affinity.service; do
    sed "s|/opt/tesla-sentry|$TSF_DIR|g" "$SRC_DIR/systemd/$u" > "/etc/systemd/system/$u"
done
# 镜像出现在数据盘时自动启动导出 (出厂部署即如此), 路径跟随本次安装的 TSF_IMG
cat > /etc/systemd/system/tesla-gadget-image.path <<PATHEOF
[Unit]
Description=Export virtual USB drive when the car image appears
After=local-fs.target
[Path]
PathExists=$IMG
Unit=tesla-gadget-attach.service
[Install]
WantedBy=multi-user.target
PATHEOF

# hostapd 只在热点需要时由 tsf-ap.sh 拉起, 禁止开机抢跑
systemctl disable --now hostapd.service >/dev/null 2>&1 || true
command -v hostapd >/dev/null 2>&1 || echo "  [提示] 未安装 hostapd, 个人热点不可用 (apt install hostapd dnsmasq)"

systemctl daemon-reload
systemctl disable tesla-gadget.service usbgadget.service >/dev/null 2>&1 || true
systemctl enable usbgadget.service usb0-dhcpd.service sentry-viewer.service tesla-gadget.service tesla-gadget-image.path \
    tesla-gadget-watch.service \
    tesla-live.service tsf-aic-init.service tsf-hotspot.service tsf-net-fallback.service \
    tsf-powerkey.service tsf-settings.service tsf-sysd.service tsf-irq-affinity.service >/dev/null 2>&1
# 出厂部署里这几项是不自启的, 保持一致 (盘挂载/热插拔由 gadget-watch 与按需触发)
systemctl disable mnt-tesla.service tsf-hotplug.service tsf-refresh.service \
    tsf-wifi-reginit.service >/dev/null 2>&1 || true

# ---------------- 5. 启动 ----------------
if [ -f "$IMG" ]; then
    say "启动虚拟U盘 ..."
    sh "$TSF_DIR/tesla-gadget.sh" on || echo "  [警告] 虚拟U盘启动失败, 见 $TSF_DIR/tesla-gadget.log"
else
    say "虚拟U盘尚未创建, 先启动网页服务"
fi

# 中文字体: 设备端烧录行车信息水印时由 libass 使用。
if ! ls "$TSF_DIR"/fonts/*.ttf "$TSF_DIR"/fonts/*.otf >/dev/null 2>&1; then
    say "下载中文字体 (水印用, 约 17MB) ..."
    mkdir -p "$TSF_DIR/fonts"
    FT="$TSF_DIR/fonts/NotoSansSC.ttf"
    for U in \
        "https://cdn.jsdelivr.net/gh/google/fonts@main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf" \
        "https://gcore.jsdelivr.net/gh/google/fonts@main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf" \
        "https://ghfast.top/https://raw.githubusercontent.com/google/fonts/main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf" \
        "https://raw.githubusercontent.com/google/fonts/main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf"
    do
        curl -sL --max-time 600 -o "$FT.part" "$U" 2>/dev/null || continue
        SZ=$(wc -c < "$FT.part" 2>/dev/null || echo 0)
        if [ "$SZ" -gt 2000000 ]; then
            mv -f "$FT.part" "$FT"
            echo "  [OK] 字体已安装 ($((SZ/1048576))MB)"
            break
        fi
        rm -f "$FT.part"
    done
    [ -f "$FT" ] || echo "  [提示] 字体下载失败, 不影响其它功能; 进网页 → 导出面板 → 点「安装字体」即可补上"
fi

say "启动查看器 ..."
systemctl restart sentry-viewer.service || true

say "启动实时同步 (车机无感读取) ..."
systemctl restart tesla-live.service || true
sleep 2

IP=$(ip route 2>/dev/null | awk '/default/{print $3; exit}')
DEV_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
if [ "$PORT" = "80" ]; then
    URL="http://${DEV_IP:-<设备IP>}"
else
    URL="http://${DEV_IP:-<设备IP>}:$PORT"
fi
say "完成!"
echo
if [ -f "$IMG" ]; then
    echo "  虚拟U盘镜像 : $IMG ($(du -sh "$IMG" 2>/dev/null | cut -f1) 实际占用)"
    NEXT_TEXT="把设备插到车上 -> 车机识别已预置的 TeslaCam 盘并开始录制"
else
    echo "  虚拟U盘    : 未创建（装完后在网页里选择 USB 硬盘创建）"
    NEXT_TEXT="打开 $URL 并登录 -> 「个性化 → 车机U盘」-> 插入任意容量 USB 硬盘 -> 选择整块盘、拖动占比、输入序列号格式化创建"
fi
echo "  归档区      : $ARCHIVE"
echo "  查看器      : $URL"
if [ "$MDNS_OK" = "1" ]; then
    echo "  内网域名    : http://${MDNS_NAME}.local (同一局域网)"
fi
if [ -n "$IP" ]; then
    echo "  当前网关    : $IP"
fi
echo
echo "  下一步: $NEXT_TEXT"
echo "  状态检查: sh $TSF_DIR/tesla-gadget.sh status"
echo "  归档日志: $TSF_DIR/tesla-live.log"
