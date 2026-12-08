# Linux + NPU + Ethernet SoC：资源与布线优化记录（第 1 轮，2026-10-29）

根因见 `pnr_root_cause_analysis.md`：布局阶段 LUT 层占用 99.26%，CLM 站点 93–95%（AXI-B1 为 89%、84–86%）。
本轮按"先综合筛选，再布局验证，最后完整 PDS"执行。所有数据层级为〔PDS〕；本轮没有生成位流。

## 1. PDS 任务处理

| 构建 | 内容 | 实际阶段（日志） | 处理 |
|---|---|---|---|
| `linux-20261029T133514Z-npu-full1` | 基线全流程 | Route 第 29 轮，进程随上一会话结束而停止 | 保留，不再续跑 |
| `linux-20261029T150929Z-v-plan2` | 同一网表，`place -planning_before_place Enable` | Place 完成并保存；Route 刚启动 | **手动停止 Route**（只结束该构建的 `pds_shell` 进程 33768/50184；日志里的 `Flow-0189 Internal error` 是停止造成的）。目录与布局结果都保留 |
| `linux-20261029T151114Z-c1-nodiag-syn` | `ETH_DIAG=0`，只到 Synthesize | 完成 | — |
| `linux-20261029T152118Z-c2-nolinebuf-syn` | `DDR_LINEBUF=0`，只到 Synthesize | 完成 | — |

当前没有运行中的 PDS。`v-plan2` 的布局结果（只作物理诊断，不作为候选）：

| 指标 | full1 | v-plan2 |
|---|---|---|
| LUT 层占用 | 99.26% | 99.26%（同一网表，不变） |
| CLMA / CLMS | 93% / 95% | 92% / 93% |
| 布局后线长 | 1 093 872 | 1 069 440（−2.2%） |
| Place WNS / TNS（ps） | −1 104 / −208 033 | −973 / −146 383 |
| Place 拥塞窗口等级 ≥5 | 13 | 14 |

结论：模块级布局规划只有小幅改善，**不能解决密度问题**。之后不再单独试布局选项。

## 2. 综合筛选结果（基线 `linux-20261029T132535Z-npu-syn3`，同一 RTL 与参数）

| 候选 | 改动 | LUT | FF | DRM36K / DRM18K | APM | 判定 |
|---|---|---|---|---|---|---|
| 基线 | — | 54 468 | 46 167 | 112 / 36 | 71 | — |
| C1 `ETH_DIAG=0` | 顶层不再读出以太网接收诊断（0x134–0x1B8、0x800–0xFFC 读 0），综合自动删除这部分逻辑 | **−534（−1.0%）** | **−1 391** | 0 / −1 | 0 | 有效但收益小 |
| C2 `DDR_LINEBUF=0` | CPU DDR 桥单行读缓冲关闭（突发填充保留） | −105 | −252 | 0 / 0 | 0 | **淘汰**：收益在综合波动范围内（NPU 部分本身有 ±100 LUT 浮动） |

C1 的参数传递已核实：`result.json` 记录 `ETH_DIAG = 0`；减少的部分全部在 `eth`（−503 LUT / −1 414 FF，其中 `mac_rx` −78 / −327，是诊断计数器），
接收 FIFO（`rxq`）、CRC 和帧解析逻辑仍在。数据通路、0x130 状态寄存器、UDP 协议都不变；`read_rx_diag.py` 这类诊断工具会读到 0。
默认值 `ETH_DIAG=1` 的仿真回归（`npu_m2`）PASS。

## 3. 资源热点核查（只读，无 PDS）

- 集成本身没有带来浪费：各实例与单独构建相比，NPU/Eth/DDR 相差 ±2%，CPU 域 −4%；集成新增的顶层逻辑约 1.2k LUT。
- CPU 配置的历史增量（综合 LUT，来自已有构建）：MMU 基线 23.4k → 行缓冲 +0.3k → 突发 +0.2k → D-Cache 4K +0.56k → I-Cache 32K +0.66k（这几次构建都带 TRACE，绝对值偏高 1.7k，但增量可比）。
  **把 CPU 退回最早的已验证配置，最多也只能省约 1.7k LUT**，而且会损失已经实板验证的性能。
- NPU：`sched/core` 7 952、`engine` 4 257、`output_pipe` 3 518、`lmem` 2 096；per-layer perf 表（`perf_mem`）在 DRM 里，不占 LUT；
  `sched` 里没有用到的 perf 输出已经被删掉。没有发现重复阵列或没能推断成 DRM 的大数组。
- 控制集 1 154 个；带异步复位的 FF 有 30.6k。这会影响 LUT 与 FF 的打包，但改动面太大，本轮不处理。

**结论**：与 B1 的密度差距约 5k LUT（10%），等价改写和调试项裁剪合计只能省约 0.6k，远远不够。剩下的差距只能用会改变系统能力的手段来弥补，这需要你决定。

## 4. 最值得实施的前三项

| # | 项目 | 预计收益 | 风险 | 最低成本验证 |
|---|---|---|---|---|
| 1 | **C1 `ETH_DIAG=0`**（已实现为参数，默认关闭） | 实测 −534 LUT、−1 391 FF、−1 DRM18K | 失去以太网接收诊断计数和抓包，以后排查链路问题只能换回 phyrst-v2 位流；数据通路不变 | 已完成综合；采用后再补一次 `npu_m2` 仿真 |
| 2 | **布局层占用门槛检查**（工具层面，不改设计）：每个候选只跑到 Place 的 EP_INIT（约 1 分钟）读 "Design Layer Utilization"，看完就停 | 不省资源；让每次筛选从 35 分钟以上缩短到约 25 分钟（综合）+ 1 分钟 | 无 | 对 C1 网表执行一次 |
| 3 | **需要你决定的容量项**（三选一或组合；每项都会改变已经验证过的能力，未经你确认不实施）：<br>a. NPU 侧：去掉 per-layer perf 读出等可选功能（预计 <0.5k，收益小）；<br>b. CPU 侧：退回 B 配置（D-Cache 2K、I-Cache 16K；预计 −1.2k LUT，但实板 `Run /init` 会从 8.0 s 退到约 9.6 s，并且要重新做 D2/mmutest 实板验证）；<br>c. 接受约 98% 的密度，转向布局区域约束（`def_region`/`def_inst_region`，手册 UG990002 §3.2.4 已核实用法），把 CPU 与 NPU 分开放置，靠更长的布线时间换取布通（结果不确定，每次全流程可能需要数小时） | a <1%；b 约 2%；c 0% | b 影响 CPU 性能基线；c 可能布不通，或时序不达标 | a/b：只做综合 + EP_INIT；c：需要做一次布局实验（不进入 Route） |

## 5. 下一次完整 PDS 的启动条件

必须同时满足：
1. 候选网表在 EP_INIT 的 LUT 层占用 **≤ 92%**，并且 Place 完成后 CLMA/CLMS **≤ 88%**。B1 为 89%/84–86%，留了约 3 个百分点给布线；这个门槛是参考 B1 定的工程判断，并非手册给出的数值。
2. 候选对功能的影响已经由你确认（尤其是第 4 节第 3 项）。
3. 默认配置的 `npu_m2` 与 rvmon D2 仿真回归通过。
4. 只运行一个 PDS 任务；PDS license 2026-11-03 到期，必须在到期前完成。

目前没有任何候选满足第 1 条（C1 预计约 98%），所以**现在不启动完整 PDS**。

# 第 2 轮（2026-10-30）：周期等价的 CPU 存储映射修正

原则：不改 CPU/NPU 的周期行为，只修正"本该是 RAM 却被做成触发器 + 大选择器"的存储。来源：综合日志 `Sdm-0001 Found Ram` 清单与各实例 FF 数对照
（分支预测器的表、I-Cache 有效位/LRU 都没有被推断成 RAM，因为它们带复位清零）。

## D-Cache 数据改 DRM 为何时序变差（已有证据，不重做）

`docs/linux/PERF_B1_DCACHE.md`（〔PDS〕B1 布线库 STA）：D-Cache 读出寄存器是"LUT-RAM + 输出触发器"，慢角 Tco 0.203 ns；DRM36K 不带输出寄存器时 Tco 1.565 ns，
多出约 1.36 ns。读出之后同一拍还要经过响应选择 → LSU 对齐 → 写回/旁路（其中一段扇出 45 的线网约 2.07 ns），45 条 slack < 1.3 ns 的路径全部会变负。
用 DRM 自带的输出寄存器可以消掉 Tco，但会多一拍 load 延迟，属于性能变化。结论不变：**不采用**。

## 候选与结果

| 候选 | 改动 | 功能 / 周期 | 资源（综合） | 时序（CPU 单独 PDS） |
|---|---|---|---|---|
| K2 `BTB_LUTRAM=1` | `branch_predictor` 的 tag/target/counter 表不再随复位清零（每次读都受 `valid_q` 门控），标 `syn_ramstyle lut_ram` | 模块级锁步 3 种子 × 30 万拍 0 不一致；`run_cpu_ddr` I32K 22 个用例摘要与基线**逐字节相同**；rvmon D2 结束时刻相同（12 078 585 ns） | CPU：**−1 378 LUT、−2 944 FF**；集成：−1 410 LUT（预测器） | `linux-20261029T165605Z-cpu-btblr`：CPU 慢角 WNS **+0.345**（最差为乘法器路径），全部角 0 违例，hold +0.062，RAM 检查 PASS。I32K 同流程单次 +0.330、种子 1–3 为 +0.128/+0.143/+0.201，说明没有变差（单次布局有约 ±0.2 ns 波动） |
| K1 `ICACHE_META_LUTRAM=1` | I-Cache `valid0/valid1/lru`（3×512 FF）改 LUT-RAM：每拍唯一写地址 `meta_wa`，复位后 512 拍扫描清零 | `run_cpu_ddr` 22 个用例全部 PASS（Spike 比对），事件计数全同，无停顿用例周期**恰好 +512**（复位扫描），之后逐拍行为不变；rvmon D2 PASS 且计数相同 | CPU：**−1 221 LUT、−1 536 FF**（在 K2 基础上） | `linux-20261029T173400Z-cpu-btb-imeta`（K2+K1）：CPU 慢角 WNS **+0.165**（最差仍是乘法器 `ex_q[467]` → APM），全部角 0 违例，hold +0.060，RAM PASS |
| C1 `ETH_DIAG=0` | 第 1 轮 | — | −534 LUT、−1 391 FF | — |

## 集成版布局密度（只跑到 Place，不进布线）

| 网表 | LUT（综合） | LUT 层占用 | CLMA / CLMS | Place WNS / TNS（ps） | 线长 |
|---|---|---|---|---|---|
| 基线 full1 | 54 468 | 99.26% | 93% / 95% | −1 104 / −208 033 | 1 093 872 |
| C1 + K2（`linux-20261029T170735Z-npu-c1btb-map` → `*-c1btb-place`） | 52 302 | **94.58%** | **87% / 89%** | **−465 / −2 262** | 966 341 |
| **C1 + K2 + K1**（`linux-20261029T173415Z-npu-c1btbim-map` → `linux-20261029T174243Z-c1btbim-place`） | **51 139** | **91.23%** | **85% / 87%** | **−112 / −145** | 955 444 |

第 1 轮定的完整 PDS 门槛（LUT 层 ≤ 92%、CLM ≤ 88%）**已满足**。集成仿真（默认参数以外加 `--btblr --imeta --npu`）：`npu_m2` PASS、rvmon D2 PASS（fill 58 / store 35 / uload 45）。
仍待用户确认的功能影响：C1 去掉以太网接收诊断；K1 复位后 I-Cache 多 512 拍（5.12 µs）初始化。

## 集成版完整 PDS（2026-10-30，`linux-20261029T213709Z-npu-full2`）

命令：`run_pds_linux.py npu-full2 --mmu --linebuf --burst --dcache-bytes 4096 --icache-bytes 32768 --npu --top-param ETH_DIAG=0
--top-param BTB_LUTRAM=1 --top-param ICACHE_META_LUTRAM=1 --fw build/runs/rtl/T008/firmware-20261029T132202600070Z-ff0dd6d8`（源码 058c5874，
未加 I32K APM pcf）。全部阶段完成到 gen_bit_stream，0 error。〔PDS〕

| 项目 | 结果 |
|---|---|
| 布线 | 第 108 轮 unrouted = 0、overused = 0（full1 第 29 轮仍有约 1 万条未布通） |
| 时序总结 | `Design Summary : All Constraints Met.` |
| 慢角 setup WNS（ns） | cpu_clk **+0.289**（最差 `u_store_buffer kind_q` → `u_dcache cached_q`）；ddrphy_sysclk +0.286；rgmii_clk +0.616；rst_clk +1.343；DDR PHY 跨钟 ≥ +1.193 |
| hold WHS（ns，慢/快角） | cpu_clk +0.062 / +0.044；ddrphy_sysclk +0.061 / +0.044；rgmii_clk +0.154 / +0.096；全部 THS = 0 |
| recovery/removal、脉宽、skew | 全部为正 |
| RAM 检查 `check_ram_linux.py` | PASS：boot RAM 8 块 8192 字 0 不一致；D-Cache data0/data1 为 LUT-RAM，未进 DRM |
| 存储映射核实 | `u_predictor` tag/target/counter 与 I-Cache `valid0/valid1/lru` 均在 LUT-RAM 清单中 |
| 位流 | `prj_tasks/pnr_1/generate_bitstream/soc_linux_npu_top.sbit`，SHA256 `16ffb021014792d0fd14c3a16ac84caf6f71e1c67c3a77e819ea7f9082233646` |

晋升门槛（CPU 慢角 WNS ≥ +0.10、其余不为负）满足。仍未做：实板（Linux Shell、NPU 推理、以太网 UDP），需用户烧录后按 `linux_npu_eth_board.md` 验收。
`check_ram_linux.py` 本次改为同时识别 `soc_linux_npu_top_syn.vm`（工具改动，判据不变）。

## 集成版完整 PDS，串口 FIFO 128/256（2026-10-30，`linux-20261029T232434Z-npu-full3-uart`）

命令与 npu-full2 相同，只换标签；源码 a1221655（`UART_TX_DEPTH=128`、`UART_RX_DEPTH=256`），全部阶段完成到 gen_bit_stream，exit 0、0 error。〔PDS〕

| 项目 | 结果 |
|---|---|
| 布线 | 第 219 轮 unrouted = 0（full2 第 108 轮） |
| 时序总结 | `Design Summary : All Constraints Met.` |
| 慢角 setup WNS（ns） | cpu_clk **+0.110**（最差 `u_cpu mem_q[444]` → `u_dcache cached_q`，CPU 内核路径，不经过 UART）；ddrphy_sysclk +0.133；rgmii_clk +0.366；DDR PHY 跨钟 ≥ +0.472 |
| hold WHS（ns，慢/快角） | cpu_clk +0.063 / +0.045；ddrphy_sysclk +0.058 / +0.044；rgmii_clk +0.159 / +0.117；全部 THS = 0 |
| recovery/removal、脉宽、skew | 全部为正 |
| 布局层占用 | LUT 91.548%（full2 91.231%，+0.32 点）、LUTM 16.859%（+0.31 点）、FF 33.407%、DRM 83.548%（不变） |
| RAM 检查 `check_ram_linux.py` | PASS；D-Cache data0/data1 为 LUT-RAM |
| 位流 | `prj_tasks/pnr_1/generate_bitstream/soc_linux_npu_top.sbit`，SHA256 `2aefff8019d2b7f96e3d8cd791ecd261afbacbcfa004fdcdb059a0fb5844473a` |

晋升门槛满足，但 CPU 余量只有 0.010 ns，比 full2 少 0.18 ns。最差路径与 UART 无关，差异来自布局波动（拥塞上升，布线轮数翻倍）。
配套 DTB：`build/runs/soc_npu/sw/riscvcpu-mmu-256m-npu-fifo128.dtb`。仍未做：实板。

## 软复位键版完整 PDS（2026-10-31，`linux-20261030T161123Z-npu-full4-rstkey`，分支 `soc/linux-npu-rstkey`）

相对 full3 的唯一 RTL 改动（b24bde41）：长按 KEY1 约 2 s，且 NPU/DMA/主机链路连续空闲 ≥1 ms 时，复位 PHY（再拉一次 PHYRSTB）、网口 RX PLL（GPLL 的 RST 脚原来接 0）、NPU、DMA 和以太网前端；CPU、DDR、Linux 不动，忙时按键无效。
命令同 full3（`--mmu --linebuf --burst --dcache-bytes 4096 --icache-bytes 32768 --npu --top-param ETH_DIAG=0 BTB_LUTRAM=1 ICACHE_META_LUTRAM=1`，固件同 full3 的 rvmon）。0 error，布线第 94 轮 unrouted = 0。〔PDS〕

| 项目 | full4 | full3 |
|---|---|---|
| 时序总结 | All Constraints Met | All Constraints Met |
| 慢角 setup WNS（ns）cpu_clk | **+0.171** | +0.110 |
| rgmii_clk / ddrphy_sysclk | +0.915 / +0.393 | +0.366 / +0.133 |
| 最小 hold（慢角 / 快角）cpu_clk | +0.060 / +0.044 | +0.063 / +0.045 |
| 布局层 LUT | 91.592% | 91.548% |
| RAM 检查 `check_ram_linux.py` | PASS（D-Cache 仍在 LUT-RAM） | PASS |
| 位流 SHA256 | `548d602a3731d18dab91260ef0b5811d87d16f55ca35256f454d43e05a8fa99e` | `2aefff80…473a` |

仿真〔仿真〕：`tb/linux/soft_reset_key.script`（忙时长按无效；空闲时长按 → PHY 复位 + PLL 复位 + 主机链路状态清零，复位前后 ping 应答逐字节一致）、`npu_m2` PASS。PLL 的复位脚在仿真中是占位模块，只能靠 PDS 和实板验证。
实板〔口述，无原始记录〕：2026-10-31 用户上板实测成功（复位键可用）；此后演示一律使用 full4。
