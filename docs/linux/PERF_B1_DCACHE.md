# B1：D-Cache 2 KiB → 4 KiB 候选（2026-10-29，分支 `linux/mmu-dcache4k`，从 `linux/mmu-burst` @ `e5a2248b` 分出）

与候选 B（`BURST_T5.md`）只差一个变量：`DCACHE_BYTES = 4096`。**实板已通过（2026-10-29，见文末），采用 4 KiB。**

| 项 | B（D 2K） | B1（D 4K） | 依据 |
|---|---|---|---|
| 预期 D 读缺失（启动 / 命令段） | 2,202,447 / 770,893 | 1,603,228（−27%）/ 675,666（−12%） | 〔QEMU〕`PERF_NEXT.md` §1，不是实板 |
| 构建 | `linux-20261028T215605Z-burst-b` | `linux-20261028T222213Z-b1-d4k`（`843f6536`） | 〔实测〕PDS |
| 位流 SHA256 | `7515675e…` | `7c1739f2…` | |
| CPU 慢角 setup WNS / hold 慢角 / 快角 | +0.147 / +0.063 / +0.046 ns | +0.198 / +0.060 / +0.045 ns；All Constraints Met | 〔实测〕PDS |
| LUT / FF / DRM | 25,644 / 23,310 / 56 | 26,202 / 23,408 / 56 | 〔实测〕PDS |
| D-Cache RAM | `data0/data1` 256×32 LUT-RAM | `data0/data1` 512×32 LUT-RAM，无 DRM 行；INIT 0 不一致 | 〔实测〕`check_ram_linux.py` |
| 仿真 | — | `run_cpu_ddr.py --burst --d4k` 14/14 PASS（含 Spike），rvmon D2 PASS；这些用例的工作集小于 2 KiB，周期与 2K 相同，看不出容量效果 | 〔仿真〕 |

WNS 比 B 高 0.05 ns，属于布局波动范围（约 ±0.2 ns），不说明 4K 改善了时序。

## 实板比较（2026-10-29，〔实板〕串口原文）

包：`wt/linux-mmu-dcache4k/build/runs/linux/board-b1-d4k/`（软件与 B 包逐个相同，见 `SHA256SUMS`；上板前 7 个文件 SHA 全部核对一致）。步骤与 `BURST_T5.md` §4 相同，把 `P` 换成这个目录。
判据：与 B 的同一指标比较（`Run /init`、首条命令 uptime、md5sum×2、dd、ls），按串口分辨率 0.01 s；收益不显著或功能/RAM 检查任一项失败则保留 2 KiB。
用户烧录 `7c1739f2…`；selftest → KEY0 → boot1（`cmd-boot.txt`）→ KEY0 → boot2（`cmd-load.txt`，`-PromptSeconds 120 -Seconds 10`，`MMU_OK` 后的 P3 追踪循环不计）。

| 指标 | B（`board-burst-b`） | B1（本包） | 差 |
|---|---|---|---|
| rvmon D2 | PASS，fill 73 / store 35 / uload 58 | PASS，fill 76 / store 35 / uload 62 | 单次访问延迟，与容量无关；+3/+4 周期原因 UNKNOWN（DDR 训练或布局） |
| `Run /init`（boot1 / boot2） | 9.62 / 9.63 s | 8.95 / 8.95 s | −0.67 s（−7%） |
| 首条命令 uptime（boot1 / boot2） | 17.76 / 17.80 s | 16.42 / 16.38 s | −1.4 s（−8%） |
| `md5sum /bin/busybox` ×2 | 0.77 / 0.74 s | 0.72 / 0.72 s | −0.02…−0.05 s |
| `dd` 1 MiB 到 tmpfs | 0.59 s | 0.56 s | −0.03 s |
| `ls -lR /usr` | 0.75 s | 0.69 s | −0.06 s |
| 命令结束时 uptime | 29.22 s | 27.62 s | −1.6 s |
| mmutest | ALL PASS | ALL PASS（9 项） | |

串口原文：`selftest/uart.txt`（ecb02c4e）、`boot1/uart.txt`（f42aa4d6）、`boot2/uart.txt`（309df020），各目录有 `result.json`。
结论（实板）：两次启动一致，所有指标改善且超过 0.01 s 分辨率，功能与 RAM 检查通过 → **D-Cache 采用 4 KiB**，B1 作为后续候选（I-Cache 32K 等）的基线。
`Run /init` 的实测降幅（−0.67 s）高于 `PERF_NEXT.md` §4.5 的估算（约 −0.4 s），说明按 QEMU 缺失数 × 73 周期的估算偏保守。
测量结束时板上仍在运行 P3 追踪循环；下次上板前需重新烧录或按 KEY0。

## D-Cache 换 DRM 的可行性（2026-10-29，只读审计 + 自检工具；未改生产 RTL、未跑 PDS、未上板）

### 时序（〔PDS〕B1 布线库副本 `build/runs/sta/b1-d4k-read0q/`，`report_timing -nworst 200 -slack_less_than 1.3`，原 `build/pds` 未动）

D 读出寄存器在网表里是 `data0_doreg/data1_doreg`（LUT-RAM + 输出触发器），慢角 Tco 0.203 ns；STA 中 DRM36K（无输出寄存器）Tco 1.565 ns（DS04001 -6：1.529），替换代价约 +1.36 ns。

| 起点 → 终点 | 现 slack | 换 DRM 估算 |
|---|---|---|
| `data1_doreg[16]` → 追踪环 `s_ret[340]`（仅 TRACE 构建） | +0.560 | −0.80 |
| `data1_doreg[2]` → 乘法器 `u_m/N81_m1/X[2]` | +0.647 | −0.72 |
| `data1_doreg[16]` → `ex_q[316]` | +0.839 | −0.52 |
| `data1_doreg[16]` → 寄存器堆 `registers_q[24][8]` | +0.918 | −0.44 |

slack < 1.3 ns 的 D 读路径 45 条，按估算分档（≥+0.30 适合 / +0.10–0.30 边界 / <+0.10 不建议，仅初筛）：0 / 0 / 45。路径：读出 → 响应选择 → LSU 对齐（`l_value`）→ 写回/旁路（一段扇出 45 的线网 2.07 ns）。
I-Cache DRM 起点的路径无一条 < 1.3 ns（读出直接进取指队列寄存器）。地址侧 `ex_q[473]` → D LUT-RAM 地址 +0.198 ns；DRM 地址建立 −0.067 ns，布线 UNKNOWN。
结论：**不建议直接替换**；与容量无关（4K、8K 同一流水位置），"4K LUT → 4K DRM → 8K DRM" 的第一步就会卡在时序。汇总 `summary.json`。

### 实板读错路自检工具（〔仿真〕）

- `tb/linux/ddr_dcache_ways.S`：同一源码两种构建。`-DBOARD`（`tb/linux/ddr_board.ld`，整幅镜像在 0xC000_0000，rvmon `L`/`B` 在 M 模式进入，串口打印）；
  默认（`tb/linux/ddr.ld`，`tb_cpu_ddr`，tohost）。测试区 0xC008_0000 起 4×STRIDE，STRIDE = DBYTES/2；在板上 D 可缓存窗口 `[0xC000_0000, 0xD000_0000)`、TB 窗口 1 MiB 之内，避开 TB 错误页。
  阶段：字写 → D 失效后 A0/A1 交替读（计数器：缺失 = 2×行数，命中 = 4×字数 − 2×行数）→ 容量回读（缺失 0）→ 替换 A2 A1 A0 A3 A2 A0 → 两路交错字节写/半字写后回读 → 全量回读 → 命中周期（板）。
- 工具：`build_ddr_firmware.py --ld`；`run_cpu_ddr.py` 用例 `dways`（带计数检查）/ `dways_iss`（`-DNOCSR`，Spike 对照）/ `dways_wrong`（TB `+dtest_wrongway` 强制 way0 读出 way1，必须以 tohost=3 结束）；`rvload.ps1 -BootWaitText/-BootWaitSeconds`（默认值不改变 Linux 流程）。

| 配置（`run_cpu_ddr.py --burst [--d4k]`） | dways | dways_iss（Spike） | dways_wrong（注入） |
|---|---|---|---|
| D 4K（B1） | PASS ×2 种子 | PASS ×2，比对 87,616 条 | 检出 ×2（signature 3） |
| D 2K（B） | PASS ×2 | PASS ×2 | 检出 ×2 |

回归：`--burst --d4k --cases exec exec_atomic --stall-seeds 1` 全 PASS（含 Spike），exec 8917 周期与改前一致。结果 `build/runs/dways_d4k*.json`、`dways_d2k.json`、`dways_regress_exec.json`。
未验证：DBYTES 与实际 D 容量不一致时 P3 能否报错（预期能，UNKNOWN）。
〔实板〕2026-10-29，B1 位流 `7c1739f2…`（用户烧录），`ddr.bin` `05e5fb7b…` + DTB `837db135…`：`DTEST dbytes=00001000 stride=00000800 base=c0080000`，`errors=00000000`，**`DTEST PASS`**；`hit256_cycles=0x1d4`（468 周期 / 256 次交替 A0/A1 命中 load，含循环开销约 1.8 周期/次，命中路径成立）。原文 `build/runs/linux/board-b1-d4k/dtest/`（`result.json` status `BOOT_TEXT`）。

板上用法（同一位流，先自检再启动 Linux；DBYTES 必须等于该位流的 D 容量）：
```
PY scripts/build_ddr_firmware.py tb/linux/ddr_dcache_ways.S --define BOARD --define DBYTES=4096 --ld tb/linux/ddr_board.ld
powershell -ExecutionPolicy Bypass -File scripts/linux/rvload.ps1 -Port COM3 -OutDir <包>/dtest -Mode boot -Kernel <固件目录>/ddr.bin -Dtb <包>/riscvcpu-mmu-256m-hz100.dtb -BootWaitText 'DTEST END' -BootWaitSeconds 60 -Seconds 2
```
判据：`DTEST errors=00000000` 与 `DTEST PASS`；本次 DBYTES=4096 板级镜像 `ddr.bin` 1960 B，SHA256 `05e5fb7b…`（`build/runs/rtl/T011/firmware-20261029T055931718268Z-08133305/`）。

### 后续决策

- D 8K：沿用 LUT-RAM 单参数候选（读数据路径不变，LUT 约 +1,100〔估算〕）为首选；但地址侧（`ex_q` → LUT-RAM 地址 → `doreg`）B1 只有 +0.198 ns，
  1K 深 LUT-RAM 多一级选择，地址侧可能转负（UNKNOWN，需 PDS）；DRM 路线需先满足下列任一触发条件再研究 `DOB_REG=1` / 额外 load 周期 / VIPT：
  (1) 需要 ≥16K 而 LUT-RAM 资源或地址侧时序不够；(2) AXI-B1（NPU）LUT 余量放不下 8K LUT-RAM；(3) 先优化读数据旁路（扇出 45 线网）使读路径余量回到 ≥1.5 ns。
- 只有选定候选且功能验证通过后才申请完整 PDS；上板前用本自检。
- 风险：PDS license 剩 5 天（2026-10-29 运行时提示）。
