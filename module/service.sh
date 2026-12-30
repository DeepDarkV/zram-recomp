#!/system/bin/sh
# zram_recomp 后台服务：
# 1) 开机后 MIUI PerfInit 会 reset zram0（算法被恢复成 lzo-rle），这里在不卸载任何驱动的前提下
#    重新配置为 qpace-lz4 主压缩 + zstd 冷页重压缩；失败自动重试，任何失败都保证恢复 swap。
# 2) 周期对空闲冷页做 zstd 重压缩（idle 1800s, threshold=1024，只压压缩后 >=1KB 的页）。
# 3) MIUI ExtM 负责 UFS 冷页写回（依赖 czram 提供的 idle_stat）；日配额（writeback_limit）
#    用尽后由本脚本再补 7 GiB，每个自然日最多 EXTM_TOPUPS_PER_DAY 次（extm_topup）。
# 4) 后台留存调优：lmkd / VM 参数防漂移、关闭 MIUI 内存回收相关组件。
MODDIR=${0%/*}
LOG="$MODDIR/service.log"
STATE="$MODDIR/wb_state"
CTL=/sys/block/zram0
DS=21474836480              # 20 GiB，与 post-fs-data.sh 的 persist.sys.zram.disksize=20480(MB) 一致

# ---- 重压缩参数 ----
RC_IDLE=1800
RC_THRESHOLD=1024        # 只重压压缩后 >=1KB 的页；已 <1KB 的跳过
RC_MAXPAGES=16384
RC_BATCHES=8
RC_INTERVAL=2400         # 40 分钟一轮

# ---- ExtM 配额兜底 ----
# MIUI ExtM 日配额（writeback_limit）= persist.miui.extm.daily_flush_count = 1835008 页（7 GiB）。
# 用尽后内核返回 EIO、ExtM 不再写回。兜底：用尽（limit==0）时由本脚本给内核再充 7 GiB，
# 每个自然日最多充 EXTM_TOPUPS_PER_DAY 次（EXTM_ADD_PAGES），ExtM 自己继续按它的策略（熄屏/内存压力）写回。
EXTM_ADD_PAGES=1835008
EXTM_TOPUPS_PER_DAY=4
TICK=120

log() { echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG" 2>/dev/null; echo "zram_recomp: $*" > /dev/kmsg 2>/dev/null; }

wait_boot() {
  i=0
  while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ $i -lt 60 ]; do sleep 10; i=$((i + 1)); done
}

# 等 PerfInit 的 extm 初始化完成（它会挂上 backing_dev）；超时就不等了
wait_perfinit() {
  i=0
  while [ $i -lt 60 ]; do
    [ -n "$(cat "$CTL/backing_dev" 2>/dev/null)" ] && return 0
    sleep 2
    i=$((i + 1))
  done
  return 0
}

# 确保 /dev/block/zram0 设备节点存在且属性正确
fix_devnode() {
  dev=$(cat "$CTL/dev" 2>/dev/null)
  [ -n "$dev" ] || return 1
  maj=${dev%:*}; min=${dev#*:}
  if [ ! -b /dev/block/zram0 ]; then
    rm -f /dev/block/zram0
    mknod /dev/block/zram0 b "$maj" "$min" 2>/dev/null
  fi
  chown root root /dev/block/zram0 2>/dev/null
  chmod 600 /dev/block/zram0 2>/dev/null
  restorecon /dev/block/zram0 2>/dev/null || chcon u:object_r:swap_block_device:s0 /dev/block/zram0 2>/dev/null
  return 0
}

# 兜底：只要 zram0 没被 swapon，就设好容量并 mkswap/swapon（不管当前是什么算法）
ensure_swap() {
  grep -q '/dev/block/zram0' /proc/swaps 2>/dev/null && return 0
  [ "$(cat "$CTL/disksize" 2>/dev/null)" = "0" ] && echo "$DS" > "$CTL/disksize" 2>/dev/null
  fix_devnode
  mkswap /dev/block/zram0 >/dev/null 2>&1
  swapon /dev/block/zram0 2>>"$LOG" && log "ensure_swap: swap restored" || log "ensure_swap: swapon FAILED"
}

# 还原 init.rc 对 zram0 sysfs 的属主/权限
fix_sysfs_perm() {
  chown root system "$CTL/idle" 2>/dev/null; chmod 0220 "$CTL/idle" 2>/dev/null
  chown root system "$CTL/writeback" 2>/dev/null; chmod 0220 "$CTL/writeback" 2>/dev/null
  chown root system "$CTL/writeback_limit" 2>/dev/null; chmod 0664 "$CTL/writeback_limit" 2>/dev/null
  chown root system "$CTL/writeback_limit_enable" 2>/dev/null; chmod 0664 "$CTL/writeback_limit_enable" 2>/dev/null
}

# 重新配置 zram0（不卸载驱动、不动其它设备）。成功返回 0。
reconfigure() {
  grep -q 'qpace-lz4' "$CTL/comp_algorithm" 2>/dev/null || return 1
  if grep -q '\[qpace-lz4\]' "$CTL/comp_algorithm" 2>/dev/null && \
     grep -q 'zstd' "$CTL/recomp_algorithm" 2>/dev/null; then
    return 0
  fi
  used=$(awk '$1=="/dev/block/zram0" {print $4}' /proc/swaps 2>/dev/null)
  [ -n "$used" ] || used=0
  if [ "$used" -gt 1048576 ]; then
    log "swap used ${used}KB too high, skip reconfigure"
    return 1
  fi

  old_bd=$(cat "$CTL/backing_dev" 2>/dev/null)
  old_wbl=$(cat "$CTL/writeback_limit" 2>/dev/null)
  old_wble=$(cat "$CTL/writeback_limit_enable" 2>/dev/null)

  echo 0 > "$CTL/writeback_limit_enable" 2>/dev/null
  if grep -q '/dev/block/zram0' /proc/swaps 2>/dev/null; then
    swapoff /dev/block/zram0 2>>"$LOG" || { log "swapoff zram0 failed"; echo "${old_wble:-0}" > "$CTL/writeback_limit_enable" 2>/dev/null; return 1; }
  fi

  # 用 sysfs reset（不能靠写 disksize=0，disksize_store 不接受 0）
  if ! echo 1 > "$CTL/reset" 2>>"$LOG"; then
    log "zram reset failed"
    ensure_swap
    echo "${old_wble:-0}" > "$CTL/writeback_limit_enable" 2>/dev/null
    return 1
  fi
  sleep 1

  if ! echo qpace-lz4 > "$CTL/comp_algorithm" 2>>"$LOG"; then
    log "set comp_algorithm qpace-lz4 failed, fallback lz4"
    echo lz4 > "$CTL/comp_algorithm" 2>/dev/null
  else
    echo "algo=zstd priority=1" > "$CTL/recomp_algorithm" 2>/dev/null || log "set recomp_algorithm failed"
  fi
  if [ -n "$old_bd" ] && [ -b "$old_bd" ]; then
    echo "$old_bd" > "$CTL/backing_dev" 2>/dev/null || log "restore backing_dev failed"
  fi
  if ! echo "$DS" > "$CTL/disksize" 2>>"$LOG"; then
    log "set disksize failed"
    ensure_swap
    return 1
  fi
  fix_devnode
  if ! mkswap /dev/block/zram0 >/dev/null 2>&1; then
    log "mkswap failed"
    ensure_swap
    return 1
  fi
  if ! swapon /dev/block/zram0 2>>"$LOG"; then
    log "swapon failed"
    ensure_swap
    return 1
  fi

  [ -n "$old_wbl" ] && echo "$old_wbl" > "$CTL/writeback_limit" 2>/dev/null
  [ -n "$old_wble" ] && echo "$old_wble" > "$CTL/writeback_limit_enable" 2>/dev/null
  fix_sysfs_perm

  if grep -q '\[qpace-lz4\]' "$CTL/comp_algorithm" 2>/dev/null && \
     grep -q 'zstd' "$CTL/recomp_algorithm" 2>/dev/null && \
     grep -q '/dev/block/zram0' /proc/swaps 2>/dev/null; then
    log "reconfigured: $(cat "$CTL/comp_algorithm" | tr -d '\n') | recomp: $(cat "$CTL/recomp_algorithm" | tr -d '\n') | swapon ok"
    return 0
  fi
  log "reconfigure verify failed"
  ensure_swap
  return 1
}

# ---------------- 状态持久化 ----------------
last_rc=0; topup_day=""; topup_cnt=0
load_state() {
  [ -f "$STATE" ] || return 0
  while IFS='=' read -r k v; do
    case "$k" in
      last_rc) last_rc=$v;;
      topup_day) topup_day=$v;;
      topup_cnt) topup_cnt=$v;;
    esac
  done < "$STATE"
}
save_state() {
  printf 'last_rc=%s\ntopup_day=%s\ntopup_cnt=%s\n' "$last_rc" "$topup_day" "$topup_cnt" > "$STATE.tmp" 2>/dev/null && mv "$STATE.tmp" "$STATE" 2>/dev/null
}

# ---------------- zstd 冷页重压缩 ----------------
do_recompress() {
  before=$(awk '{print $2}' "$CTL/mm_stat" 2>/dev/null)
  echo "$RC_IDLE" > "$CTL/idle" 2>/dev/null
  echo "type=idle max_pages=$RC_MAXPAGES threshold=$RC_THRESHOLD" > "$CTL/recompress" 2>/dev/null
  after=$(awk '{print $2}' "$CTL/mm_stat" 2>/dev/null)
  n=1
  while [ "$before" != "$after" ] && [ $n -lt $RC_BATCHES ]; do
    sleep 20
    echo "type=idle max_pages=$RC_MAXPAGES threshold=$RC_THRESHOLD" > "$CTL/recompress" 2>/dev/null
    before=$after
    after=$(awk '{print $2}' "$CTL/mm_stat" 2>/dev/null)
    n=$((n + 1))
  done
  log "recompress done: compr ${before} -> ${after} (batches=$n)"
  last_rc=$(date +%s)
  save_state
}

# ---------------- ExtM 配额兜底：用尽再加 7 GiB ----------------
# MIUI ExtM 的日配额就是内核 writeback_limit（启动时写 writeback_limit_enable=1，
# 午夜 JobScheduler 重新写入 persist.miui.extm.daily_flush_count=1835008 页=7GiB）。
# 配额减到 0 后 ExtM 的写回返回 EIO、当天不再写。这里在检测到 limit==0 时
# 直接给 writeback_limit 再写 1835008（+7GiB），ExtM 下一次熄屏/内存压力即可继续写回；
# 每个自然日最多补 EXTM_TOPUPS_PER_DAY 次（topup_day/topup_cnt 记在 wb_state），避免无上限消耗 UFS。
extm_topup() {
  [ -e /sys/block/zram0/idle_stat ] || return 0
  [ "$(cat "$CTL/writeback_limit_enable" 2>/dev/null)" = "1" ] || return 0
  lim=$(cat "$CTL/writeback_limit" 2>/dev/null)
  case "$lim" in ''|*[!0-9]*) return 0;; esac
  [ "$lim" -gt 0 ] && return 0
  day=$(date +%Y%m%d)
  [ "$topup_day" = "$day" ] || topup_cnt=0
  if [ "$topup_cnt" -ge "$EXTM_TOPUPS_PER_DAY" ]; then
    return 0
  fi
  echo "$EXTM_ADD_PAGES" > "$CTL/writeback_limit" 2>/dev/null || return 0
  new=$(cat "$CTL/writeback_limit" 2>/dev/null)
  topup_day=$day
  topup_cnt=$((topup_cnt + 1))
  save_state
  log "extm quota exhausted -> top-up #$topup_cnt/$EXTM_TOPUPS_PER_DAY +$EXTM_ADD_PAGES pages (+7GiB), writeback_limit now $new ($day)"
}

# ---------------- MGLRU 开关 ----------------
# 存在 $MODDIR/mglru_on 时开机后强制启用 MGLRU（MIUI init.rc 的 SmartCache 会把它写 0）；
# 删除该文件则保持关闭。启用状态和 vmstat 快照记到 mglru.log 便于对比。
MGLRU_ON="$MODDIR/mglru_on"
MGLRU_LOG="$MODDIR/mglru.log"
apply_mglru() {
  cur=$(cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null)
  if [ -f "$MGLRU_ON" ]; then
    case "$cur" in
      0x0003|0x0007) return 0;;
    esac
    echo y > /sys/kernel/mm/lru_gen/enabled 2>/dev/null
    new=$(cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null)
    echo "$(date '+%m-%d %H:%M:%S') mglru enabled: $cur -> $new" >> "$MGLRU_LOG"
    log "mglru enabled: $cur -> $new"
  else
    if [ "$cur" != "0x0000" ] && [ -n "$cur" ]; then
      echo 0 > /sys/kernel/mm/lru_gen/enabled 2>/dev/null
      log "mglru disabled: $cur -> $(cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null)"
    fi
  fi
}

mglru_snapshot() {
  [ -f "$MGLRU_ON" ] || return 0
  echo "$(date '+%m-%d %H:%M:%S') $(grep -E '^(workingset_refault_anon|workingset_activate_anon|pswpin|pswpout|pgscan_kswapd|pgsteal_kswapd|pgscan_direct|pgsteal_direct) ' /proc/vmstat 2>/dev/null | tr '\n' ' ')" >> "$MGLRU_LOG"
}

# ---------------- 后台留存调优（借鉴 Scene swap-controller 4.4.0 的运行时部分） ----------------
# 属性部分见模块 system.prop / post-fs-data.sh；这里做开机后的运行时参数 + 防止 MIUI 服务回写
RP=/data/adb/ksu/bin/resetprop
TUNE_LOG="$MODDIR/tuning.log"
tlog() { echo "$(date '+%m-%d %H:%M:%S') $*" >> "$TUNE_LOG" 2>/dev/null; }
rp() { [ -x "$RP" ] && "$RP" -n "$1" "$2" 2>/dev/null; }

# value path：仅在当前值与目标不同时才写（记录变化到 tuning.log）
setk() {
  [ -f "$2" ] || return 0
  old=$(cat "$2" 2>/dev/null)
  [ "$old" = "$1" ] && return 0
  echo "$1" > "$2" 2>/dev/null || return 0
  tlog "set $2: $old -> $(cat "$2" 2>/dev/null)"
}

# 重设 lmkd 相关属性；有变化时返回 0，否则返回 1
apply_lmk_props() {
  changed=1
  for kv in \
    ro.lmk.use_psi:true ro.lmk.use_minfree_levels:false \
    ro.lmk.psi_partial_stall_ms:500 ro.lmk.psi_complete_stall_ms:1000 \
    ro.lmk.pressure_after_kill_min_score:800 ro.lmk.thrashing_limit:100 ro.lmk.thrashing_limit_decay:10 \
    ro.lmk.swap_free_low_percentage:1 ro.lmk.swap_util_max:100 ro.lmk.swap_is_low_kill_enable:0 \
    ro.lmk.low:1001 ro.lmk.medium:1001 ro.lmk.critical:800 ro.lmk.critical_upgrade:false \
    ro.lmk.upgrade_pressure:100 ro.lmk.downgrade_pressure:100 ro.lmk.kill_heaviest_task:false \
    ro.lmk.kill_timeout_ms:5000 ro.lmk.enhance_batch_kill:false ro.lmk.enable_adaptive_lmk:false \
    ro.lmk.swap_compression_ratio:4 ro.lmk.lowmem_min_oom_score:1001 ro.lmk.direct_reclaim_threshold_ms:0 \
    ro.lmk.kill_heaviest_task_dup:false ro.lmk.enable_preferred_apps:false ro.lmk.super_critical:800 \
    ro.lmk.direct_reclaim_pressure:0 ro.lmk.reclaim_scan_threshold:0 ro.lmk.nstrat_low_swap:1 \
    ro.lmk.nstrat_psi_partial_ms:500 ro.lmk.nstrat_psi_complete_ms:1000 \
    ro.lmk.psi_scrit_complete_stall_ms:800 ro.lmk.nstrat_psi_scrit_complete_stall_ms:800 \
    ro.lmk.nstrat_wmark_boost_factor:0 ro.lmk.cache_percent:5 \
    ro.vendor.perf.enable.prekill:false vendor.prekill_MIN_ADJ_to_Kill:906 vendor.prekill_MAX_ADJ_to_Kill:1001 \
    vendor.debug.enable.memperfd:false vendor.appcompact.enable_app_compact:false vendor.perf.phr.enable:false \
    ro.vendor.qti.sys.fw.bg_apps_limit:32768 ro.vendor.qti.sys.fw.empty_app_percent:145 \
    ro.vendor.qti.sys.fw.trim_empty_percent:170 ro.vendor.qti.sys.fw.trim_cache_percent:170 \
    ro.vendor.qti.sys.fw.trim_enable_memory:16777216 ro.vendor.qti.sys.fw.bservice_enable:enable \
    ro.vendor.qti.sys.fw.bservice_limit:32768 ro.sys.fw.bg_apps_limit:32768 debug.video.recovery.killenable:false
  do
    k=${kv%%:*}; v=${kv#*:}
    if [ "$(getprop "$k" 2>/dev/null)" != "$v" ]; then
      rp "$k" "$v" && { changed=0; tlog "prop $k -> $v"; }
    fi
  done
  # MIUI lmkd 的 mi_update_props() 用 persist.sys.mi.psi_* 覆盖 ro.lmk.psi_*（默认 250/800），
  # 必须一起设；psi_complete_stall 上限 1000（PSI window=1000ms，>1000 monitor 初始化失败 lmkd 会退出重启）。
  mpc=$(getprop persist.sys.mi.psi_complete_stall 2>/dev/null)
  case "$mpc" in
    ''|*[!0-9]*) ;;
    *) if [ "$mpc" -gt 1000 ]; then
         setprop persist.sys.mi.psi_complete_stall 1000 2>/dev/null && { changed=0; tlog "clamp persist.sys.mi.psi_complete_stall $mpc -> 1000"; }
       fi;;
  esac
  for kv in \
    persist.sys.mi.psi_partial_stall:500 \
    persist.sys.mi.psi_complete_stall:1000 \
    persist.sys.mmms.switch:1 \
    persist.sys.mmms.file.thrashing.percentage:60 \
    persist.sys.mmms.file.thrashing.critical.percentage:85
  do
    k=${kv%%:*}; v=${kv#*:}
    if [ "$(getprop "$k" 2>/dev/null)" != "$v" ]; then
      setprop "$k" "$v" 2>/dev/null && { changed=0; tlog "prop $k -> $v"; }
    fi
  done
  return $changed
}

apply_device_config() {
  dput() {
    [ "$(device_config get "$1" "$2" 2>/dev/null)" = "$3" ] && return 0
    device_config put "$1" "$2" "$3" 2>/dev/null && tlog "device_config $1/$2=$3"
  }
  dput activity_manager max_cached_processes 32768
  dput activity_manager max_phantom_processes 32768
  dput activity_manager no_kill_cached_processes_post_boot_completed_duration_millis 2147483647
  dput activity_manager max_empty_time_millis 2147483647
  dput activity_manager kill_bg_restricted_cached_idle_settle_time 2147483647
  dput activity_manager use_compaction false
  dput activity_manager proactive_kills_enabled false
  device_config put lmkd_native use_minfree_levels false 2>/dev/null
  device_config delete lmkd_native thrashing_limit_critical >/dev/null 2>&1
  settings put global settings_enable_monitor_phantom_procs false 2>/dev/null
  settings put secure allowed_kill_battery_temp_threshhold 65535 2>/dev/null
  tlog "device_config/settings applied"
}

apply_vm_tuning() {
  setk 5 /proc/sys/vm/dirty_background_ratio
  setk 10 /proc/sys/vm/dirty_ratio
  setk 5000 /proc/sys/vm/dirty_expire_centisecs
  setk 10000 /proc/sys/vm/dirty_writeback_centisecs
  setk 150 /proc/sys/vm/vfs_cache_pressure
  setk 20 /proc/sys/vm/compaction_proactiveness
  setk 0 /proc/sys/vm/oom_dump_tasks
  setk 1 /proc/sys/vm/page-cluster
  setk 125 /proc/sys/vm/swappiness
  setk 50 /proc/sys/vm/watermark_scale_factor
  setk 0 /proc/sys/vm/watermark_boost_factor
  setk 1 /proc/sys/vm/compact_unevictable_allowed
  setk 0 /proc/sys/vm/oom_kill_allocating_task
  setk 0 /proc/sys/vm/panic_on_oom
  mfk=$(cat /proc/sys/vm/min_free_kbytes 2>/dev/null)
  if [ -n "$mfk" ] && [ "$mfk" -lt 32768 ]; then setk 32768 /proc/sys/vm/min_free_kbytes; fi
}

# 关键进程保护：若关键进程没被系统放进子 memcg，则放入 active_fg（swappiness=0）。
# 本机 MIUI 已把 system_server/systemui/home 等放进 /dev/memcg/mimd/critical*，会被跳过。
apply_proc_protect() {
  g=/dev/memcg/system/active_fg
  if [ -d /dev/memcg/system ] && [ ! -d "$g" ]; then
    mkdir -p "$g" 2>/dev/null
    echo 0 > "$g/memory.swappiness" 2>/dev/null
    echo 1 > "$g/memory.use_hierarchy" 2>/dev/null
    echo 1 > "$g/memory.move_charge_at_immigrate" 2>/dev/null
    echo 1 > "$g/memory.oom_control" 2>/dev/null
    tlog "created $g (swappiness=0)"
  fi
  [ -d "$g" ] || return 0
  for app in system_server com.android.systemui com.miui.home surfaceflinger android.hardware.graphics.composer vendor.qti.hardware.display.composer-service; do
    pid=$(pidof "$app" 2>/dev/null | awk '{print $1}')
    [ -n "$pid" ] || continue
    mc=$(grep 'memory:' "/proc/$pid/cgroup" 2>/dev/null | cut -d/ -f3)
    if [ -z "$mc" ]; then
      echo "$pid" > "$g/cgroup.procs" 2>/dev/null && tlog "active_fg <- $app($pid)"
    fi
  done
}

# 关闭 MIUI 内存回收相关（mi_reclaim 内核池、mimd 守护、THP）
apply_reclaim_off() {
  if [ -f /sys/kernel/mi_reclaim/info ]; then
    if ! grep -q 'enable_flags: 0x0 ' /sys/kernel/mi_reclaim/info 2>/dev/null; then
      echo "enable 0" > /sys/kernel/mi_reclaim/info 2>/dev/null && tlog "mi_reclaim disabled"
    fi
  fi
  if [ -f /sys/kernel/mm/transparent_hugepage/enabled ] && ! grep -q '\[never\]' /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null; then
    echo never > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null
    tlog "thp enabled -> $(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)"
  fi
  if [ -f /sys/kernel/mm/transparent_hugepage/defrag ] && ! grep -q '\[never\]' /sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null; then
    echo never > /sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null
  fi
  # 停 mimd 守护；mimdtrigger 是触发型 sysfs（写入后读回会被清空），只在服务还在跑时才写 -1
  mt=/sys/module/perf_helper/mimd/mimdtrigger
  if [ "$(getprop init.svc.mimd-service2_0 2>/dev/null)" = "running" ]; then
    stop mimd-service2_0 2>/dev/null
    tlog "stop mimd-service2_0 -> $(getprop init.svc.mimd-service2_0 2>/dev/null)"
    if [ -f "$mt" ]; then
      chmod 644 "$mt" 2>/dev/null; echo -1 > "$mt" 2>/dev/null; chmod 444 "$mt" 2>/dev/null
      tlog "mimdtrigger <- -1"
    fi
  fi
  if [ "$(getprop init.svc.mimd-service 2>/dev/null)" = "running" ]; then
    stop mimd-service 2>/dev/null
    tlog "stop mimd-service -> $(getprop init.svc.mimd-service 2>/dev/null)"
  fi
}

apply_tuning() {
  apply_lmk_props
  if [ $? -eq 0 ] || [ "$1" = "reinit" ]; then
    setprop lmkd.reinit 1 2>/dev/null
    tlog "lmkd reinit triggered"
  fi
  apply_device_config
  apply_vm_tuning
  apply_proc_protect
  apply_reclaim_off
}

load_state
wait_boot
wait_perfinit
apply_mglru
apply_tuning reinit

# 手工测试
case "$1" in
  once) reconfigure; exit $?;;
  rc) do_recompress; exit $?;;
  tune) apply_tuning reinit; exit $?;;
  topup) extm_topup; exit $?;;
esac

# PerfInit 挂上 backing_dev 后还会重新设 disksize、mkswap、swapon，等它做完再重配，
# 不再固定等 60 秒（之前开机后 zram0 会以 lzo-rle 状态跑约 80 秒）。
sleep 5
i=0
while [ $i -lt 15 ] && ! grep -q '/dev/block/zram0' /proc/swaps 2>/dev/null; do sleep 2; i=$((i + 1)); done
[ -f "$LOG" ] && tail -n 2000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"

tries=0
off_cnt=0
while true; do
  apply_mglru
  # 运行时调优防止被 MIUI 服务回写（只在值漂移时才写）
  if apply_lmk_props; then setprop lmkd.reinit 1 2>/dev/null; tlog "lmk props drifted, lmkd reinit"; fi
  apply_vm_tuning
  apply_proc_protect
  apply_reclaim_off
  extm_topup
  if [ -e "$CTL/recomp_algorithm" ]; then
    # 主算法或副算法任一被其它管理器（PerfInit/Zram_WebUI 等）改掉就重配
    if ! grep -q 'zstd' "$CTL/recomp_algorithm" 2>/dev/null || \
       ! grep -q '\[qpace-lz4\]' "$CTL/comp_algorithm" 2>/dev/null; then
      # 仅当系统里还装着别的 zram 管理器（Zram_WebUI 等）时，才给它们最多 60 秒时间
      # 自行应用配置；否则（只剩 PerfInit 重置导致）立即重配，不留 lzo-rle 窗口。
      if [ $tries -eq 0 ] && [ -f /data/adb/modules/zram/module.prop ]; then
        i=0
        while [ $i -lt 12 ]; do
          sleep 5
          if grep -q 'zstd' "$CTL/recomp_algorithm" 2>/dev/null && \
             grep -q '\[qpace-lz4\]' "$CTL/comp_algorithm" 2>/dev/null; then
            break
          fi
          i=$((i + 1))
        done
        if grep -q 'zstd' "$CTL/recomp_algorithm" 2>/dev/null && \
           grep -q '\[qpace-lz4\]' "$CTL/comp_algorithm" 2>/dev/null; then
          continue
        fi
      fi
      # 被重置掉了就重配，最多 3 次，之后静默慢检查
      if [ $tries -lt 3 ]; then
        tries=$((tries + 1))
        if reconfigure; then
          log "reconfigure ok (try $tries/3)"
        else
          log "reconfigure failed (try $tries/3)"
        fi
        sleep 120
      else
        sleep 600
      fi
      continue
    fi

    now=$(date +%s)
    bl=$(cat /sys/class/backlight/panel0-backlight/brightness 2>/dev/null)
    cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)

    if [ "${bl:-1}" = "0" ]; then off_cnt=$((off_cnt + 1)); else off_cnt=0; fi

    # zstd 冷页重压缩：熄屏、电量>=25、距上轮>=40min
    if [ "$off_cnt" -ge 1 ] && \
       [ $((now - last_rc)) -ge "$RC_INTERVAL" ] && \
       [ "${cap:-50}" -ge 25 ]; then
      do_recompress
      mglru_snapshot
    fi

    sleep "$TICK"
  else
    sleep 600
  fi
done
