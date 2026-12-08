# A 扩展（LR.W / SC.W / AMO*.W）——A1 实现说明

参数：`cpu #(.AtomicA(1))`，默认值 0。为 0 时 `decoder` 遇到 opcode 0x2F 仍报非法指令，不会产生 `KindAmo`；本文描述的所有逻辑都恒为假，仿真断言 "A logic active with AtomicA=0" 会检查这一点。

## 执行模型

| 方面 | 实现 | 位置 |
|---|---|---|
| 译码 | 0x2F，funct3=2，funct5 选 LR/SC/SWAP/ADD/XOR/AND/OR/MIN/MAX/MINU/MAXU；LR 要求 rs2=0，其余编码报非法 | `decoder.sv` |
| 串行化 | `KindAmo` 和 CSR、System 指令同级：单独发射、只能进入空流水线（`head_serial`），存活期间 `serial_live` 阻止后续发射，并且只走 lane 0 | `issue_pairing.sv`、`cpu.sv` |
| 地址 | EX 阶段和 Load/Store 一样计算 `rs1 + 0` | `cpu.sv` 的 EX case |
| 执行 | 只在**最老的 WB 槽位**执行：先发一次 LSU 读；读到的旧值写入 `result`/`raw_read`，并把 `b` 替换成要写回的值（`amo_value`）；再发一次 LSU 写。两次访问之间没有其他 CPU 访存 | `cpu.sv` 中的 `amo_*` |
| LR | 只读；退休时设置保留（valid 位加字地址） | `cpu.sv` |
| SC | 不做读阶段：地址非对齐时报 cause 6；没有保留或地址不匹配时直接完成，rd=1，**不访问总线**；保留有效时写入，rd=0 | `cpu.sv` |
| 保留的清除 | 任何 SC 退休、任何陷入、任何 MRET | `cpu.sv` 的 always_ff |
| 原子性 | 单 hart，AMO 执行期间流水线里没有其他指令（有断言 "AMO not alone"），中断只在流水线排空时注入（`cpu.sv` 的 `pipeline_empty && !l_busy`），所以读和写之间不会插入任何访问 | — |
| aq/rl | **rl**：带 rl 位（insn[25]）的 A 指令在第一次访存前，等 `d_drained_i`（接 `cache_frontend.drained_o`，表示 store buffer 为空且没有 posted write 在等应答）为 1；不经过 FENCE，所以不会让 I-Cache 失效。原因是 store buffer 会提前应答写入片上 RAM 的 store，并允许访问其他字的读越过它；`tb_amo_order` 实测，如果不等待，AMO.rl 的读会越过更早的写（Task A 修正，2026-10-27）。**aq**：不另外等待。AMO 执行期间流水线停发，非 RAM 访问要等 FIFO 清空，DDR 写本身是阻塞的 | `cpu.sv` 中的 `amo_order_wait`、`tb/linux/tb_amo_order.sv` |
| 异常 | LR 用 LSU 给出的 load 类原因（4/5）；AMO 读阶段的 4/5 转换成 6/7；写阶段本来就是 6/7；tval 是访问地址。出错时不写 rd，内存不变 | `cpu.sv` |
| 退休记录 | LR 记 rmask=F；AMO 记 rmask=F、wmask=F、wdata=写回值；SC 只在成功时记 wmask=F | `wb_retirement.sv` |
| misa | 置 A 位：`0x40001101` | `csr_file.sv` |

## 与参考模型（Spike）的已知差异

| 场景 | RTL | Spike | 处理 |
|---|---|---|---|
| 每执行 5000 步 | 保留不变 | `sim_t::step` 的 INTERLEAVE 会主动放弃保留 | 官方 `lrsc` 测试免做 ISS 比对，只靠测试自带的结果检查和测试平台的总线记分板；LR/SC 的逐条比对由 `tb/isa/amo_lrsc.S` 覆盖，全程少于 5000 步 |
| 没有保留时，SC 访问不可访问的地址 | rd=1，不访问总线 | 报 store 访问错误 | 规范对两种做法都允许；不纳入逐条比对测试 |

## 验收记录（Task A，2026-10-27）

- 提交 `6981a924`，标签 `linux-a1-rl-fix`；回退点 `linux-a1-accept`（`fde6de81`）、`linux-a2-accept`（`ab6ce6dd`）保留。
- 回归（仿真层级）：`AtomicA=0` 的 rv32ui/um、control owner、`csr_system.S`、`faults.S`；`AtomicA=1` 的 rv32ua、`amo_lrsc.S`、`amo_irq.S`、`privu.S`；`tb_amo_order` 无反压和 4 个随机反压种子；CoreMark RTL 短测 2,488,359 周期，架构流 SHA 不变。未跑 PDS。

### `d_drained_i` 接线状态

端口定义：`cpu.sv:49-51`，只在 `AtomicA=1` 时使用；带 rl 的 A 指令遇到未接线（X）的 `d_drained_i` 会触发仿真断言 `d_drained_i must be connected when AtomicA=1`（`cpu.sv:696`）。

| 实例 | 状态 | 将来启用 AtomicA 时的连接 |
|---|---|---|
| `rtl/soc/cpu_subsys.sv:43` | 已接 `cache_drained_o` | — |
| `rtl/interactive/interactive_top.sv:65` | 未接 | `.d_drained_i(cache_drained)`（`u_cache.drained_o`，第 95 行已有） |
| `rtl/platform/board_top_pg100.sv:39` | 未接 | `.d_drained_i(cache_drained)`（第 64 行已有） |
| `tb/interactive/interactive_top_p.sv:68` | 未接 | `.d_drained_i(cache_drained)`（第 98 行已有） |
| `tb/tb_cpu_cache.sv:71` | 未接 | `.d_drained_i(mem_drained)`（第 84 行已有） |
| `tb/core/tb_coremark.sv:27` | 未接 | 无 store buffer，接 `1'b1` |
| `tb/core/tb_cpu_cancel_boundary.sv:8` | 未接 | 无 store buffer，接 `1'b1` |
| `tb/core/tb_cpu.sv:64`、`tb/linux/tb_amo_order.sv:23` | 已接（`1'b1` / `drained`） | — |

（此前报告的"生产顶层 5 处未接线"不准确：实际是生产 RTL 2 处、测试平台 4 处。）

### aq 方向的已知限制

当前方案只处理 rl：带 aq 的 A 指令完成后不额外等待。store buffer 会提前应答写入片上 RAM 的 store，AMO 写阶段对片上 RAM 的写入可能在后续对**其他地址**的访问之后才真正写进存储器，所以**不保证 AMO 的写入先于后续不同地址的访问对外可见**。单 hart、片上 RAM 没有其他主设备时观察不到这一差别。**在 DMA 或 NPU 接入共享 RAM 之前必须重新评估**（可选做法：aq 或 AMO 写阶段完成后同样等待 `d_drained_i`）。
