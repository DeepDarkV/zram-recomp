# zram_recomp —— qpace 硬件 LZ4 + zstd 冷页重压缩（KernelSU 模块）

面向 **Xiaomi 17 (25113PN0EC, SM8850 / canoe)**、内核 `6.12.69-android16-6-g43b5ab7e247d-abogki561813157-4k`、Android 17 的自编 zram 驱动模块：用 `czram.ko` 替换 vendor zram，主压缩走 **QPaCE 硬件 LZ4（qpace-lz4）**，冷页用 **zstd 二级重压缩**，并适配 MIUI ExtM 的 UFS 写回与后台留存调优。

## 功能

- **qpace-lz4 主压缩**：`qpace_drv.ko`（QPaCE 引擎）+ `qpace_zram.ko` 注册 `qpace-lz4` crypto 算法，zram0 压缩流实际使用它（`/proc/crypto` 中 `qpace-lz4` selftest passed、refcnt > 0）。
- **zstd 冷页重压缩**：`czram.ko` 开启 `CONFIG_ZRAM_MULTI_COMP` + `CONFIG_ZRAM_MEMORY_TRACKING` + `CONFIG_ZRAM_TRACK_ENTRY_ACTIME`；空闲页以 `zstd` 二次压缩（service.sh 熄屏且间隔 ≥40 分钟时触发，idle 1800s、threshold 1024、每批 16384 页最多 8 批）。
- **20 GiB zram**：`persist.sys.zram.disksize=16:20480`，由 MIUI PerfInit 开机设定大小并挂 `/dev/block/loop44` 为 backing_dev（`/data/extm/extm_file`）。
- **MIUI ExtM 适配**：czram 提供 ExtM 需要的 `/sys/block/zram0/idle_stat`（10 个空闲老化等级页数）与 vold ExtM 写回语法 `"idle <pages> <level>"`（也兼容无前缀的 `"<pages> <level>"`），使 ExtM 的熄屏/内存压力写回正常工作。
- **ExtM 配额兜底**：ExtM 日配额 `writeback_limit=1835008` 页（7 GiB）用尽后，service.sh 自动再补 7 GiB（每个自然日最多 4 次，合计最多 35 GiB/日）。
- **后台留存调优**：
  - lmkd 折中 PSI：`psi_partial_stall_ms=500`、`psi_complete_stall_ms=1000`、`low=1001`、`medium=1001`、`critical=800`（中等压力不杀，仅在 full-stall critical 时按 adj≥800 杀缓存）。**注意**：MIUI 魔改 lmkd 的 `mi_update_props()` 会用 `persist.sys.mi.psi_partial_stall` / `persist.sys.mi.psi_complete_stall`（默认 250/800）覆盖 `ro.lmk.psi_*`，所以脚本同时固化这两个 persist 属性为 500/1000（complete 不能超过 PSI window 1000ms，否则 lmkd 起不来）；MI mmms 自己的文件抖动杀分支（reason `lower file page and thrashing`）阈值 `persist.sys.mmms.file.thrashing.percentage` / `critical.percentage` 也由默认 30/60 放宽到 60/85；
  - 关闭 UMMS / 预加载 / 预启动 / 智能省电拦截等（`post-fs-data.sh` 的 persist 属性）；
  - VM 参数：swappiness 125、vfs_cache_pressure 150、dirty 5/10、page-cluster 1、watermark_scale_factor 50、min_free_kbytes 32768、compaction_proactiveness 20、oom_dump_tasks 0 等；
  - 关闭 MIUI `mi_reclaim`、停止 `mimd-service2_0`、THP 设为 `never`；
  - 关键进程保护（需要时放入 `active_fg`，swappiness=0）；
  - `device_config` / `settings`：max_cached_processes、max_phantom_processes、proactive_kills_enabled、phantom procs 监控等；
  - MGLRU 强制开启（`mglru_on` 文件存在即启用，开机后被 MIUI 置 0 时由脚本改回 0x0003）。
- **算法漂移自愈**：若 MIUI PerfInit 或其他 zram 管理器（Zram_WebUI）重置了 comp_algorithm/recomp_algorithm，service.sh 会重新配置回 qpace-lz4 + zstd（最多 3 次重试）。

## 适用环境

| 项目 | 值 |
|---|---|
| 机型 | Xiaomi 17（25113PN0EC）|
| 平台 | canoe / SM8850 |
| 内核 | `6.12.69-android16-6-g43b5ab7e247d-abogki561813157-4k`（安装脚本校验 `uname -r`）|
| 系统 | Android 17 / HyperOS（MIUI ExtM 4.0）|
| Root | KernelSU（支持 Magisk 模块格式，install 脚本兼容）|

`post-fs-data.sh` 在平台/内核不匹配时直接跳过（不改任何东西）；`customize.sh` 在安装时校验内核版本与 `.ko` sha256，不符则中止。

## 安装 / 更新

1. 从 Releases 下载 `zram_recomp-v1.0.2.zip`。
2. KernelSU 管理器「安装模块」选择 zip，重启。
3. 验证（重启后）：

```sh
cat /proc/modules | grep -E 'qpace|czram'
cat /sys/block/zram0/comp_algorithm      # 期望 [qpace-lz4]
cat /sys/block/zram0/recomp_algorithm    # 期望 [zstd]
cat /sys/block/zram0/idle_stat           # 10 个整数（空闲老化等级 1..10）
cat /sys/block/zram0/bd_stat             # bd_count / bd_reads / bd_writes
cat /sys/block/zram0/writeback_limit     # ExtM 当日剩余配额（页）
getprop ro.lmk.psi_partial_stall_ms      # 500
getprop persist.sys.mi.psi_partial_stall  # 500（MIUI lmkd 实际读取的值）
getprop persist.sys.mi.psi_complete_stall # 1000
getprop persist.sys.mmms.file.thrashing.percentage           # 60
getprop persist.sys.mmms.file.thrashing.critical.percentage  # 85
```

## 文件说明

| 文件 | 说明 |
|---|---|
| `module.prop` | 模块信息（id=zram_recomp）|
| `czram.ko` | 自编 zram 驱动（qpace-lz4 + zstd + ExtM idle_stat/写回）|
| `qpace_drv.ko` / `qpace_zram.ko` | QPaCE 硬件引擎驱动与 `qpace-lz4` crypto 算法 |
| `post-fs-data.sh` | 开机 early：加载 qpace 驱动、卸载 vendor zram、insmod czram；写入后台留存 persist 属性与 `persist.sys.zram.disksize=16:20480` |
| `service.sh` | 开机后配置/兜底 + 运行时调优 + zstd 冷页重压缩 + ExtM 配额兜底 |
| `system.prop` | 开机加载的 lmkd / QTI 属性（折中 PSI 值）|
| `mglru_on` | 空文件，存在即启用 MGLRU |
| `customize.sh` / `META-INF` | 安装校验脚本（内核版本 + ko sha256）|
| `src/czram/` | czram 驱动源码（基于 android16-6.12.69 zram 改造）|
| `scripts/build-zip.sh` | 重新打包模块 zip |

运行时生成、不在发布包内的文件：`service.log`、`tuning.log`、`wb_state`、`mglru.log`、`zram_recomp.log`。

## 工作流程

### post-fs-data.sh（开机早期，PerfInit 之前）

1. 加载 `qpace_drv.ko`、`qpace_zram.ko`，确认 `/proc/crypto` 有 `qpace-lz4`。
2. 若有旧 zram0 swap 先 swapoff，`hot_remove` 移除 vendor zram0，`rmmod zram`。
3. `insmod czram.ko`（设备名 zram0），修 `/dev/block/zram0` 节点属主权限与 sysfs 节点权限。
4. 写入 persist 调优属性（UMMS 关闭、预加载关闭、lmkd 相关等）与 `persist.sys.zram.disksize=16:20480`。
5. 失败回退：重新 `insmod /vendor_dlkm/lib/modules/zram.ko`，保证 zram0 存在。

随后 MIUI PerfInit 读取 `persist.sys.zram.disksize` 设定 20 GiB、mkswap/swapon、挂 `backing_dev=/dev/block/loop44`。czram 的 `zram_reset_device()` 会把默认算法设回 `qpace-lz4` + `zstd`。

### service.sh（开机后常驻）

1. 等 `sys.boot_completed` 与 PerfInit 完成（`backing_dev` 出现）。
2. 应用 MGLRU、lmkd/VM 调优、关键进程保护、关闭 mi_reclaim/mimd。
3. tick（120 秒）循环：
   - 防漂移重设 lmkd 属性（变化时 `setprop lmkd.reinit 1`）、VM 参数、proc 保护、reclaim 关闭；
   - `extm_topup`：当 `writeback_limit==0` 且当日补充次数未达上限（4 次）时，写回 1835008（+7 GiB）；
   - 若 `comp_algorithm` 不是 `[qpace-lz4]` 或 `recomp_algorithm` 不含 `zstd`：重新 reconfigure（swapoff → reset → 设算法/backing_dev/disksize → mkswap+swapon，保底恢复 swap）；
   - 熄屏且距上轮 ≥40 分钟、电量 ≥25%：`do_recompress`（写 `idle=1800`，批量 `recompress type=idle max_pages=16384 threshold=1024`，最多 8 批）+ `mglru_snapshot`。
4. 手工命令：

```sh
sh /data/adb/modules/zram_recomp/service.sh once    # 立即检查并 reconfigure（如需）
sh /data/adb/modules/zram_recomp/service.sh rc      # 立即做一轮 zstd 冷页重压缩
sh /data/adb/modules/zram_recomp/service.sh tune    # 立即重设整套运行时调优
sh /data/adb/modules/zram_recomp/service.sh topup   # 手工触发 ExtM 配额兜底检查
```

## MIUI ExtM 协作细节

MIUI `ExtendMImpl` 每 ~2 分钟通过 vold 向 `/sys/block/zram0/idle` 写 `all` 标记空闲老化等级；`/sys/block/zram0/idle_stat` 返回 10 个以空格分隔的整数（第 i 个 = level == i 的页数，level = 连续未访问的 mark 次数，封顶 10）。熄屏 10 分钟或内存压力时，ExtM 从 `/sys/block/zram0/idle_stat` 计算可写回页数，通过 vold 向 `/sys/block/zram0/writeback` 写 `"idle <pages> <level>"`（如 `"idle 2000 5"`）。内核先剥掉 `idle ` 前缀再按 `<pages> <level>` 选最多 pages 个 level ≥ 指定值的空闲槽位写回 loop44，并从 `writeback_limit` 扣减对应页数。

- 若 `writeback_limit==0`，service.sh 在当日补充次数 < 4 时补 1835008 页（7 GiB），状态记录在 `wb_state` 的 `topup_day` / `topup_cnt`。
- 每晚午夜 MIUI JobScheduler 会把 `writeback_limit` 重置为 `persist.miui.extm.daily_flush_count`（1835008）；兜底状态按自然日重置。

## MGLRU 开关

- 启用：保留 `/data/adb/modules/zram_recomp/mglru_on`（默认发布包带）
- 停用：删除该文件，service.sh 下一 tick 会把 `/sys/kernel/mm/lru_gen/enabled` 置 0

## 停用 / 回退

- KernelSU 管理器卸载模块后重启即可回到 vendor zram。
- 手动恢复（不改模块文件）：`rmmod czram; insmod /vendor_dlkm/lib/modules/zram.ko`（开机后由 PerfInit 重新配置）。
- 若 `post-fs-data.sh` 检测到内核/平台不匹配会直接跳过，不会改动系统。

## 源码构建（czram.ko）

`src/czram/` 基于 `android16-6.12.69_r00` 的 `drivers/block/zram` 改造，使用 Android 16 内核树（`/workspace/k6src` + `k6build`）构建：

```sh
make -C /workspace/k6src O=/workspace/k6build ARCH=arm64 CC=clang LD=ld.lld LLVM=1 LLVM_IAS=1 \
     KBUILD_MODPOST_WARN=1 M=/workspace/czram_extm modules
```

主要改动（相对 android16-6.12.69 zram）：

- 新增 `qpace-lz4` 压缩后端（通过 crypto API 调用 qpace_zram.ko 注册的算法）；
- 默认算法改为 `qpace-lz4` 主压缩 + `zstd` 副算法，PerfInit reset 后自动保持；
- 去掉 `BLK_FEAT_SYNCHRONOUS` 修复 vendor zram 残留 tracepoint 导致的 UBSAN 死机；
- ExtM 支持：`flags` bit24..31 存 8-bit idle level；`zram_accessed/zram_free_page` 清零；`idle_store("all")` 老化累加并封顶 10；新增只读 `idle_stat`（2 秒缓存）；`writeback_store` 支持 vold 的 `idle <pages> <level>` 与 `<pages> <level>` 语法（原有 `type=`/`max_pages=` 语法保留）；`max_pages` 限流。
