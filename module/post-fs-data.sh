#!/system/bin/sh
# 开机只做“换驱动 + 加载 qpace”：
#   vendor zram0 移除 → insmod czram.ko（设备名 zram0）+ qpace_drv/qpace_zram（qpace-lz4 crypto）
# 不在这里设置压缩算法/大小/swap —— MIUI PerfInit 稍后会 reset zram0（reset 会设回 czram 的默认算法：
# qpace-lz4 主压缩 + zstd 冷页重压缩，见 zram_drv.c 的 default_compressor/default_recomp_compressor），
# 并自己挂 backing_dev loop44/extm、设 16G、swapon。service.sh 仅在检测到算法漂移时才 reconfigure 兜底。
# 不改 /system_ext/etc/perfinit.conf（保持原厂）；UFS 写回交还原厂 MIUI ExtM（czram 提供 idle_stat），
# 日配额用尽由 service.sh 的 extm_topup 补 7 GiB。
# czram 加载失败时回退：重新加载 vendor zram，保证 zram0 存在。
MODDIR=${0%/*}
LOG="$MODDIR/zram_recomp.log"
CTL=/sys/block/zram0

log() { echo "$*" >> "$LOG" 2>/dev/null; echo "zram_recomp: $*" > /dev/kmsg 2>/dev/null; }

case "$(uname -r)" in
  6.12.*-android16-*) ;;
  *) exit 0 ;;
esac
case "$(getprop ro.board.platform) $(getprop ro.soc.model)" in
  *canoe*|*SM8850*|*sm8850*) ;;
  *) exit 0 ;;
esac

# ZRAM 容量：MIUI PerfInit（/system_ext/xbin/system_perf_init，on load-bpf-programs 触发）解析 perfinit.conf
# 的 zram_size（单位 MB）后，还会读 persist.sys.zram.disksize 覆盖之（日志 "modify zramsize: %d"）。
# 反汇编确认该属性格式是 "内存档位GB:zram_MB"，逗号分隔的列表（按 sysinfo totalram 上取整 GB 匹配，本机 16）。
# 单写 "20480" 不匹配（实测被忽略，仍为 16384MB）。post-fs-data 早于 load-bpf-programs，在这里设。
setprop persist.sys.zram.disksize "16:20480"

# 保证 qpace_drv / qpace_zram 已加载（qpace-lz4 crypto 算法，本模块随包自带 ko）
for m in qpace_drv qpace_zram; do
  if ! grep -q "^$m " /proc/modules 2>/dev/null; then
    [ -f "$MODDIR/$m.ko" ] || { log "$m.ko missing, skip"; exit 0; }
    insmod "$MODDIR/$m.ko" 2>>"$LOG" || { log "insmod $m failed, skip"; exit 0; }
    sleep 1
  fi
done
grep -q 'qpace-lz4' /proc/crypto 2>/dev/null || { log "qpace-lz4 crypto missing, skip"; exit 0; }

# 1. 停用现有 zram0 swap（正常开机此时还没 swapon，防御性）
if grep -q '/dev/block/zram0' /proc/swaps 2>/dev/null; then
  swapoff /dev/block/zram0 2>>"$LOG" || { log "swapoff failed, abort"; exit 0; }
fi

# 2. 移除 vendor 预建的 zram0
if [ -d "$CTL" ]; then
  echo 0 > /sys/class/zram-control/hot_remove 2>/dev/null
  sleep 1
fi
if [ -d "$CTL" ]; then
  log "remove zram0 failed, keep vendor zram"
  exit 0
fi

# 3. 卸载 vendor zram
if grep -q '^zram ' /proc/modules 2>/dev/null; then
  rmmod zram 2>>"$LOG"
  sleep 1
fi

# 4. 加载 czram（只挂驱动，不做任何算法/容量/swap 配置）
if ! grep -q '^zram ' /proc/modules 2>/dev/null; then
  if insmod "$MODDIR/czram.ko" 2>>"$LOG" && sleep 1 &&
     grep -q '^czram ' /proc/modules 2>/dev/null && [ -d "$CTL" ]; then
    # 确保 /dev/block/zram0 节点存在（ueventd 通常会自动建）
    dev=$(cat "$CTL/dev" 2>/dev/null)
    if [ -n "$dev" ] && [ ! -b /dev/block/zram0 ]; then
      maj=${dev%:*}; min=${dev#*:}
      mknod /dev/block/zram0 b "$maj" "$min" 2>/dev/null
    fi
    chown root root /dev/block/zram0 2>/dev/null
    chmod 600 /dev/block/zram0 2>/dev/null
    restorecon /dev/block/zram0 2>/dev/null || chcon u:object_r:swap_block_device:s0 /dev/block/zram0 2>/dev/null
    # init.rc 的 on boot 可能早于 czram 注册，先补上 sysfs 属主/权限
    chown root system "$CTL/idle" 2>/dev/null; chmod 0220 "$CTL/idle" 2>/dev/null
    chown root system "$CTL/writeback" 2>/dev/null; chmod 0220 "$CTL/writeback" 2>/dev/null
    chown root system "$CTL/writeback_limit" 2>/dev/null; chmod 0664 "$CTL/writeback_limit" 2>/dev/null
    chown root system "$CTL/writeback_limit_enable" 2>/dev/null; chmod 0664 "$CTL/writeback_limit_enable" 2>/dev/null
    log "czram loaded (driver only; algorithm/swap left to PerfInit then service.sh)"
    exit 0
  fi
  log "insmod czram failed, rollback to vendor zram"
  echo 0 > /sys/class/zram-control/hot_remove 2>/dev/null
  rmmod czram 2>/dev/null
  sleep 1
fi

# 5. 回退：重新加载 vendor zram（由 PerfInit 自行配置，service.sh 后再换 qpace-lz4）
if ! grep -q '^zram ' /proc/modules 2>/dev/null; then
  insmod /vendor_dlkm/lib/modules/zram.ko 2>>"$LOG"
  sleep 1
fi
if [ -d "$CTL" ]; then
  log "fallback: vendor zram loaded"
else
  log "FATAL: no zram0"
fi
