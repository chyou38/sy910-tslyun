import sys

def edit(path, pairs):
    with open(path, encoding='utf-8') as f:
        s = f.read()
    for old, new in pairs:
        if old not in s:
            sys.exit('MISSING in %s: %s' % (path, old[:70]))
        s = s.replace(old, new, 1)
    with open(path, 'w', encoding='utf-8') as f:
        f.write(s)
    print('edited', path)

zh_old = '''## 适配设备（仅 ROCK 3A）

本仓库只针对 **Radxa ROCK 3A（RK3568）** 维护和验证；其他型号的开发板、路由器或 NAS 未适配，装不上或功能不可用，不在支持范围。

| 项目 | 本机实测 |
|---|---|
| 主板 | Radxa ROCK 3A（RK3568，4× Cortex-A55） |
| 内存 | 2GB（可用 1.9GiB） |
| 系统盘 | eMMC 58.3GB（`mmcblk0`，根分区约 57GB） |
| 数据盘 | USB 470GB（`sda1`，ext4，挂 `/mnt/tsf-storage`，存镜像/归档/缓存） |
| 系统 | Radxa 官方 Debian 12 bookworm BSP |
| 内核 | `6.1.84-15-rk2410-nocsf`（aarch64，BSP） |
| 无线网卡 | Intel Wi-Fi 6 AX200（`8086:2723`，iwlwifi） |
| 蓝牙 | AX200 集成 USB（`8087:0029`，正常枚举时 hci0/hci1） |
| 有线网卡 | `end1` 千兆，NetworkManager DHCP（旧 Armbian 为 `end0`） |
| 风扇 | BSP `pwm-fan` 驱动（hwmon `pwmfan` / `pwm1`，25kHz）；旧 mainline 需 `rock3a-pwm8-fan` overlay |
| USB | USB3 OTG 口做 Gadget，接车机 |

**已使用**：USB3 OTG（车机）、`end1`（有线）、AX200（WiFi STA + 2.4G 热点）、蓝牙、PWM 风扇座、eMMC（系统）、USB 数据盘（镜像/归档/缓存）。
**未使用**：HDMI、USB Host、M.2、音频等接口本方案不依赖，保持空闲。'''

zh_new = '''## 适配设备（仅 SY910）

本仓库只针对 **SY910（RK3528）** 维护和验证；ROCK3A、F50 等其他硬件未适配，请使用各自的仓库。

| 项目 | 本机实测 |
|---|---|
| 主板 | SY910（RK3528） |
| 内存 | 2GB |
| 系统盘 | eMMC |
| 数据盘 | USB 数据盘（ext4，挂 `/mnt/tsf-storage`，存镜像/归档/缓存） |
| 系统 | Armbian trixie / Debian 13.7 |
| 内核 | `6.12.81-rk35xx-ophub` |
| 无线网卡 | 板载 `unisoc_wifi`（不支持 AP+STA 并存） |
| USB | USB OTG 口做 Gadget，接车机 |

**已使用**：USB OTG（车机）、有线网口、板载 WiFi、eMMC（系统）、USB 数据盘（镜像/归档/缓存）。
**未使用**：HDMI、USB Host、音频等接口本方案不依赖，保持空闲。'''

en_old = '''## Supported device (ROCK 3A only)

This repository is maintained and verified for the **Radxa ROCK 3A (RK3568)** only. Other boards, routers or NAS devices are not adapted; they will not install or will lack features, and are out of scope.

| Item | Measured on this unit |
|---|---|
| Board | Radxa ROCK 3A (RK3568, 4× Cortex-A55) |
| RAM | 2GB (1.9GiB usable) |
| System storage | eMMC 58.3GB (`mmcblk0`, rootfs ~57GB) |
| Data drive | USB 470GB (`sda1`, ext4, mounted at `/mnt/tsf-storage`, holds image / archive / cache) |
| OS | Radxa official Debian 12 bookworm BSP |
| Kernel | `6.1.84-15-rk2410-nocsf` (aarch64, BSP) |
| Wi-Fi | Intel Wi-Fi 6 AX200 (`8086:2723`, iwlwifi) |
| Bluetooth | AX200 integrated USB (`8087:0029`, hci0/hci1 when enumerated) |
| Ethernet | `end1` gigabit, NetworkManager DHCP (legacy Armbian: `end0`) |
| Fan | BSP `pwm-fan` driver (hwmon `pwmfan` / `pwm1`, 25 kHz); old mainline needs the `rock3a-pwm8-fan` overlay |
| USB | USB3 OTG port as Gadget, connected to the car |

**Used**: USB3 OTG (car), `end1` (Ethernet), AX200 (Wi-Fi STA + 2.4 GHz hotspot), Bluetooth, PWM fan header, eMMC (system), USB data drive (image / archive / cache).
**Unused**: HDMI, USB Host, M.2, audio and other ports are not required by this design and stay idle.'''

en_new = '''## Supported device (SY910 only)

This repository is maintained and verified for the **SY910 (RK3528)** only. ROCK3A, F50 and other hardware are out of scope here; use their own repositories.

| Item | Measured on this unit |
|---|---|
| Board | SY910 (RK3528) |
| RAM | 2GB |
| System storage | eMMC |
| Data drive | USB drive (ext4, mounted at `/mnt/tsf-storage`, holds image / archive / cache) |
| OS | Armbian trixie / Debian 13.7 |
| Kernel | `6.12.81-rk35xx-ophub` |
| Wi-Fi | Onboard `unisoc_wifi` (AP+STA coexistence not supported) |
| USB | USB OTG port as Gadget, connected to the car |

**Used**: USB OTG (car), Ethernet, onboard Wi-Fi, eMMC (system), USB data drive (image / archive / cache).
**Unused**: HDMI, USB Host, audio and other ports are not required by this design and stay idle.'''

edit('README.md', [
    ('- 网卡 AX200（`iwlwifi`）：WiFi STA + 2.4G 热点共存（NM 只接管 `end1`，`wlp1s0/ap0` unmanaged，`wpa_supplicant@wlp1s0` + `udhcpc`）。',
     '- 板载 WiFi `unisoc_wifi`：可做 STA 或热点，不支持 AP+STA 并存。'),
    (zh_old, zh_new),
])

edit('README.en.md', [
    ('- AX200 (`iwlwifi`): Wi-Fi STA + 2.4 GHz hotspot coexist (NetworkManager only owns `end1`; `wlp1s0/ap0` unmanaged, `wpa_supplicant@wlp1s0` + `udhcpc`).',
     '- Onboard Wi-Fi `unisoc_wifi`: STA or hotspot, AP+STA coexistence not supported.'),
    (en_old, en_new),
])
