# S1 记录：S 模式（2026-10-28，仿真层级）

**结论：** `PrivS=1` 的 CPU 在 RTL 仿真中通过 S 模式定向测试、S 级中断测试和 19 项官方特权测试（rv32si/rv32mi），
全部与 Spike `--priv=msu` 逐条比对一致；`PrivS=0` 时 19 个既有配置的退休流、陷入、访存记录和结束时间与 `linux/nommu` 完全相同。
**只到 RTL 仿真层级**：没有综合、PDS 或上板；Sv32 地址转换（S2）尚未实现。设计说明见 `PRIV_S.md`。

## 输入

| 文件 | SHA256（前 16 位） |
|---|---|
| `rtl/core/csr_file.sv` | 56325c14884c1e28 |
| `rtl/core/cpu.sv` | 0d665cea7dc4dae3 |
| `rtl/core/decoder.sv` | c957a4064f0d6042 |
| `rtl/core/cpu_types_pkg.sv` | b9e3d5241331c586 |

工具：ModelSim 2020.4（Vendor 流程），Spike（`cpu/.tools/spike-install`，`--priv=msu`，DTB 模式即带 Sv32），riscv-tests d7e86f70。

## 结果

| 测试 | 配置 | 结果 | 证据（`build/runs/`） |
|---|---|---|---|
| `tb/isa/privs.S`（CSR 复位值与 WARL、MRET 进 S、委托与不委托的陷入、SRET 进 U、U/S 的 WFI/SRET/CSR/计数器规则、TSR/TVM、SFENCE.VMA） | `--atomic --privu --privs --iss --traps 17`，种子 1（stalls）、5（btb32_ras8, stalls）、9 | 3/3 PASS；每次 531 条退休、17 个陷入与 Spike 一致 | `rtl/T008/case-20261027T2109{35,40,45}*` |
| `tb/isa/privs_irq.S`（SSIP 受 SIE 门控、M 写 STIP、U 下 S 级中断总是使能、未委托 MEI 先于被关闭的 SSI、SSI 先于 STI；M 下不取委托中断） | `--irq --traps 13`，种子 1（stalls）、4（btb32_ras8） | 2/2 PASS，中断顺序 1,5,1,11,1,1,5 | `rtl/T008/case-20261027T2109{50,55}*` |
| 官方 rv32mi：csr、illegal、instret_overflow、lh/lw/sh/sw-misaligned、ma_addr、ma_fetch、mcsr、sbreak、scall、shamt、zicntr | 上游 `env/p` 测试主体 + V2 适配环境（`tb/isa/official_env_priv`），`--iss` | 14/14 PASS（Spike 逐条一致） | `rtl/T029/20261027T210744389714Z-137cb6b7` |
| 官方 rv32si：csr、ma_fetch、sbreak、scall、wfi | 同上 | 5/5 PASS | 同上 |
| 参数关闭（`PrivS=0`）对照 `linux/nommu` 716c6162 | 19 个既有配置（privu、privu_irq、amo_lrsc、amo_irq、6 个 control case、irq、early_memory、faults、csr_system、t079_load_branch、branch_pairs） | 19/19 逐行一致（V2_RETIRE/V2_TRAP/V2_MEM 与结束时间） | `linux/param-off-20261027T211004Z-715e43bc` |

不适用（写明原因，不计入通过）：
- `rv32mi/pmpaddr`：需要可写的 pmpaddr0；设计不实现 PMP（`MMU_DESIGN.md` §2.5）。
- `rv32mi/breakpoint`：需要 Sdtrig 触发器；设计不实现。
- `rv32si/dirty`：需要 Sv32 地址转换，S2 实现后运行。
- `tb/isa/privu.S` 在 `PrivS=1` 的核上：该测试按"只有 M/U"编写（MPP 写 01 期望读回 U、U 模式 WFI 可执行），与 S 模式存在时的规范行为不同；它在 `PrivS=0` 下由参数关闭对照覆盖。

## 过程中发现并修正的问题

1. 定向测试自身错误：TSR=1 时 S 处理程序无法用 SRET 返回 → 测试改为在 TSR/TVM 阶段暂不委托非法指令。
2. 比对环境：Spike 在 `--disable-dtb` 下没有 MMU（SFENCE.VMA 非法、satp 读 0）→ `--priv msu` 改用 DTB 配置，跳过启动 ROM 的提交记录。
3. 比对环境：`compare_iss.py` 不认识 Spike 的中断记录 → 增加程序自触发中断的比对；mvendorid/marchid/mimpid 的读出值属实现自定，只比对指令本身。
4. RTL 与 Spike 的合法差异，按 Spike 对齐（只在 `PrivS=1` 时生效）：mtvec/stvec 支持向量模式；EBREAK 的 tval 写断点地址。
5. 仍保留的合法差异：mstatus.FS 只读 0（Spike 在有 S 时可写），测试不写 FS。

## 尚未覆盖

- 综合、网表、PDS、实板：未做（S1 只改 CSR 和控制路径，时序影响在 S4 与 MMU 一起评估）。
- SFENCE.VMA 目前只排空写并冲刷取指；TLB 清空在 S2 加入。
- 外部中断（TB 注入）只做 RTL 自检，不做 Spike 逐条比对。
