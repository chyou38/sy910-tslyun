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

zh_policy = '''## 更新通道（稳定版 / 测试版）

本仓库只服务 **SY910（RK3528）**，与 ROCK3A 的 `rock3a-tslyun` 完全隔离，互不影响。

- **稳定版 `main`**：只放验证通过的正式发布；日常更新不直接推这里。
- **测试版 `beta`**：新功能先在这里发；更新更早、可能有 bug，出问题可一键回滚。
- **SY910 默认通道：`beta`（测试版）**，自动更新默认开启；车机正在写 U 盘、live-sync 正在搬录像、网络回滚未确认或播放 / 合成任务运行时一律推迟。
- **发布流程**：改动先推 `beta` 验证 → 确认稳定后再合入 `main`；两个分支独立，不会互相覆盖。
- **ROCK3A 不受影响**：ROCK3A 继续用自己的仓库与 `beta` 通道，本仓库的任何发布都不会进入它的更新源。

'''

en_policy = '''## Update channels (stable / beta)

This repository serves **SY910 (RK3528) only** and is fully isolated from the ROCK3A repository `rock3a-tslyun`.

- **Stable `main`**: only verified releases; day-to-day updates are not pushed here directly.
- **Beta `beta`**: new features land here first; updates arrive earlier and may contain bugs, with one-click rollback available.
- **SY910 default channel: `beta` (test)**, auto-update on by default; deferred while the car is writing the USB drive, live-sync is moving recordings, a network rollback is unconfirmed, or playback / composition is running.
- **Release flow**: push to `beta` first for validation, then merge into `main` once confirmed; the two branches are independent and never overwrite each other.
- **ROCK3A is unaffected**: it keeps its own repository and `beta` channel; nothing published here enters its update source.

'''

edit('README.md', [
    ('**V3.2.65** · 虚拟哨兵 U 盘 · 6 路同步回放 · SEI 行车遥测 · 硬解硬编 · 远程单流合成 · 作品库 · 水印导出 —— 仅适配 Radxa ROCK 3A（RK3568）。',
     '**V3.2.75** · 虚拟哨兵 U 盘 · 6 路同步回放 · SEI 行车遥测 · 硬解硬编 · 远程单流合成 · 作品库 · 水印导出 —— SY910（RK3528）专用版。'),
    ('把 Radxa ROCK 3A（RK3568，2GB）顶替原车 U 盘插进手套箱：车机照常录制，手机连盒子 WiFi 或远程接入后打开网页，就能回看 4 / 6 路同步画面、逐帧读视频码流里的 SEI 遥测（挡位 / 车速 / 油门 / 刹车 / 方向盘 / 转向灯 / AP / 坐标），并导出带行车信息水印的视频。',
     '把 SY910（RK3528，2GB）接进车载 USB 链路替代原车 U 盘：车机照常录制，手机连盒子 WiFi 或远程接入后打开网页，就能回看 4 / 6 路同步画面、逐帧读视频码流里的 SEI 遥测（挡位 / 车速 / 油门 / 刹车 / 方向盘 / 转向灯 / AP / 坐标），并导出带行车信息水印的视频。'),
    ('本仓库只维护这一套硬件与系统：**Radxa 官方 Debian 12 bookworm BSP / 内核 6.1.84-15-rk2410-nocsf / Intel AX200 无线网卡**。旧 Armbian mainline（Debian 13 / 6.18.x）仍保留兼容代码，但新部署与实测以 BSP 为准。其他型号的开发板、路由器或 NAS 未适配，装不上或功能不可用，不在支持范围。',
     '本仓库只维护 **SY910（RK3528）** 这一套硬件：Armbian trixie / Debian 13.7、内核 `6.12.81-rk35xx-ophub`、板载 `unisoc_wifi`（不支持 AP+STA 并存）。ROCK3A、F50 等其他硬件不在本仓库支持范围，请使用各自的仓库。'),
    ('## v3.2.65 更新（2026-11-28）', zh_policy + '## v3.2.65 更新（2026-11-28）'),
    ('- OTA 支持稳定版 `main` / 测试版 `beta` 切换；当前两者均为 v3.2.50，更新页显示本机版本说明，旧镜像缓存不会再被当作“最新版本”。',
     '- OTA 支持稳定版 `main` / 测试版 `beta` 切换；两个分支独立，先推 `beta` 验证，稳定后再合入 `main`。'),
])

edit('README.en.md', [
    ('**V3.2.65** · A virtual Sentry USB drive · 6-camera synchronized playback · SEI driving telemetry · hardware decode/encode · remote single-stream composite · library · watermarked export — for Radxa ROCK 3A (RK3568) only.',
     '**V3.2.75** · A virtual Sentry USB drive · 6-camera synchronized playback · SEI driving telemetry · hardware decode/encode · remote single-stream composite · library · watermarked export — for SY910 (RK3528) only.'),
    ("Plug a Radxa ROCK 3A (RK3568, 2GB) into the glovebox USB port instead of the factory USB drive: the car keeps recording as usual, and you open a web page over the box's Wi-Fi or a remote connection to review 4 / 6 synchronized camera angles, read the SEI telemetry embedded in the video bitstream frame by frame (gear / speed / accelerator / brake / steering angle / turn signals / Autopilot / GPS), and export clips with a driving-info watermark burned in.",
     "Connect an SY910 (RK3528, 2GB) into the car USB chain in place of the factory USB drive: the car keeps recording as usual, and you open a web page over the box's Wi-Fi or a remote connection to review 4 / 6 synchronized camera angles, read the SEI telemetry embedded in the video bitstream frame by frame (gear / speed / accelerator / brake / steering angle / turn signals / Autopilot / GPS), and export clips with a driving-info watermark burned in."),
    ('This repository is maintained for exactly one hardware/OS combination: **Radxa official Debian 12 bookworm BSP / kernel 6.1.84-15-rk2410-nocsf / Intel AX200 Wi-Fi card**. The legacy Armbian mainline build (Debian 13 / 6.18.x) remains supported in code, but new deployments and measurements use the BSP. Other boards, routers or NAS devices are not adapted; they will not install or will lack features, and are out of scope.',
     'This repository is maintained for **SY910 (RK3528) only**: Armbian trixie / Debian 13.7, kernel `6.12.81-rk35xx-ophub`, onboard `unisoc_wifi` (no AP+STA coexistence). ROCK3A, F50 and other hardware are out of scope here; use their own repositories.'),
    ('## Features', en_policy + '## Features'),
    ('- OTA supports stable `main` / beta `beta` channels. Both are currently v3.2.50; the update page shows the installed manifest notes and no longer presents a stale mirror version as “latest”.',
     '- OTA supports stable `main` / beta `beta` channels. The branches are independent: push to `beta` first, merge into `main` after validation.'),
])

edit('docs/SYSTEM.md', [
    ('`OTA_REPO` 默认 `chyou38/rock3a-tslyun`（公开仓库），可用环境变量 `TSF_OTA_REPO` 覆盖。',
     '`OTA_REPO` 默认 `chyou38/sy910-tslyun`（公开仓库，SY910 专用），可用环境变量 `TSF_OTA_REPO` 覆盖。'),
    ('更新渠道（v3.2.18+）：页面「个性化 → 设置 → 更新 → 更新渠道」可在**稳定版 `main`** 与**测试版 `beta`** 之间切换；清单、镜像源与缓存按渠道分流，互不串用。',
     '更新渠道（v3.2.18+）：页面「个性化 → 设置 → 更新 → 更新渠道」可在**稳定版 `main`** 与**测试版 `beta`** 之间切换；清单、镜像源与缓存按渠道分流，互不串用。\n\nSY910 默认通道为 **`beta`（测试版）**，自动更新默认开启；新功能先推 `beta` 验证，稳定后再合入 `main`。本仓库与 ROCK3A 的 `rock3a-tslyun` 完全隔离，ROCK3A 不受影响。'),
])
