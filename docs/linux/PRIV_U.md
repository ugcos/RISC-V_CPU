# U 模式（M+U 特权级）——A2 实现说明

参数：`cpu #(.PrivU(1))`，同时传给 `csr_file`，默认值 0。为 0 时 CSR 文件和 M-only 版本完全一样：`mstatus` 读出固定含 MPP=11，0x306 不存在，ECALL 固定报 cause 11。

## 为什么需要

NOMMU 的 Linux 内核运行在 M 模式，用户进程运行在 U 模式：
- `start_thread()` 设置 `status = SR_PIE`，也就是 MPP=0；
- `ret_from_exception` 和 `handle_exception` 用 `SR_MPP` 和 `CSR_SCRATCH` 区分用户态和内核态（`arch/riscv/kernel/entry.S`、`process.c`）。

## 架构状态

| 状态 | 实现 | 复位值 |
|---|---|---|
| 当前特权级 `priv_m_q` | 1 位，1 表示 M，0 表示 U | M |
| `mstatus.MPP` | 1 位存储。写 11 时保持 M，写其他值（U、不存在的 S、保留编码）一律变成 U，即 WARL | U（和 Spike 的复位值一致） |
| `mstatus.MPRV` | 可写，存储后**没有实际效果**（没有 PMP 或 MMU，不存在需要按特权级区分的访问检查）；MRET 返回 U 时清零 | 0 |
| `mstatus.TW` | 可写；为 1 时 U 模式执行 WFI 报非法指令 | 0 |
| `mcounteren`（0x306） | WARL，只有 CY、TM、IR 三位可写（和 Spike 一致），HPM 计数器始终只有 M 模式能访问 | 0 |
| `misa` | 置 U 位（加上 A 位后为 `0x40101101`） | — |

## 状态转换

| 事件 | 动作 |
|---|---|
| 陷入（异常或中断） | `MPP ← 当前特权级`，`特权级 ← M`；MPIE、MIE、mepc、mcause、mtval 照旧 |
| MRET（只能在 M 模式执行） | `特权级 ← MPP`，`MPP ← U`，`MIE ← MPIE`，`MPIE ← 1`；如果返回 U，`MPRV ← 0` |
| U 模式执行 MRET | 非法指令，cause 2，tval 为指令编码 |
| U 模式执行 ECALL | cause 8（M 模式下仍为 11） |
| U 模式执行 WFI | TW=0 时等同 NOP（立即完成）；TW=1 时报非法指令 |
| U 模式访问 CSR | 地址 `[9:8]≠00`（非用户 CSR）一律非法；计数器 CSR（0xC00–0xC1F、0xC80–0xC9F）按 `mcounteren` 对应位放行 |
| 中断使能 | `(MIE || 特权级==U) && (mie & mip)`，即 U 模式下 M 中断始终开启 |

## 流水线影响

特权级只在 WB 阶段的陷入或 MRET 时改变，而这两者都会冲刷流水线（`cpu.sv` 中 `trap_event || mret_event` 会置 `core_kill`），所以不会有推测执行的指令看到旧的特权级。CSR 合法性检查本来就在 WB 阶段做。**流水线结构没有改动。**

## 给启动程序的约定

内核在 M 模式下读的是 CLINT 的 mtime 寄存器，不读 time CSR。为了让用户态程序在需要时也能用 rdcycle、rdtime、rdinstret，引导程序跳转进内核之前应写 `mcounteren = 0x7`。这一条已补进 `BOOT_PROTOCOL.md`。

## 与 Spike 的已知差异

| 场景 | RTL | Spike | 处理 |
|---|---|---|---|
| EBREAK 的 mtval | 0 | 断点地址 | 原有 M 模式就是这样，规范两种都允许，A2 不改；不纳入逐条比对 |
| 比对脚本 | — | U 模式的提交记录特权级字段为 0 | `compare_iss.py --priv mu` 同时接受 0 和 3；默认的 M-only 比对仍只接受 3 |
