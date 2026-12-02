#!/bin/bash
# SY910 USB 复合设备初始化: acm + 可切换网卡(ecm/rndis) + 后续由 tesla-gadget.sh 追加 mass_storage
# 模式由 /etc/usb-gadget-mode.conf 的 USB_NET_MODE 决定; 缺省 rndis (Windows 免驱)
# USB_NET_ENABLE=0 时只建 acm，后续 tesla-gadget 只追加车机U盘，不建 usb0；重启生效。
set -u

MODE_FILE=/etc/usb-gadget-mode.conf
MODE="$(sed -n 's/^USB_NET_MODE=//p' "$MODE_FILE" 2>/dev/null | head -1)"
[ -z "$MODE" ] && MODE=rndis
case "$MODE" in
  ecm|rndis) ;;
  *) MODE=rndis ;;
esac
NET_ENABLE="$(sed -n 's/^USB_NET_ENABLE=//p' "$MODE_FILE" 2>/dev/null | head -1)"
case "$NET_ENABLE" in
  0|off|false|no) NET_ENABLE=0 ;;
  *) NET_ENABLE=1 ;;
esac

mkdir -p /sys/kernel/config
mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config
G=/sys/kernel/config/usb_gadget/sy910
mkdir -p "$G" || exit 1
cd "$G" || exit 1

# 已绑定就先解绑, 否则不能改功能/ID
if [ -s UDC ]; then
  echo "" > UDC 2>/dev/null || true
  sleep 1
fi

# 清掉旧的网络功能(不动 acm 和 mass_storage)
ip link set usb0 down 2>/dev/null || true
ip addr flush dev usb0 2>/dev/null || true
# Windows 的 RNDIS 驱动要求它必须是复合设备的第一个功能(IAD/接口必须排在 ACM 前面),
# 所以这里把所有功能链接拆掉, 稍后按“网卡 -> ACM -> U盘”的顺序重建。
for link in acm.usb0 massstorage ecm.usb0 rndis.usb0; do
  rm -f "configs/c.1/$link"
done
for fn in ecm.usb0 rndis.usb0; do
  if [ -d "functions/$fn" ]; then
    find "functions/$fn" -depth -type d -exec rmdir {} \; 2>/dev/null || true
  fi
done
rm -f os_desc/c.1 2>/dev/null || true
if [ -e os_desc/use ]; then echo 0 > os_desc/use 2>/dev/null || true; fi

echo 0x1d6b > idVendor
echo 0x0100 > bcdDevice
echo 0x0200 > bcdUSB
mkdir -p strings/0x409
echo 202611180001 > strings/0x409/serialnumber
echo Doubao > strings/0x409/manufacturer
mkdir -p configs/c.1/strings/0x409
echo 500 > configs/c.1/MaxPower

NETFN=
if [ "$NET_ENABLE" = "0" ]; then
  echo 0x0102 > idProduct
  echo "SY910 ACM" > strings/0x409/product
  echo "acm" > configs/c.1/strings/0x409/configuration
elif [ "$MODE" = "rndis" ]; then
  echo 0x0106 > idProduct
  echo "SY910 RNDIS" > strings/0x409/product
  echo "acm+rndis" > configs/c.1/strings/0x409/configuration
  NETFN=rndis.usb0
else
  echo 0x0104 > idProduct
  echo "SY910 ECM" > strings/0x409/product
  echo "acm+ecm" > configs/c.1/strings/0x409/configuration
  NETFN=ecm.usb0
fi

# 顺序关键: Windows RNDIS 必须是第一个功能, 否则驱动 Code 10; U盘保持最后。
mkdir -p functions/acm.usb0
if [ -n "$NETFN" ]; then
  mkdir -p "functions/$NETFN"
  [ -e "configs/c.1/$NETFN" ] || ln -s "functions/$NETFN" configs/c.1/
fi
[ -e configs/c.1/acm.usb0 ] || ln -s functions/acm.usb0 configs/c.1/
[ -d functions/mass_storage.0 ] && { [ -e configs/c.1/massstorage ] || ln -s functions/mass_storage.0 configs/c.1/massstorage; }

if [ "$NET_ENABLE" = "1" ] && [ "$MODE" = "rndis" ]; then
  # Windows 用 OS descriptor 把接口绑定到 RNDIS 驱动
  mkdir -p functions/rndis.usb0/os_desc/interface.rndis
  echo RNDIS > functions/rndis.usb0/os_desc/interface.rndis/compatible_id
  echo RNDIS > functions/rndis.usb0/os_desc/interface.rndis/sub_compatible_id
  mkdir -p os_desc
  echo 1 > os_desc/use
  echo 0xcd > os_desc/b_vendor_code
  echo MSFT100 > os_desc/qw_sign
  [ -e os_desc/c.1 ] || ln -s configs/c.1 os_desc/c.1
fi

UDCNAME=$(ls /sys/class/udc 2>/dev/null | head -1)
[ -n "$UDCNAME" ] && echo "$UDCNAME" > UDC

if [ "$NET_ENABLE" = "0" ]; then
  systemctl stop usb0-dhcpd >/dev/null 2>&1 || true
  exit 0
fi

# 网卡创建后等它出现；最多 10 秒，避免开机被一个没插电脑的 usb0 拖 60 秒。
for i in $(seq 1 10); do
  ip link show usb0 >/dev/null 2>&1 && break
  sleep 1
done
ip link set usb0 address 02:00:00:00:00:02 2>/dev/null || true
ip link set usb0 up 2>/dev/null || true
ip addr replace 10.10.10.2/24 dev usb0 2>/dev/null || true
sysctl -w net.ipv6.conf.usb0.disable_ipv6=0 >/dev/null 2>&1 || true
if systemctl is-active --quiet usb0-dhcpd 2>/dev/null; then systemctl restart usb0-dhcpd >/dev/null 2>&1 || true; fi
exit 0
