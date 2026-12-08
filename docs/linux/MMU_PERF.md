# Sv32 Linux 访存性能：量化与行填充加速方案（2026-10-28）

## P1 实测（实板追踪 `board-mmu-csrfix1-trace/dump1`，HZ=250，全量 AXI 记录 112,783 周期）

| 项 | 数据 |
|---|---|
| CPU AXI 事务 | 全部 LEN=0 单拍；一次只有一笔 |
| 单拍读延迟（完成到完成，背靠背） | I 与 D 都是中位数 54 周期 |
| 一次 32 B 行填充（8 拍） | 首拍到末拍中位数 382–383 周期（I 82 行、D 38 行），加首拍约 430 周期 |
| 窗口内事务 | I 读 1287 拍、D 读 499 拍、D 写 262 拍（写中位数 33 周期） |
| 总线占用估计 | 1287×54 + 499×54 + 262×33 ≈ 105k / 113k 周期（约 93%） |
| I-cache 行 | 161 行全部不同、无重复填充：tick 路径的代码工作集每个 tick 都要重新取 |

**三大瓶颈**：(1) I 侧行填充约占 62% 周期；(2) D 侧读填充约占 24%；(3) 阻塞写约占 8%。
定时器 PC 采样（97% 在 tick/调度/SBI 路径）有偏差：pending 中断在开中断处（`finish_task_switch`）集中被采到，
不能当作 CPU 时间占比；上面的周期占比来自逐事务记录，才是时间依据。

## P2 静态核对

- 整条路径按 ICD 只支持单拍：`soc_cpu_axi_master` LEN=0、一次一笔；`soc_axi_fabric` LEN≠0 回 SLVERR；
  `soc_ddr_bridge` CPU 侧 LEN≠0 回 SLVERR，跨时钟域是四相请求/应答（每次往返约 54 周期的主要来源）。
- `soc_ddr_bridge` 的 DDR 侧是 256 位：**每个 CPU 单拍读都已经从 DDR 读回整条对齐 32 B 行**，只返回其中一个字。
- Linux SoC 中 CPU 是唯一的 DDR 主设备（`soc_ddr_arbiter` S0 未连接）。

## 方案比较

| 方案 | 改动范围 | 协议风险 | 预计收益 |
|---|---|---|---|
| A 原生 AXI INCR 突发 | Cache 填充请求、AXI 主口、fabric、桥、router 全链路 | 高：改已验证的单拍协议（RLAST/背压/错误/取消） | 行填充 ≈ 1 次往返 + 7 拍 |
| B 桥整行读取后逐字返回（突发接口） | 同 A 的 CPU 侧协议改动 + 桥 | 中高 | 同 A |
| **C 桥内单行读缓冲（推荐）** | 只改 `soc_ddr_bridge`：DDR 侧把 256 位整行送回 CPU 侧，CPU 侧保存 {行地址, 数据, 有效}；同一行的后续单拍读本地应答；写同一行时更新或失效；复位清除 | 低：CPU 侧仍是 LEN=0 单拍，Cache/主口/fabric 不变 | 行填充 ≈ 1 次往返（约 54）+ 7 次本地应答（每次几拍），预计约 3–4 倍（未实测，不预设） |

C 的前提：DDR 无其他主设备（已核对）。参数默认关闭；验证项：同行/跨行读、写后读（同行更新）、错误响应不进缓冲、
KEY0 复位、I/D 交替、页表遍历读、边界地址。仅在 P0（实板进入 Shell）通过后实施。

## P2 实现与仿真（分支 `linux/mmu-perf`，`soc_linux_top DDR_LINEBUF`，默认 0）

| 验证 | 层级 | 结果 |
|---|---|---|
| `tb_soc_axi_unit`（LineBuf=0，原测试 + 新增行填充段），种子 1/7/23 | RTL 仿真 | PASS，0 命中（默认路径不变） |
| `tb_soc_axi_unit_linebuf`（同测试，LineBuf=1；含错误响应、DDR 未就绪、越界、第二个 DDR 主设备、随机背压），种子 1/7/23 | RTL 仿真 | PASS，每次 1344–1346 次缓冲命中（96 行 × 14，说明写后失效生效） |
| 变异：去掉写失效 | RTL 仿真 | 被检出（`refill_rd` 读到旧数据） |
| SoC 级 rvmon D2 自检（`tb_soc_linux_m4_mmu` / `_linebuf`，DDR 模型） | RTL 仿真 | 都 PASS、校验和相同；行填充 325 → 87 周期，非缓存读 45 → 15，store 35 不变 |

板上 DDR 延迟与模型不同（板 453 / 仿真 325），实板数值待测。

## P2 实板对比（2026-10-28，同一内核 Image-hz100 31b73c56 / 同一 DTB；只换比特流）

| 项 | 修复版（无行缓冲，csrfix1-trace） | 行缓冲（linebuf1，sbit aac6ca4a） |
|---|---|---|
| rvmon 自检 line_fill_cycles | 453 | **103** |
| 非缓存读 / store 周期 | 62 / 35 | 19 / 35 |
| 到 `Run /init` | 59.9 s | **15.7 s** |
| 第一条 Shell 命令时的 uptime | 112.3 s | **28.5 s** |
| 全部命令结束时的 uptime | 138.3 s | **40.9 s** |
| 功能 | SHELL_OK，mmutest ALL PASS | SHELL_OK，mmutest ALL PASS，fork/ps/free/ls 正常 |

串口原文：`wt/linux-mmu/build/runs/linux/board-mmu-linebuf1/boot1/uart.raw`（SHA256 前缀 39CDB315F32B42EA）。
PDS：`linux-20261028T093153Z-mmu-linebuf1`，CPU 慢角 WNS +0.357 ns、hold +0.064 ns，RAM 检查 PASS，LUT 23,897 / FF 20,549 / DRM 13。

## 行缓冲窗口约束与 rvmon 别名自检修复（2026-10-28，RTL 仿真）

- `soc_ddr_bridge` 新参数 `LineBufLimit`：只有整行落在 [Base, LineBufLimit) 内的读才填充、才命中。
  `soc_linux_domain` 传入与 D-cache 相同的 `DdrCacheLimit`（新 localparam，等于可缓存窗口，不再借用"可执行"的含义）；
  窗口外（非缓存 DMA 区）的读一律到 DDR。参数非法（未对齐、≤Base、超出 DDR 窗口）时仿真时间 0 报错。
- `tb_soc_axi_unit(_linebuf)` 新定向段（桥级，无 D-cache）：窗口末行 7 次命中、窗口外首行 0 次命中、A/B/A 替换、
  窗口外 S0（模拟 NPU）写后 CPU 读到新值、窗口内 S0 写后 CPU 读到旧值（证明测试能看到缓冲，也说明窗口内必须只有 CPU 写）、
  CPU 写使其失效。两种 LineBuf 各 3 个种子 PASS；去掉窗口条件的变异被 `LB_EDGE_OUT` 与 `lb_out_after_s0` 检出。
- rvmon 别名探测：写 `DDR+2^k` 后读 `DDR` 之前先读另一行，避免读到桥里旧的 `DDR` 行。旧代码在注入 16 MiB 别名时
  探测漏判、随后的校验环节报 `D2 FAIL alias`（不会误判通过，但容量结论错）；新代码报 `CAP bytes=16777216 (aliases above)`。
  生产版 rvmon 原只余 1 字节空间，把很少打印的 `uncached=skipped(window<=256MiB)` 缩为 `uncached=skipped` 以容纳这次读取。
- `ddr_sparse_model` 新 plusarg `+ddr_alias_bits=N`（默认 0 不变）用于上述负向测试。
- 性能：SoC 仿真行填充仍为 87 周期；非缓存读（256 MiB 以上）因不再进缓冲回到 45 周期，这是预期的正确行为。

## P3 实板测量（2026-10-28，测量候选 `linux-20261028T114940Z-mmu-p3-measure`，sbit 4266ec35，提交 1dd559ca + 追踪）

PDS：CPU 慢角 WNS +0.123 ns、hold +0.062 / 快角 hold +0.046，无负余量；RAM INIT 0 不一致，DCache 仍为 LUT-RAM；
LUT 25,411 / FF 23,018 / DRM 56（含追踪环）。镜像 Image-hz100 31b73c56、DTB 837db135（无 initcall_debug），
包与命令清单：`wt/linux-mmu/build/runs/linux/board-mmu-p3/`。指标：`scripts/linux/trace_perf.py <dump>`。

| 项 | 实板 |
|---|---|
| rvmon 自检 | 容量 1 GiB 无别名（修正后的探测）；行填充 104、store 35、窗口外非缓存读 59 周期 |
| 到 `Run /init` / 第一条 Shell 命令时 uptime | 15.67 s / 27.8 s（两次启动一致） |
| `md5sum /bin/busybox`（约 975 KB） | 0.97 s ×2 |
| `dd` 1 MiB 到 tmpfs / `ls -lR /usr` | 0.88 s / 1.21 s |
| mmutest | ALL PASS |

| 追踪快照（各环自身时间窗内的比率） | 快照 1：内核解压 initramfs（`do_copy` 触发） | 快照 2：Shell 中 md5sum 循环（KEY0；63% 用户态指令） |
|---|---|---|
| CPI | 24.6 | 18.2 |
| AXI 总线忙 | 97% | 97% |
| I 侧填充（缺失 + 行缓冲命中）占时间 | 28% | 41% |
| D 侧读填充占时间 | 40% | 38% |
| 阻塞 store（约 33–34 周期/次）占时间 | 29% | 17% |
| I 行填充：次数 / 不同行 / 窗口内重取 | 88 / 88 / 0 | 124 / 124 / 0 |
| D 行填充：次数 / 不同行 / 窗口内重取 | 128 / 104 / 24 | 104 / 97 / 7 |
| 每次行填充 | 首拍 DDR 约 57–62 周期 + 7 次行缓冲命中各约 6 周期 ≈ 100–104 | 同左 |

结论（实板）：(1) 访存仍占满总线，CPU 主要在等存储器；(2) 每行填充中 7 次缓冲命中约 42 周期，约占填充时间 40%；
(3) 阻塞 store 占 17–29%；(4) 0.4–0.6 ms 窗口内 I 侧没有重取、D 侧重取 7–19%，缺失大多是新行（流式数据、首次执行的代码）。
UNKNOWN：整段启动/负载的 I/D 命中率（追踪窗口只有约 0.5 ms，看不到更长时间尺度的重用）；扩容后的命中率变化。
估算（不同环时间窗之比，未验证）：快照 2 中 I 缺失约 5 行/100 条指令，D 填充约占 load 的 15%。

## 突发读（T2–T4，2026-10-29，分支 `linux/mmu-burst`，`DDR_BURST`，默认 0；设计 `docs/linux/BURST_DESIGN.md`）

只有 RTL 仿真结果（DDR 是行为模型 `ddr_sparse_model` / `ddr_v5_model`），**不是实板数据**。

| 项（rvmon D2，`run_soc_linux.py --m4 --mmu`） | B0（`aa4cc1cc`） | 本分支，`DDR_BURST=0` | `DDR_BURST=1` |
|---|---|---|---|
| `line_fill_cycles`，`DDR_LINEBUF=0` | 325 | 325（结束时刻相同） | 58 |
| `line_fill_cycles`，`DDR_LINEBUF=1` | 87 | 87（结束时刻相同） | 58 |

- 总线单元测试探针（`tb_soc_axi_unit_burst_linebuf`，TB 随机背压）：一次整行突发从请求到第 8 拍 53–59 周期，拍间约 2 周期。
- `ddr_exec.S`（`run_cpu_ddr.py`，无背压）：12499 → 8917 周期；有背压的种子约 35000 → 17000。
- 实板值（P3：行填充 104〔文档〕）与仿真值不可直接比较：仿真 DDR 模型的首拍延迟与实板不同。B 的实板数据见 T5。
