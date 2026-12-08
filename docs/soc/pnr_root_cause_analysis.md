# Linux + NPU + Ethernet SoC：布局布线根因分析（第一阶段，只读，2026-10-29）

工具：PDS 2025.2（Fabric Compiler build 211867），器件 PG2L100H-6 FBG676，顶层 `soc_linux_npu_top`。
数据由 `scripts/soc/pnr_summary.py`（只读 PDS 输出）和日志原文得到；层级均为〔PDS〕，没有一项来自实板。

## 1. 构建身份

| 项 | 值 |
|---|---|
| 分支 / 提交 | `soc/linux-npu-eth` @ `1a9ca04c`（RTL 与 PDS 构建时相同；构建在 `c607837e` 后启动，之后只改了 tb/docs/linux 工具） |
| 构建目录 | `build/pds/linux-20261029T133514Z-npu-full1`（`run_pds_linux.py npu-full1 --mmu --linebuf --burst --dcache-bytes 4096 --icache-bytes 32768 --npu`，固件 `ram-low/high` 与 I32K 种子 3 构建逐字节相同） |
| 约束 | `soc_linux.fdc`（I32K 同一份）+ `ddr3_100pro_v115.rcf` + `pins_eth_rgmii.fdc`（phyrst-v2 原样）；**没有**使用 I32K 的 APM 位置锁定 pcf |
| 对照 | I32K `linux-20261029T104840Z-i32k-notrace-apmlock-handoff`（Linux CPU 单独）；AXI-B1 `soc-b1-20261024T110319Z-probe3`（T081 CPU + NPU V5 + HDMI，布通且时序达标）；`wt/eth-phyrst`（NPU + Eth 单独） |

## 2. 停在哪一步

- Compile、Synthesize、Device Map、Place 都完成，没有错误（`flow.log` 无 `E:`）。Place 用时 8 min 39 s。
- **Route 没有完成**：`run_route.log` 写到第 29 轮（22:57），之后进程不在了（`pds_shell` 不在任务列表，日志不再更新）。
  进程消失与上一会话结束同时发生；日志没有工具错误或许可证错误。**判定：类别 A（进程被终止），不是工具判定失败**。
  它被终止前的状态属于类别 D（严重布线拥塞，仍在收敛）：

| 轮次 | 本构建 未布通 / 耗时 | AXI-B1 | I32K |
|---|---|---|---|
| 5 | 80 411 / 10 s | 72 275（第 6 轮）/ 9 s | 34 500 / 6 s |
| 10 | 48 145 / **116 s** | 47 817 / 9 s | 19 381 / 6 s |
| 15 | 32 209 / **229 s** | 26 767 / 11 s | 11 424 / 8 s |
| 25 | 19 707 / **178 s** | 13 050 / 7 s | 5 902 / 6 s |
| 29 | 16 854 / 166 s（被终止） | 完成于第 112 轮 | 完成于第 94 轮 |

每轮耗时是 B1 的约 20 倍，未布通网络数比 B1 多 30–50%。按每轮约 −4% 外推，还需要 80 轮以上，耗时 UNKNOWN（数小时量级）；即使布通，时序也很可能不达标（见第 4 节）。

## 3. 资源

| 资源 | 综合（`.snr`） | 布局后（`run_place.log`） | 容量 | AXI-B1 布局后 |
|---|---|---|---|---|
| LUT | 54 468（81.8%） | CLMA 41 173 + CLMS 17 958 = 59 131（其中 bypass 3 634、分布式 RAM 2 399） | 66 600 | 53 285 |
| **LUT 层占用（EP_INIT "Design Layer Utilization"）** | — | **99.26%** | — | 89.36% |
| CLM 站点 | — | **CLMA 93%、CLMS 95%** | 11 675 / 4 975 | 84% / 86% |
| FF | 46 167（34.7%） | 46 671（36%） | 133 200 | 40 167 |
| DRM | 130 格（83.9%）：DRM36K 112、DRM18K 36 | 131 格（85%） | 155 | 124 |
| APM | 71（29.6%） | 71 | 240 | 71 |
| GPLL / PPLL | 4 / 2 | 4 / 2 | 6 / 6 | 5 / 2 |
| IO | — | 99 | 300 | — |

LUT 层占用基本就是两个独立设计相加：I32K 单独 46.8% + NPU/Eth 单独 64.3%，减去重复的 DDR IP（约 10%），约 101%，实测 99.26%。
综合阶段的 81.8% 低估了布局压力（LUT6D 合并、bypass LUT、分布式 RAM 都占 LUT 位置）。

主要实例（综合 LUT/FF）：NPU `npu_g.npu` 23 173 / 15 965（其中 `sched/core` 7 952、`sched/output_pipe` 3 518、`engine` 4 257、`lmem` 2 096）；
CPU 域 `u_cpu` 19 354 / 13 697（核心 13 403，其中 `u_predictor` 2 238、`u_rf` 1 860、`u_fetch` 1 521；Cache 前端 4 353）；DDR IP 6 226 / 8 689；
`eth` 2 110 / 4 224；`link` 1 391；`wdma` 744；`u_arb` 246；顶层自身约 1.2k。**没有发现意外复制或异常膨胀的实例**：NPU、Eth、DDR 与 eth-phyrst 单独构建相差在 ±2% 内，CPU 域与 I32K 相差 −4%。

## 4. 时序证据（布线未完成，只有估计值）

| 阶段 | 本构建 | AXI-B1 | I32K |
|---|---|---|---|
| Place 结束（EP_FP）WNS / TNS（ps） | **−1 104 / −208 033** | −358 / −6 940 | −199 / −329 |
| Route 前估计 WNS / TNS | **−250 / −373** | +228 / 0 | +475 / 0 |
| Route 前估计 WHS / THS | −1 052 / −574 720 | −1 038 / −615 071 | −1 131 / −597 457 |

- 布线前 hold 为负是三个构建的共同现象，靠布线器修复，**不是本次特有问题**。
- 布线未完成，没有最差路径报告（逻辑/布线延迟、扇出）。**最差路径属于哪个时钟域：UNKNOWN**。拿到布线后时序报告之前，不对具体路径下结论。

## 5. 拥塞位置（`place.cgs` / `pre_route.cgs`）

- Place 阶段 20 个拥塞窗口，其中 13 个等级 ≥5、最高等级 7（B1 31 个窗口，等级 ≥5 的 17 个；I32K 5 个窗口，等级 ≥5 的 4 个）。
- Route 前 67 个窗口，其中 22 个等级 ≥5（B1 40 个窗口、3 个 ≥5；I32K 17 个窗口、3 个 ≥5）。**这是与 B1 差别最大的一项。**
- 窗口内容：CPU 核心（`u_cpu/u_ss/u_cpu`、`u_predictor`、`u_rf`）占据器件左侧（x≈0–209）并纵贯全高；
  NPU `sched/core/array` 与 CPU 的 `u_predictor`/`u_rf` **混放在同一窗口**（如 place window2：predictor 50%、rf 20%、NPU array 16%，等级 5，232%）；
  DDR PHY 与 `mcdq_axi_rdata_arrange` 所在的右侧 IO 列附近 250%；NPU `sched` / `lmem` 与 DDR 控制器 AXI 通道相邻（等级 5–7）。

## 6. 已确认与未确认

已确认：
1. 布局层 LUT 占用 99.26%、CLM 站点 93–95%，比 B1（89%、84–86%）高约 10 个百分点（日志原文）。
2. 布线器每轮耗时比 B1 高约 20 倍，未布通网络在每个对照轮次都多 30–50%。
3. 资源增量来自 Linux CPU 本身（I32K 比 T081 CPU 大），不是集成逻辑：新增的顶层逻辑约 1.2k LUT，`soc_axil_native`+桥+OWNER 只有几百 LUT。
4. 约束：没有未匹配的时钟约束；`cpu_clk`、DDR、`rgmii_clk` 都被识别，和两侧原工程一致。主要告警是 IP 内部常量寄存器被删除（`Adm-4083`）、IO `BUS_KEEPER` 提示（`ConstraintEditor-4042`，I32K 也有 146 条），与拥塞无关。

未确认（假设）：
- H-a：CPU 与 NPU 交错布局加剧了拥塞（只有窗口组成作证据，没有对比实验）。
- H-b：Place 阶段 WNS −1.1 ns 主要在 CPU 时钟域（I32K 的瓶颈就在 CPU D 侧），但这次也可能是 NPU/DDR 域。UNKNOWN。
- H-c：PDS 的布局选项（`-planning_before_place`、`-plc_decongestion`）能明显改善。手册（UG990004 §4.92）有这些选项，但对本设计的效果 UNKNOWN。

## 7. 前三个根因（按证据强度与影响排序）及最低成本验证

| # | 根因 | 证据 | 最低成本验证 |
|---|---|---|---|
| 1 | **逻辑密度接近器件上限**（LUT 层 99%、CLM 93–95%），布线资源被挤占 | 第 3、6 节日志原文；与 B1 的 10 个百分点差距和 20 倍布线时间同方向 | 综合 + Device Map 即可：任何候选都先看 `Design Layer Utilization` 和 CLM%，目标 ≤ B1 水平（约 89%、85%）。只跑到 place（约 35 分钟）就能比较窗口等级 |
| 2 | **CPU 与 NPU 物理交错**，CPU 核心长条形分布，跨模块连线长 | 第 5 节窗口组成；Place WNS −1.1 ns（B1 −0.36 ns） | 同一网表加 `-planning_before_place true`（无 RTL 改动），只跑 place + 前 15 轮 route，对比第 15 轮未布通数和每轮耗时 |
| 3 | **CPU 核心本身是拥塞热点**（I32K 单独时就有等级 6、200% 的窗口，并且只有靠 APM 位置锁定和换种子才达标） | I32K 的 `place.cgs`；本构建未使用 I32K 的 APM pcf | 与第 2 项分开做：只加 I32K pcf 中 CPU 的 APM 锁定（需要按本顶层的 fdc 重新生成 pcf），看 CPU 区域窗口等级 |

## 8. 结论与下一步

问题本质是**布局密度**，不是综合资源超限，也不是约束错误。只调工具选项（根因 2、3）可能改善布线时间，但大概率无法把 99% 的 LUT 层占用降到 B1 的水平。
降低密度的办法需要逐项评估是否会削减功能，见 `pnr_optimization_report.md`（第二阶段起）。
