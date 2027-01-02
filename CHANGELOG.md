# Changelog

## v1.0.3-clean (2026-12-31)

干净版（clean 分支）：与 v1.0.3 功能相同但**不包含任何 Scene swap-controller 4.4.0 的后台留存 / lmkd / VM 调参**。

- 删除 `system.prop`（ro.lmk.* / QTI 属性）。
- `post-fs-data.sh`：删除全部 swap-controller persist 调优属性（UMMS、mmms、mi.*、miui/*、preload/precache/prestart、spc、minfree_* 等），只保留 `persist.sys.zram.disksize=16:20480`。
- `service.sh`：删除 `apply_lmk_props` / `apply_device_config` / `apply_vm_tuning` / `apply_proc_protect` / `apply_reclaim_off` / `apply_tuning` 及 `tune` 手工命令；保留 20 GiB zram、qpace-lz4 主压缩 + zstd 冷页重压缩、ExtM `idle_stat`/写回语法 + 配额续补（+7 GiB × 最多 4 次/日）、算法漂移自愈。
- 不触碰 lmkd / lmkd_native / `persist.sys.*` 调优 / device_config / settings / mi_reclaim / mimd / THP / MGLRU，全部保持 MIUI 原厂状态。

## v1.0.3 (2026-12-31)

取消我们自己加的调参（只在极限测试下有用、日常使用是负优化），只保留 swap-controller 4.4.0 学到的参数。

- **lmkd 调参回到 swap-controller 原值**：`ro.lmk.psi_partial_stall_ms=250`、`psi_complete_stall_ms=700`、`medium=906`、`nstrat_psi_partial_ms=250`、`nstrat_psi_complete_ms=700`（此前折中的 500/1000/1001 撤回）；`persist.sys.mi.psi_partial_stall=250`、`psi_complete_stall=800`、`persist.sys.mmms.file.thrashing.percentage=30`、`critical.percentage=60`（同 swap-controller `system.mi.prop`）；`service.sh` 仍做防漂移重设，去掉 psi_complete_stall 钳制。
- **移除 MGLRU 强制开启**：删除 `mglru_on`、`apply_mglru`/`mglru_snapshot`（MGLRU 会触发死机，不保留）。
- 保留：20 GiB zram 容量、zstd 冷页重压缩、ExtM 写回配额自动续补（+7 GiB × 最多 4 次/日）、swap-controller 4.4.0 的其余参数（persist 属性、VM 参数、`device_config`/`settings`、关键进程 `active_fg`、关闭 mi_reclaim/mimd/THP）。

## v1.0.2 (2026-12-31)

修复「lmkd 折中 PSI 调参没有生效」：MIUI 魔改 lmkd 的 `mi_update_props()` 会用 `persist.sys.mi.psi_partial_stall`（默认 250）和 `persist.sys.mi.psi_complete_stall`（默认 800）覆盖 `ro.lmk.psi_*`，而模块 `post-fs-data.sh` 之前恰好把这两个属性写成了 250/800，导致 `ro.lmk` 的 500/1000 从未进入 lmkd（实测 lmkd 进程内存里是 250/800；改为 persist.sys.mi.*=500/1000 后 lmkd 内存才变为 500/1000）。另外 02:56 的杀后台理由是 MI mmms 分支的 `cw` 和 `lower file page and thrashing`（由 `persist.sys.mmms.file.thrashing.percentage=30` / `critical.percentage=60` 控制）。

- **post-fs-data.sh**：`persist.sys.mi.psi_partial_stall=500`、`persist.sys.mi.psi_complete_stall=1000`（从 250/800 改）；`persist.sys.mmms.file.thrashing.percentage=60`、`critical.percentage=85`（从 30/60 改，放宽文件抖动杀分支）；补充 MI lmkd 覆盖关系的注释。
- **service.sh**：`apply_lmk_props` 增加对上述 persist 属性的防漂移检查和重设（改了会触发 lmkd reinit），并把 `persist.sys.mi.psi_complete_stall` 钳制到 ≤1000（>1000 会让 PSI monitor 初始化 EINVAL，lmkd 反复退出重启——实测写 1010 时 logcat 报 `/proc/pressure/memory write failed for psi stall type 'full'; errno=22`）。
- **system.prop**：补充说明 `ro.lmk.psi_*` 会被 `persist.sys.mi.*` 覆盖，保留同值兜底。
- **README**：更新 lmkd 说明和验证命令（v1.0.2）。

## v1.0.1 (2026-12-31)

修复 ExtM 写回在开机十几分钟内把 7 GiB 配额消耗光、之后「不再回写」的问题。

- **czram.ko**：`writeback_store` 识别 vold `runExtMFlush` 实际写入的 `idle <pages> <level>` 语法（如 `idle 2000 5`），先剥掉 `idle ` 前缀再按 `<pages> <level>` 选页（最多 pages 个 level ≥ 指定值的空闲槽位）；在此之前它落到 AOSP `parse_mode("idle")` 分支，无视数量/等级扫掉全部 ZRAM_IDLE 页，一次就把 7 GiB `writeback_limit` 写到 0，ExtM 随即停掉所有 mark/flush（`getQuotaLeft()==0`）。无前缀 `<pages> <level>` 仍兼容。
- **service.sh**：`extm_topup` 由「每天最多补 1 次」改为每个自然日最多 `EXTM_TOPUPS_PER_DAY=4` 次（`wb_state` 新增 `topup_cnt`，日志 `top-up #N/4`）。
- README / customize.sh（czram.ko sha256）同步更新。

## v1.0.0 (2026-12-31)

首个公开版本。

- **自编 czram.ko**（基于 android16-6.12.69 zram）：qpace-lz4 主压缩 + zstd 冷页重压缩（ZRAM_MULTI_COMP / MEMORY_TRACKING / TRACK_ENTRY_ACTIME），修复 vendor zram 残留 tracepoint 导致的 UBSAN 死机。
- **qpace 硬件 LZ4**：随包提供 `qpace_drv.ko` / `qpace_zram.ko`，开机加载并注册 `qpace-lz4` crypto 算法，实测 `/proc/crypto` selftest passed、zram 压缩流在用。
- **20 GiB zram**：`persist.sys.zram.disksize=16:20480`，由 PerfInit 设定容量并挂 loop44 backing_dev。
- **MIUI ExtM 写回适配**：新增 `/sys/block/zram0/idle_stat`（10 档空闲老化等级页数，2 秒缓存）与 vold/ExtM 的 `<pages> <level>` 写回语法；ExtM mark（vold 写 `all` 到 `/sys/block/zram0/idle`）正常老化，写回真实落到 UFS（`bd_stat` 计数与 `writeback_limit` 扣减对应）。
- **ExtM 配额兜底**：`writeback_limit` 用尽（=0）时自动再补 7 GiB（`EXTM_ADD_PAGES=1835008`，`topup_day` 记在 `wb_state`），ExtM 原生 7 GiB + 兜底 7 GiB = 最多 14 GiB/日。
- **后台留存调优**：lmkd 折中 PSI（partial 500ms / complete 1000ms，medium=1001，critical=800）；关闭 UMMS/预加载/预启动/智能省电拦截；VM 参数；关闭 mi_reclaim、mimd、THP；MGLRU 开启（`mglru_on` 开关）；device_config/settings 调整；关键进程 active_fg 保护。
- **算法漂移自愈**：comp_algorithm/recomp_algorithm 被重置时自动 reconfigure 回 qpace-lz4 + zstd；配置失败保证恢复 swap。
- **清理遗留**：移除已由 ExtM 接管的模块自带写回分支与相关参数/状态、移除无效 sysfs 项与遗留属性清理、移除 qpace_lkm 备用路径与废弃 UMMS 调参项；发布包不含运行时日志与状态文件。
- **安装脚本**：`customize.sh` 校验内核版本与三个 `.ko` 的 sha256，不符拒绝安装；`scripts/build-zip.sh` 生成模块 zip。
