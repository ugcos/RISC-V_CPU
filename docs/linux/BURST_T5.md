# 突发读 T5：候选 B 的 PDS 结果与实板验证准备（2026-10-29）

设计与门槛：`docs/linux/BURST_DESIGN.md` §10。本文只记录已经发生的结果；**实板尚未运行**，下面没有任何实板数据。

## 1. 候选 B

| 项 | 值 |
|---|---|
| 源码 | `linux/mmu-burst` @ `ba902f7f`（T4） |
| 配置 | `MMU=1, TRACE=1 (0,0,0,0), DDR_LINEBUF=1, DDR_BURST=1` |
| 构建 | `build/pds/linux-20261028T215605Z-burst-b`（`run_pds_linux.py burst-b --mmu --linebuf --burst --trace 0,0,0,0 --fw build/runs/rtl/T008/firmware-20261028T110407562857Z-fbb2f16c`） |
| 位流 | `soc_linux_top.sbit` SHA256 `7515675eb0666960…`（全文见包内 `SHA256SUMS`） |

## 2. PDS 与 RAM 检查（〔实测〕PDS 报告）

| 项 | A：P3（`4266ec35`） | B |
|---|---|---|
| CPU 慢角 setup WNS | +0.123 ns | **+0.147 ns**（门槛 ≥ +0.10） |
| CPU hold 慢角 / 快角 | +0.062 / +0.046 ns | +0.063 / +0.046 ns |
| 其余 setup/hold | 无负值 | 无负值（"All Constraints Met"） |
| LUT / FF / DRM | 25,411 / 23,018 / 56 | 25,644 / 23,310 / 56 |
| `check_ram_linux.py` | PASS | PASS：INIT 8 块 0 不一致；D-Cache `data0/data1` 256×32 LUT-RAM，`dcache_drm_rows` 为空 |

## 3. 输入一致性 I1–I7（§10.3）

- I1：rvmon INIT `ram-low.hex` `ba1a3dfd…`、`ram-high.hex` `99258c75…`（同一固件目录），`init.mismatch=0`。
- I2：`TRACE=1 (0,0,0,0)`。I3：`soc_linux.fdc` `47382f0b…`。
- I4：134 个 PDS 输入中与 P3 不同的只有 11 个 RTL 文件，都在 §11 范围内：`cache_frontend.sv`、`cache_frontend_native.sv`、`native_cache.sv`、`pipelined_icache.sv`、`soc_linux_domain.sv`、`soc_linux_top.sv`（参数）、`cpu_mem_router.sv`、`cpu_subsys.sv`、`soc_axi_fabric.sv`、`soc_cpu_axi_master.sv`、`soc_ddr_bridge.sv`（含 RF1）。
- I5：`Image-hz100` `31b73c56…`、DTB `837db135…`、`fw_jump.bin` `eef5cfdf…`、`cmd-boot.txt` `a6311781…`、`cmd-load.txt` `cf93128d…`，与 P3 包逐个相同。
- I6：同一 `rvload.ps1`（两个工作树中 SHA256 `c0090eee…` 相同），同样的模式和波特率。
- I7：见 §2。

## 4. 实板操作（需要你操作；未运行）

包目录：`wt/linux-mmu-perf/build/runs/linux/board-burst-b/`（位流、镜像、DTB、OpenSBI、两份命令清单、`SHA256SUMS`）。
在 `wt/linux-mmu-perf` 目录下执行，`P=build/runs/linux/board-burst-b`。开始前确认没有旧的 rvload/PowerShell 进程占用 COM3。

1. 烧录 `$P/soc_linux_top.sbit`。
2. rvmon 自检（B 的 `line_fill_cycles`）：
   `powershell -ExecutionPolicy Bypass -File scripts/linux/rvload.ps1 -Port COM3 -OutDir $P/selftest -Mode selftest`
3. boot1（按 KEY0 后）：
   `powershell -ExecutionPolicy Bypass -File scripts/linux/rvload.ps1 -Port COM3 -OutDir $P/boot1 -Mode boot -Sbi $P/fw_jump.bin -Kernel $P/Image-hz100 -Dtb $P/riscvcpu-mmu-256m-hz100.dtb -CommandFile $P/cmd-boot.txt -PromptSeconds 600`
4. boot2（按 KEY0 后）：同上，`-OutDir $P/boot2 -CommandFile $P/cmd-load.txt`。命令清单最后一行是 P3 的追踪循环，`MMU_OK` 出现后即可停止。
5. 补录 A（N2）：重新烧录 P3 位流 `wt/linux-mmu/build/runs/linux/board-mmu-p3/soc_linux_top.sbit`（`4266ec35…`），执行第 2 步，`-OutDir build/runs/linux/board-mmu-p3-selftest`。

需要回传：`$P/selftest`、`$P/boot1`、`$P/boot2`、`build/runs/linux/board-mmu-p3-selftest` 四个目录（串口原文和 `result.json`）。判据见 `BURST_DESIGN.md` §10.4；未拿到这些原文之前，B 的实板验收不算通过，也不晋升为稳定基线。
