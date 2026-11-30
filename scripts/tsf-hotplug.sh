#!/bin/sh
# tsf-hotplug.sh - 车机盘热插拔守护
#
# 背景: LUN 直接指向物理分区。盘被拔掉/换掉时内核里的 backing fd 已失效, 主机
#       (特斯拉/PC) 只会看到一个"假死"的盘 + I/O 报错; /mnt/tesla 也变成 stale。
# 本脚本每 2 秒轮询, 三种情况都自愈:
#   1) 盘消失        → 移除 mass_storage 功能(不再暴露空 LUN), 懒卸载 /mnt/tesla, 删软链
#   2) 换了盘 / 新盘  → 先断开 → 卸旧挂载 → 挂新盘 → 重新导出并重新接入
#   3) 盘还在但 LUN 被主机"弹出" 清空 → 重新绑定, 不用等 cron
#
# 断开方式: 优先清空 lun.0/file (轻); 主机还占着 (EBUSY) 就断开整个 UDC
#           (等价于拔插一次线, USB 网卡会跟着断 1~2 秒再自愈)。
# 所有 configfs 写入都记 rc, 接不回来时能看出原因; 连续 3 轮接不上就跑一次
#           tesla-gadget.sh on 做全量重建 (最后兜底)。

[ -f /etc/tesla-sentry.conf ] && . /etc/tesla-sentry.conf

: "${TSF_DIR:=/opt/tesla-sentry}"
: "${TSF_GADGET:=}"
MP=/mnt/tesla
LINK="$TSF_DIR/teslacam.dev"
LOG=/root/tesla-hotplug.log
ERR=/tmp/tsf-hotplug.err
INTERVAL=${TSF_HOTPLUG_INTERVAL:-2}
# 主机（Mac/车机）刚接入时会先做 probe/repair，可能把 LUN 清空当作“弹出”。
# 不要在下一轮 2 秒内立刻重绑，否则会形成 弹出→重绑→再弹出 的拉锯。
LUN_RETRY_DELAY=${TSF_LUN_RETRY_DELAY:-8}
ATTACH_FAILS=0
LUN_EMPTY_SINCE=0

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }

find_gadget() {
    if [ -n "$TSF_GADGET" ] && [ -d "$TSF_GADGET" ]; then echo "$TSF_GADGET"; return 0; fi
    for d in /sys/kernel/config/usb_gadget/*/; do
        [ -d "$d/configs" ] && { echo "${d%/}"; return 0; }
    done
    return 1
}

UDC=$(ls /sys/class/udc/ 2>/dev/null | head -1)

# 写 configfs 并把错误码带进日志
wr() {  # $1=路径 $2=值 $3=描述
    if echo "$2" > "$1" 2>"$ERR"; then return 0; fi
    log "  写入失败[$3]: $(tr -d '\n' < "$ERR" 2>/dev/null)"
    return 1
}

# 让主机看不到这个 U 盘: 先试清空 LUN, 占用就断开 UDC
# 注意: configfs 里空文件读出的是 "\n" (还剩 1 字节), 不能用 -s 判空, 必须看内容
detach_host() {
    [ -n "$(cat "$LUN" 2>/dev/null)" ] || return 0
    if ! wr "$LUN" "" "清空LUN"; then
        if [ -n "$UDC" ] && [ -n "$(cat "$GADGET/UDC" 2>/dev/null)" ]; then
            wr "$GADGET/UDC" "" "断开UDC" && log "  LUN 被主机占用, 已断开 UDC (主机侧=拔线)"
        fi
    fi
}

# UDC 若被断开, 重新接入 (最多试 3 次, 失败留给下一轮)
attach_host() {
    [ -n "$UDC" ] || return 0
    [ -z "$(cat "$GADGET/UDC" 2>/dev/null)" ] || return 0
    i=0
    while [ $i -lt 3 ]; do
        if wr "$GADGET/UDC" "$UDC" "接入UDC"; then
            log "  已重新接入主机 (udc=$UDC, state=$(cat /sys/class/udc/$UDC/state 2>/dev/null))"
            return 0
        fi
        i=$((i+1)); sleep 1
    done
    return 1
}

log "hotplug 守护启动 (interval=${INTERVAL}s, udc=${UDC})"

while :; do
    GADGET=$(find_gadget)
    LUN="$GADGET/functions/mass_storage.0/lun.0/file"
    DEV=$(sh "$TSF_DIR/tsf-find-disk.sh" 2>/dev/null)
    CUR=$(findmnt -n -o SOURCE "$MP" 2>/dev/null)
    LUNCUR=$(cat "$LUN" 2>/dev/null)

    # ---- gadget 里连 mass_storage 功能都没了 (开机时盘没枚举出来会走成这形态) ----
    # 这种状态下 UDC 是接上的, 主机看得到一个"没有盘的 USB 设备", 必须全量重建
    if [ -z "$GADGET" ] || [ ! -d "$GADGET/functions/mass_storage.0" ]; then
        if [ -n "$DEV" ]; then
            # 重建前必须把稳定软链和挂载点切到“当前实际盘”。
            # 否则盘符从 sda 变 sdb 时，tesla-gadget.sh 会继续导出旧盘。
            if [ "$CUR" != "$DEV" ]; then
                if [ -n "$CUR" ]; then
                    umount "$MP" 2>/dev/null || umount -l "$MP" 2>/dev/null
                fi
                mkdir -p "$MP"
                if mount -t exfat -o ro,noatime,iocharset=utf8,uid=0,gid=0,fmask=0022,dmask=0022 "$DEV" "$MP"; then
                    log "重建前已挂载当前盘: $DEV -> $MP"
                else
                    log "重建前挂载失败: $DEV (仍尝试直接导出)"
                fi
            fi
            ln -sfn "$DEV" "$LINK" 2>/dev/null
            log "gadget 缺少 mass_storage 功能, 全量重建 ($DEV)"
            sh "$TSF_DIR/tesla-gadget.sh" on >>"$LOG" 2>&1
            sleep "$INTERVAL"; continue
        fi
        sleep "$INTERVAL"; continue
    fi

    if [ -z "$DEV" ]; then
        # ---- 盘不在了 ----
        # 关键: 不要只清空 LUN 后再把 UDC 接回去。空 LUN 会让 Mac/车机
        # 看到一个"有盘但读不出"的假盘，并反复弹窗/重试。
        # 直接移除 mass_storage 功能，主机侧只看到 ecm/acm 复合设备。
        if [ -n "$CUR" ]; then
            umount "$MP" 2>/dev/null || umount -l "$MP" 2>/dev/null
            log "盘已移除: 卸载 $MP (原 $CUR)"
        fi
        if [ -d "$GADGET/functions/mass_storage.0" ]; then
            log "盘已移除: 移除 mass_storage 功能 (原 ${LUNCUR:-$CUR})"
            sh "$TSF_DIR/tesla-gadget.sh" off >>"$LOG" 2>&1
            if [ -d "$GADGET/functions/mass_storage.0" ]; then
                log "mass_storage 仍存在，下一轮重试移除"
            fi
        fi
        rm -f "$LINK" 2>/dev/null
        # off 内部已经重新 bind，保留 ecm/acm；这里不要再 attach_host
        sleep "$INTERVAL"; continue
    fi

    # ---- 盘在, 但挂载点不是它 (新盘 / 换盘) ----
    if [ "$CUR" != "$DEV" ]; then
        detach_host
        sleep 1
        if [ -n "$CUR" ]; then
            umount "$MP" 2>/dev/null || umount -l "$MP" 2>/dev/null
            log "卸载旧挂载 $CUR"
        fi
        mkdir -p "$MP"
        if mount -t exfat -o ro,noatime,iocharset=utf8,uid=0,gid=0,fmask=0022,dmask=0022 "$DEV" "$MP"; then
            ln -sfn "$DEV" "$LINK"
            wr "$LUN" "$DEV" "导出LUN(新盘)"
            sync
            log "新盘已挂载: $DEV -> $MP"
            attach_host
            log "导出完成: lun=$(cat "$LUN" 2>/dev/null) udc=[$(cat "$GADGET/UDC" 2>/dev/null)] mnt=$DEV"
        else
            log "挂载失败(主机的 eject 没生效?): $DEV"
        fi
        sleep "$INTERVAL"; continue
    fi

    # ---- 已挂载同一块盘: 顺手修复稳定软链 (其他脚本/兼容旧逻辑仍会读它) ----
    if [ ! -L "$LINK" ] || [ "$(readlink "$LINK" 2>/dev/null)" != "$DEV" ]; then
        ln -sfn "$DEV" "$LINK" 2>/dev/null
    fi

    # ---- 已挂载同一块盘, 只是 LUN 被主机弹出清空了 ----
    if [ -z "$LUNCUR" ]; then
        now=$(date +%s)
        [ "$LUN_EMPTY_SINCE" -eq 0 ] && LUN_EMPTY_SINCE=$now
        if [ $((now - LUN_EMPTY_SINCE)) -ge "$LUN_RETRY_DELAY" ]; then
            if wr "$LUN" "$DEV" "重新绑定LUN"; then
                log "LUN 被主机弹出, ${LUN_RETRY_DELAY}s 后已重新绑定 $DEV"
                LUN_EMPTY_SINCE=0
            fi
        fi
    else
        LUN_EMPTY_SINCE=0
    fi

    # ---- UDC 掉了就接回来; 连续接不上则全量重建 ----
    if [ -n "$DEV" ] && [ -z "$(cat "$GADGET/UDC" 2>/dev/null)" ]; then
        if attach_host; then
            ATTACH_FAILS=0
        else
            ATTACH_FAILS=$((ATTACH_FAILS+1))
            log "接入失败第 ${ATTACH_FAILS} 轮"
            if [ "$ATTACH_FAILS" -ge 3 ]; then
                log "连续 3 轮接不上, 调 tesla-gadget.sh on 全量重建"
                sh "$TSF_DIR/tesla-gadget.sh" on >>"$LOG" 2>&1
                ATTACH_FAILS=0
            fi
        fi
    else
        ATTACH_FAILS=0
    fi

    sleep "$INTERVAL"
done
