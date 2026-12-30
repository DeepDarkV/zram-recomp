# Changelog

## v1.0.0 (2026-12-31)

首个公开版本。

- **自编 czram.ko**（基于 android16-6.12.69 zram）：qpace-lz4 主压缩 + zstd 冷页重压缩（ZRAM_MULTI_COMP / MEMORY_TRACKING / TRACK_ENTRY_ACTIME），修复 vendor zram 残留 tracepoint 导致的 UBSAN 死机。
- **qpace 硬件 LZ4**：随包提供 `qpace_drv.ko` / `qpace_zram.ko`，开机加载并注册 `qpace-lz4` crypto 算法，实测 `/proc/crypto` selftest passed、zram 压缩流在用。
- **20 GiB zram**：`persist.sys.zram.disksize=16:20480`，由 PerfInit 设定容量并挂 loop44 backing_dev。
- **MIUI ExtM 写回适配**：新增 `/sys/block/zram0/idle_stat`（10 档空闲老化等级页数，2 秒缓存）与 vold/ExtM 的 `<pages> <level>` 写回语法；ExtM mark（vold 写 `all` 到 `/sys/block/zram0/idle`）正常老化，写回真实落到 UFS（`bd_stat` 计数与 `writeback_limit` 扣减对应）。
- **ExtM 配额兜底**：`writeback_limit` 用尽（=0）时每天自动再补 7 GiB（`EXTM_ADD_PAGES=1835008`，`topup_day` 记在 `wb_state`），ExtM 原生 7 GiB + 兜底 7 GiB = 最多 14 GiB/日。
- **后台留存调优**：lmkd 折中 PSI（partial 500ms / complete 1000ms，medium=1001，critical=800）；关闭 UMMS/预加载/预启动/智能省电拦截；VM 参数；关闭 mi_reclaim、mimd、THP；MGLRU 开启（`mglru_on` 开关）；device_config/settings 调整；关键进程 active_fg 保护。
- **算法漂移自愈**：comp_algorithm/recomp_algorithm 被重置时自动 reconfigure 回 qpace-lz4 + zstd；配置失败保证恢复 swap。
- **清理遗留**：移除已由 ExtM 接管的模块自带写回分支与相关参数/状态、移除无效 sysfs 项与遗留属性清理、移除 qpace_lkm 备用路径与废弃 UMMS 调参项；发布包不含运行时日志与状态文件。
- **安装脚本**：`customize.sh` 校验内核版本与三个 `.ko` 的 sha256，不符拒绝安装；`scripts/build-zip.sh` 生成模块 zip。
