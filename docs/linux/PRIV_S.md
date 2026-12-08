# S 模式（M+S+U 特权级）——S1 实现说明

参数：`cpu #(.PrivS(1))`（要求 `PrivU=1`），传给 `csr_file` 和 `decoder`；`MmuSv32` 在 S1 保持 0（satp 只能是 Bare）。
两个参数默认 0；为 0 时 CPU 的体系结构行为与 `linux/nommu` 完全相同（见文末"参数关闭"）。设计依据：`MMU_DESIGN.md` §2。

## 架构状态

| 状态 | 实现 | 复位值 |
|---|---|---|
| 当前特权级 `priv_q` | 2 位：3=M、1=S、0=U | M |
| `mstatus` | MPP 2 位（WARL：10→U）、MPRV、TW、TVM、TSR、SIE/SPIE/SPP、SUM/MXR、FS（可写：有 S 而无 F 时规范允许，与 Spike 一致；SD=FS==11）；VS/XS 只读 0 | MPP=U，其余 0 |
| `sstatus` | mstatus 的视图：SIE、SPIE、SPP、FS、SUM、MXR、SD | — |
| `medeleg` | 可写位与 Spike 一致：0–9、12、13、15、19（不含 11） | 0 |
| `mideleg` | SSIP、STIP、SEIP | 0 |
| `mie` | MSIE/MTIE/MEIE + SSIE/STIE/SEIE（`0xaaa`） | 0 |
| `mip` | MSIP/MTIP/MEIP 由硬件驱动；SSIP/STIP/SEIP 由 M 软件写 | 0 |
| `sie`/`sip` | `mie`/`mip` 与 `mideleg` 相与的视图；`sip` 只能写 SSIP（且仅在已委托时） | — |
| `stvec`、`mtvec` | 直接模式和向量模式（MODE 位 0 可写，位 1 为 0）；向量模式下中断入口为 基址+4×原因码，与 Spike 一致 | 0（mtvec 为 TrapEntry） |
| `sepc` | 低 2 位清零（无 C 扩展） | 0 |
| `sscratch`、`scause`、`stval` | 普通寄存器（scause 与 mcause 同样按合法原因码 WARL） | 0 |
| `scounteren` | CY/TM/IR 三位 | 0 |
| `satp` | ASID（9 位）和 PPN 总是保存；MODE 只有 `MmuSv32=1` 时才能写成 Sv32 | 0 |
| `misa` | 增加 S 位：`0x40141101` | — |

## 陷入、返回和中断

| 事件 | 动作 |
|---|---|
| 异常或中断，当前级 ≤ S 且对应 `medeleg`/`mideleg` 位为 1 | 进 S：`sepc/scause/stval`，`SPP←当前级`，`SPIE←SIE`，`SIE←0`，PC←stvec |
| 其他 | 进 M：`mepc/mcause/mtval`，`MPP←当前级`（2 位），`MPIE←MIE`，`MIE←0`，PC←mtvec |
| ECALL | U→cause 8，S→cause 9，M→cause 11 |
| MRET | 只能在 M；`特权级←MPP`，`MPP←U`；返回级不是 M 时 `MPRV←0` |
| SRET | U 非法；S 且 `TSR=1` 非法；`特权级←SPP`，`SPP←U`，`SIE←SPIE`，`SPIE←1`，`MPRV←0` |
| SFENCE.VMA | U 非法；S 且 `TVM=1` 非法；否则在 WB 串行执行：第一拍冲刷取指并从 pc+4 重取（与 FENCE.I 相同的路径，但不维护 I-cache、不清分支预测器），等更早的写全部排空（`d_drained_i`）后完成。S2 在这里加 TLB 清空 |
| WFI | `TW=1` 时在 M 以外非法；有 S 模式时 U 模式执行 WFI 一律非法（与 Spike `wfi.h` 一致）；否则立即完成 |
| CSR 访问 | `csr[9:8] > 当前级` 非法；只读 CSR 写入非法；S 模式在 `TVM=1` 时访问 satp 非法；计数器：S 需要 mcounteren 位，U 还需要 scounteren 位 |
| 中断选择 | M 级集合（未委托）在 `当前级<M 或 MIE=1` 时使能；S 级集合（已委托）在 `当前级=U，或 当前级=S 且 SIE=1` 时使能；M 级集合优先；同级内 MEI>MSI>MTI>SEI>SSI>STI |

特权级只在退休点的陷入、MRET、SRET 处改变，三者都冲刷流水线，因此投机执行的指令不会看到旧的特权级。

## 与 Spike 的已知差异

| 场景 | RTL | Spike | 处理 |
|---|---|---|---|
| EBREAK 的 tval | PrivS=1 时写断点地址（与 Spike 一致）；PrivS=0 时仍为 0 | 断点地址 | 规范两者都允许 |
| 比对配置 | — | `--priv=msu` 时必须用 DTB 配置 Spike 才有 Sv32（`--disable-dtb` 会让 Spike 没有 MMU，SFENCE.VMA 非法、satp 读 0） | `compare_iss.py --priv msu` 不加 `--disable-dtb`，并跳过 0x8000_0000 以下的启动 ROM 提交记录 |

## 验证（S1）

见 `MMU_S1_RECORD.md`。
