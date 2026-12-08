# Sv32 MMU 与 S 模式设计（D 阶段，待评审；评审通过前不写 RTL）

分支 `linux/mmu`（从 `linux/nommu` 716c6162 分出）。本文只做设计和验证规划，不改 RTL。

证据标记：**[源码]** 本分支源码直接核对；**[测试]** 已有测试或本轮 S0 运行证实；**[规范]** RISC-V 特权规范（20211203 / 1.12 及以后）推出的要求；
**[待验]** 需要构建、仿真或实板确认。S0 软件验证结果见 `docs/linux/MMU_S0_RECORD.md`。

## 1. 现状（硬件起点）

| 项 | 现状 | 标记 |
|---|---|---|
| 特权级 | 只有 M/U（`PrivU`）；`priv_m_q` 1 位；`mstatus.MPP` 1 位，写 S 变成 U；MPRV 只存储不生效；TW 生效 | [源码] `rtl/core/csr_file.sv:1-23,95-120` |
| CSR | 无 S 模式 CSR、medeleg/mideleg、satp、PMP；misa 只读 `0x40001100\|A\|U`；mip 忽略写入；mtvec 只支持直接模式；mepc 低 2 位清零 | [源码] `csr_file.sv:47-100` |
| 中断 | MSI/MTI/MEI，`irq_o=(MIE\|\|in_u)&&\|(mie&mip)`；流水线排空后才进陷入 | [源码] `csr_file.sv:29-32`，`cpu.sv:531-532` |
| 系统指令 | `system_op` 3 位，已用 0-5（ECALL/EBREAK/MRET/FENCE/FENCE.I/WFI），6、7 空闲；SRET、SFENCE.VMA 不识别（按非法指令） | [源码] `decoder.sv:108-123`，`cpu_types_pkg.sv:8-13` |
| 取指错误 | 每字 1 位，进入流水线后固定为 cause 1 | [源码] `fetch_unit.sv:28,81,89`，`cpu.sv:588` |
| Load/Store | LSU 一次 1 笔；先查不对齐（cause 4/6），访问错误来自响应（cause 5/7）；EX 级可直接用 `a+imm` 当拍发请求（`EarlyMemory`）；store 受 `authorized` 约束，已接受的 store 不会被 kill | [源码] `lsu.sv:28-35,103`，`cpu.sv:313-339` |
| 精确异常 | 退休前缀 + 部分退休（`partial_fault`）已覆盖双发射第二槽故障；陷入在退休点发生 | [源码] `cpu.sv:347-355,528-535` |
| 串行指令 | CSR/System/AMO 在流水线中时停取指（`stop_fetch`）；但取指队列里已有的年轻指令不会被冲刷；只有 FENCE.I（`fence_start`）、陷入、分支错误会冲刷 | [源码] `cpu.sv:535-569` |
| 非法指令 tval | 写指令编码 | [源码] `cpu.sv:493,504` |
| I-cache | 16 KiB、2 路、32 B 行 → 256 组，组索引是地址 [12:5]，**bit 12 超出 4 KiB 页内偏移** | [源码] `pipelined_icache.sv:40-42,76-77`，`cpu_subsys.sv:66` |
| D-cache | 2 KiB、2 路 → 32 组，索引 [9:5]，在页内；DDR 窗口写入是阻塞写穿，store buffer 只用于本地 RAM | [源码] `native_cache.sv:48-50`，`cache_frontend_native.sv:8-12` |
| 内存与外设 | 本地 RAM 0x8000_0000 32 KiB（rvmon）；DDR 0xC000_0000，可执行/可缓存 256 MiB；CLINT 0x4001_0000；UART 0x4000_2000（无中断）；没有 PLIC | [源码] `soc_linux_domain.sv:1-12`，`cpu_subsys.sv:83-85` |
| 路由 | I 侧一次 1 笔、从第一次读起保持授权直到 64 位响应被取走；I/D 都等待时轮流 | [源码] `cpu_mem_router.sv:1-10` |

## 2. S 模式与特权控制

### 2.1 需要新增或修改的 CSR（参数 `PrivS=1` 时生效）

| CSR | 实现 | 说明 | 标记 |
|---|---|---|---|
| 当前特权级 | 2 位编码 M/S/U | 替代 `priv_m_q` | [规范] |
| mstatus | MPP 2 位（WARL：10 变为 U）、SPP、SIE、SPIE、SUM、MXR、MPRV（生效）、TVM、TSR、TW；UXL/SXL 在 RV32 不存在；FS/VS/XS 只读 0 | Linux 用 SUM 访问用户内存，OpenSBI 用 MPRV 读取被陷入的指令和模拟不对齐访问 | [规范] |
| mstatush (0x310) | 保持只读 0（MBE/SBE=0） | 已存在 | [源码] |
| medeleg (0x302) | 可写位：0-9、12、13、15；不允许委托 cause 11（M 模式 ECALL）| OpenSBI 委托缺页、用户 ECALL、断点、取指不对齐 | [规范] |
| mideleg (0x303) | 可写位：SSIP(1)、STIP(5)、SEIP(9) | | [规范] |
| mip/mie | 增加 SSIP/STIP/SEIP 位；mip.SSIP/STIP/SEIP 由 M 模式软件可写（OpenSBI 用写 STIP 注入定时中断）；MSIP/MTIP/MEIP 仍由硬件驱动 | 当前 mip 不可写 | [源码]+[规范] |
| misa | 增加 S 位（bit 18），只读 | | [规范] |
| sstatus/sie/sip | mstatus/mie/mip 的受限视图 | sip 只有 SSIP 可由 S 写 | [规范] |
| stvec、sepc、scause、stval、sscratch | 新寄存器；stvec 只支持直接模式（与 mtvec 一致）；sepc 低 2 位清零（无 C） | | [规范] |
| scounteren (0x106) | CY/TM/IR 三位可写，与 mcounteren 一致 | U 模式读计数器同时受 mcounteren 和 scounteren 控制 | [规范] |
| satp (0x180) | MODE 1 位 + ASID 9 位 + PPN 22 位（ASID 只保存，见 §8 第 8 条） | TVM=1 时 S 模式访问为非法指令 | [规范] |
| menvcfg/senvcfg | 不实现（访问为非法指令） | OpenSBI 用可捕获陷入的方式探测 menvcfg 等 CSR；Linux 只在有 Zicbom/Svpbmt 等扩展时使用 | [源码 `sbi_hart.c` 特性探测]；[待验：Spike 与 RTL 上 OpenSBI 启动] |
| PMP | 见 §2.5 | | |
| mtval/stval | 缺页时写故障虚拟地址；非法指令写指令编码（与现有一致） | | [规范] |

CSR 地址的特权检查改为通用规则：`csr[9:8] > 当前特权级` 为非法；只读 CSR 写入为非法；U 模式访问计数器要求 mcounteren 位为 1，
S 模式下还要 scounteren 位为 1（仅 U 级访问）。

### 2.2 陷入与返回

- 陷入目标：异常 cause c 且 `medeleg[c]=1` 且当前特权级 ≤ S → 进 S；否则进 M。中断同理用 mideleg。
- 进 S：`sepc←pc`，`scause`，`stval`，`SPP←当前级(S/U)`，`SPIE←SIE`，`SIE←0`，特权级←S，PC←stvec。
- 进 M：现有路径，`MPP` 改为 2 位。
- ECALL：U→cause 8，S→cause 9，M→cause 11。
- SRET：S 或 M 可执行；`TSR=1` 且在 S 时为非法指令；U 模式为非法；`特权级←SPP`，`SIE←SPIE`，`SPIE←1`，`SPP←U`；返回 U 时 `MPRV←0`。
- MRET：返回 S 或 U 时 `MPRV←0`（规范 1.12）。
- 实现位置：沿用 `trap_event` 和 `mret_event` 的退休点串行化；`trap_vector`/`exception_pc` 改为按目标特权级选择 mtvec/stvec 和 mepc/sepc。

### 2.3 中断

- 全局使能：M 级中断在 `priv<M || MIE` 时可被接受；S 级（已委托）中断在 `priv<S || (priv==S && SIE)` 时可被接受；
  未委托的 S 级中断（如 STIP 未被委托）按 M 级处理。
- 优先级（规范）：MEI > MSI > MTI > SEI > SSI > STI。
- 进入方式不变：仍等流水线排空后在退休边界进入（`cpu.sv:531`）。新增要求：**取指侧页表遍历正在进行时**不得把它的响应交给已被陷入冲刷的取指（§3.10）。
- 外部中断：没有 PLIC，SEIP 只能由 M 软件写入，Linux 不使用；UART 继续轮询。

### 2.4 计数器与 time

- `time`/`timeh`（0xC01/0xC81）已由 CLINT mtime 驱动 [源码 `cpu_subsys.sv:44`]。S 和 U 访问由 mcounteren.TM（及 scounteren.TM）控制，OpenSBI 设置 mcounteren；Linux 在 S0 中正常读 time [测试 S0]。
- 不实现 Sstc：定时器走 SBI TIME 扩展，由 OpenSBI 写 CLINT mtimecmp，在 MTI 中把 STIP 置位交给 S。

### 2.5 PMP

建议**不实现 PMP（0 个条目）**，pmpcfg/pmpaddr 访问为非法指令（与 Spike `--pmpregions=0` 一致，便于差分）。依据：
- OpenSBI 1.8.1 探测到 0 个 PMP 后跳过全部 PMP 配置，启动正常 [源码 `sbi_hart.c:586-594`，`sbi_hart_pmp.c:296-330`；测试 S0 PMP=0]。
- OpenSBI 自身区域靠设备树 `reserved-memory` 保护，与 PMP 无关 [源码 `fdt_fixup.c:263-315`；测试 S0]。没有 PMP 时 S 模式软件在物理上
  仍能写 OpenSBI 区域，只是 Linux 不会去用；这是可接受的隔离降级（单一可信软件栈）。
- PMP 检查会落在每次取指和访存的路径上，对已经很紧的时序不利。
- 代价：`rv32mi-p-pmpaddr` 要求 pmpaddr0 可写，零 PMP 时**不适用**，必须在测试报告里单列，不能算通过。

### 2.6 交给 OpenSBI、不放进 CPU 的功能

定时器（SBI TIME）、IPI 和远程 fence（单核时为本地操作）、关机/复位（SRST）、调试控制台（DBCN）、不对齐 load/store 的模拟
（OpenSBI 借 MPRV 读写，或 Linux 通过 FWFT 申请委托后自己模拟）。CPU 不做 Sstc、Svadu、Svpbmt、Svnapot、PLIC、硬件不对齐访问。

## 3. Sv32 地址转换

### 3.1 何时转换

- 取指：`satp.MODE=1` 且特权级 < M。
- 数据：有效特权级 = `MPRV ? MPP : 当前级`；有效特权级 < M 且 `satp.MODE=1` 时转换。MPRV 不影响取指。
- 页表遍历本身的访问是物理地址访问，按 S 级的 PMA 规则检查（§3.4）。

### 3.2 TLB 组织（建议值，评审可改）

| 项 | 建议 | 理由 |
|---|---|---|
| ITLB | 4 项全相联 + 1 项"当前取指页"寄存器 | 取指地址每 8 B 递增，大部分周期命中寄存器页，不走比较器 |
| DTLB | 8 项全相联 | LSU 一次一笔 |
| 项内容 | VPN[19:0]、PPN[21:0]、是否 4 MiB 超页、R/W/X/U/A/D、有效位 | 不存 ASID（写 satp 即清空 TLB）；G 位忽略（SFENCE 时一律清除，满足规范） |
| 替换 | 轮转 | 简单、时序友好 |
| 刷新 | SFENCE.VMA 一律清空两个 TLB（rs1/rs2 的细分是允许的优化，不是必须） | 规范允许过度刷新 |

### 3.3 页表遍历（Sv32）

1. `a = satp.PPN×4096`，`i = 1`。
2. 读 `pte = M[a + VPN[i]×4]`（物理访问，32 位）。读错误 → 访问错误（取指 cause 1、load 5、store/AMO 7）。
3. `V=0` 或 (`R=0` 且 `W=1`) → 缺页。
4. 若 `R=1` 或 `X=1` → 叶子，转第 6 步；否则 `i=i-1`，`i<0` → 缺页；`a = pte.PPN×4096`，回第 2 步。
5. （第 4 步的非叶子 PTE 若 A、D、U 不为 0：规范保留，按缺页处理以便早发现软件错误；Linux 不会产生这种 PTE；Spike 也按缺页处理 [源码 `spike riscv/mmu.cc:621-622`]。）
6. 叶子权限检查（§3.4）失败 → 缺页。
7. `i=1` 且 `pte.PPN[9:0]≠0` → 超页未对齐，缺页。
8. Svade：`A=0`，或 store/AMO 且 `D=0` → 缺页（不回写 PTE）。
9. 填 TLB，生成物理地址。

遍历器**只读**；只能访问 DDR 窗口 `[0xC000_0000, +DdrExecBytes)`。satp 或 PTE 指向其他地址（本地 RAM、MMIO、空洞）时直接报访问错误，
**不发出任何总线读**，以免投机遍历读 UART 接收 FIFO 等有副作用的寄存器。[规范：页表访问须满足 PMA；本地选择是更严格的实现约束]

### 3.4 权限检查

| 条件 | 结果 |
|---|---|
| 取指且 `X=0` | 取指缺页（12） |
| load 且 `R=0`，且不是 (`MXR=1` 且 `X=1`) | load 缺页（13） |
| store/AMO/SC 且 `W=0` | store 缺页（15） |
| U 模式访问 `U=0` 的页 | 缺页 |
| S 模式取指 `U=1` 的页 | 取指缺页（无论 SUM） |
| S 模式 load/store `U=1` 的页且 `SUM=0` | 缺页 |
| LR.W | 按 load 检查，缺页报 13 |
| SC.W、AMO | 按 store 检查（也需要 R=1，规范要求 AMO 需读写权限），缺页报 15 |

### 3.5 A/D 位：Svade

- 方案：硬件不更新 A/D，缺位即缺页，由 Linux 的缺页处理设置后重试。
- Linux 支持情况：设备树同时列出 svade 与 svadu 时 Linux 只用 Svade [源码 Linux `arch/riscv/kernel/cpufeature.c:267-273`]；
  设备树只列 svade 时 Linux 不会请求打开 ADUE。riscv-tests 的 `env/v` 也按"缺位即缺页"处理 [源码 `riscv-tests/env/v/vm.c:166-170`]。
- 硬件更新方案（Svadu）需要遍历器写回 PTE（读-改-写，且要与 store 顺序和 AMO 原子性一致），代价和风险都明显更高，不采用。
- QEMU 用 `svade=true,svadu=false` 运行 Linux 验证该路径 [测试：见 S0 记录]。

### 3.6 缺页的精确性

- 页错误与现有访问错误走同一条"带故障标记前进到退休点"的路径：取指故障随指令字进入流水线；数据故障由 LSU 返回 `fault/cause/tval`。
- **数据侧必须在请求发往 cache/后端之前判定**，因此缺页的 load/store/AMO 不会产生任何总线访问，store/MMIO 副作用为零。
- `fetch_error` 扩展为 2 位原因（无错/访问错误/缺页）或直接携带 cause；tval 为故障指令的虚拟地址。
- 被冲刷（分支错误、陷入、kill）的指令即使带缺页标记也不陷入；投机路径上的 TLB 缺失可以触发遍历，但遍历结果只填 TLB，不产生副作用。

### 3.7 取指侧插入点

- 现状：取指请求地址 `req_addr_o` 送入 I-cache，I-cache 在下一拍用寄存后的地址查组和比较标签 [源码 `pipelined_icache.sv:76-80`]。
- 方案：ITLB 在请求进入 I-cache 的同一拍查找；I-cache 用**虚地址**索引（[12:5]），用**物理地址**比较标签。
- 标签宽度：因为索引用到了 VA bit 12，标签必须存 **PA[31:12]**（比现在多 1 位），否则两个只在 PA bit 12 上不同的物理页会在同一组里误命中。
  同一物理行可能因 VA bit 12 不同而在两组各有一份副本；I-cache 只读，副本只影响容量，`FENCE.I` 全部失效即可保证一致。
- ITLB 缺失：停止取指，启动遍历；遍历完成后重新发请求。取指包 8 B 对齐，不会跨页 [源码：取指为 64 位]。

### 3.8 数据侧插入点

- 现状：EX 级可以把 `a+imm` 当拍作为 LSU 的请求地址（`direct_request`），直接进入 cache 分类和 RAM 地址路径 [源码 `cpu.sv:331-334`，`lsu.sv:33-36`]。
  再串一个 TLB 比较器在 100 MHz、现有 WNS +0.113 ns 下基本不可能收敛。
- 方案：转换生效时（`satp.MODE=1` 且有效特权级<M），LSU 增加一拍转换：请求先进 `Translate` 状态，查 DTLB，命中后下一拍按物理地址发请求；
  未转换时保持原路径（M 模式和 OpenSBI 不受影响）。代价：Linux 下每个 load/store 多 1 拍。
- D-cache 是物理地址索引和标签，不需要改动。

### 3.9 satp、SFENCE.VMA、FENCE.I

- SFENCE.VMA：在退休点串行执行；先等更早的写全部完成（复用 FenceDrainOnly 的 `d_drained` 条件），再清空 ITLB/DTLB 和"当前取指页"寄存器，
  然后冲刷取指并从 pc+4 重新取指（复用 `fence_start` 的冲刷路径）。U 模式执行、或 S 模式且 `TVM=1` → 非法指令。
- 写 satp、写 mstatus（MPRV/SUM/MXR/MPP 变化）、SRET/MRET：执行后冲刷取指（现状只有 FENCE.I 和陷入会冲刷，取指队列里可能已有按旧特权级/旧映射取到的指令）。
- 写 satp 本身不清 TLB（规范如此，软件随后执行 SFENCE.VMA），但必须冲刷取指。
- FENCE.I 语义不变（I-cache 全失效）。Linux 在修改代码后执行 FENCE.I（经 SBI 或本地），与 TLB 无关。

### 3.10 与双发射、投机和在途事务的交互

| 场景 | 规则 |
|---|---|
| 双发射第二槽缺页，第一槽是 store | 第一槽正常退休（store 只执行一次），第二槽在退休点陷入；复用 `partial_fault` |
| 投机 load 缺页后被 kill | 不陷入；遍历结果只进 TLB |
| 取指遍历进行中发生陷入/重定向 | 遍历要么完成后丢弃结果（只填 TLB），要么在边界处取消；不能把旧遍历的结果交给新的取指流 |
| 中断 | 仍在流水线排空后进入；排空条件增加"遍历器空闲或其结果可丢弃" |
| SFENCE.VMA 时遍历器正在填 TLB | SFENCE 等遍历器空闲后再清空，避免旧结果在清空后写入 |
| AMO/LR/SC | 先完成转换和权限检查，再进入现有 AMO 序列 |

## 4. 页表遍历器访问内存的两种方案（待评审决定）

| 维度 | A：复用 D-cache/LSU 的 D 端口 | B：在 `cpu_mem_router` 上新增一个物理请求方 |
|---|---|---|
| 接入点 | 在 CPU 的 D 请求口前加仲裁（LSU 与遍历器），遍历器用保留的 owner 号 | 遍历器直接接 router，成为 I、D 之外的第三个请求方，走 AXI 读 DDR |
| 一致性 | 读经过 D-cache：命中时拿到 cache 中的数据；DDR 窗口写穿，cache 与 DDR 一致 | 绕过 D-cache 直接读 DDR：DDR 窗口写穿且阻塞，PTE store 一旦被确认，DDR 就是最新值；SFENCE.VMA 先等写排空，因此一致 |
| 延迟 | 命中约 2-3 拍/级；缺失走现有 line fill（实测 453 拍/行，D3 记录） | 每级一次非缓存读，实测非缓存 load 约 62 拍；一次 TLB 缺失约 2×62 拍 |
| 与 LSU 的冲突 | 遍历器和 LSU 抢同一个单笔端口；DTLB 缺失时 LSU 自己在等，不冲突；ITLB 缺失时可能与 LSU 在途请求冲突，需仲裁并保证 LSU 请求先完成 | 不占 D 端口；但 router 现在只按 I/D 两方轮流，并且 I 侧"授权保持到响应被取走"，需要改仲裁和 `router_idle` 定义 |
| 死锁风险 | ITLB 遍历等 D 端口，D 端口上的请求不依赖取指，**可证明无环**；但 3 位 owner 的 8 个值全部由 `owner_pool` 动态分配给指令 [源码 `owner_pool.sv:1-25`]，没有空闲号，需要给 D 端口加 1 位"遍历器"边带（或把 owner 扩到 4 位，牵动 cache_frontend、store buffer、AXI ID） | I 侧授权保持期间遍历器必须等；I 侧请求本身可能在等 ITLB 遍历 → **需要设计为遍历器优先于新的 I 请求，否则可能形成环** |
| 改动范围 | CPU 内部 + cache_frontend 的 owner 处理；router 不变 | router（已按 C0/C1 评审）要改，`router_idle`、AXI ID 路由、断言要重新评审 |
| 时序 | D 端口前多一级仲裁，可能碰 D 侧关键路径 | 不碰 CPU 内部 D 路径；router 侧多一路 |
| 资源 | 少 | 多一套请求/响应通道 |
| 取消/冲刷 | 遍历请求不可被 kill（像已接受的 load 一样等响应后丢弃） | 同左 |
| FENCE.I / Drain→Maintain | 遍历器的在途读要计入 cache 的排空条件 | 遍历器的在途读要计入 `router_idle` |

建议：**A**。理由是不改已评审的 router，死锁论证更简单，TLB 缺失延迟低一个数量级。需要评审确认的点：owner 号分配、D 端口仲裁位置、ITLB 遍历与 LSU 在途请求的先后规则。
以上为分析结论，最终方案由评审决定。

## 5. 启动与内存布局

### 5.1 QEMU（S0，软件可行性，已通过）

QEMU virt：RAM 0x8000_0000，256 MiB。OpenSBI 在 0x8000_0000（保留 0x8000_0000–0x8004_FFFF）；内核在 0x8040_0000；
OpenSBI 把 QEMU 生成的 DTB 复制到 0x8220_0000 交给内核；Linux 的 System RAM 从内核起点 0x8040_0000 开始（内核以下 4 MiB 不归 Linux），
可用约 249 MiB [测试 S0 `/proc/iomem`、dmesg]。

### 5.2 真实 SoC（布局已在 QEMU 同布局中验证；实板 2026-10-28 OpenSBI 与内核已运行，随后出现确定性崩溃，定位中，见 MMU_TRACE.md；SoC RTL 仿真未跑到内核）

| 对象 | 地址 | 约束与依据 |
|---|---|---|
| Linux Image | **0xC000_0000**（DDR 起点） | 内核物理地址须按 4 MiB 对齐 [源码 Linux `mm/init.c:1163`]。RV32 的 `PAGE_OFFSET` 固定为 0xC000_0000 [源码 `asm/page.h:38`]，内核放在 DDR 起点时线性映射 VA==PA。**不能放在 0xC040_0000**：那时 VA 0xFFFF_F000 对应 PA 0x1_003F_F000，`setup_bootmem()` 中 `__va_to_pa_nodebug(-PAGE_SIZE)` 在 32 位 `phys_addr_t` 上溢出成 0x003F_F000，`memblock_reserve()` 把全部内存保留掉，`paging_init` 中分配页表页得到 PA 0 → store 访问错误 [源码 `mm/init.c` setup_bootmem；旧布局在 QEMU 中复现了同一 epc/badaddr] |
| OpenSBI fw_jump | **0xCFC0_0000**（256 MiB 可执行窗口的最后 4 MiB；`FW_TEXT_START=0xCFC00000 FW_JUMP_ADDR=0xC0000000 FW_JUMP_FDT_ADDR=0xCF000000`） | OpenSBI 把自身区域写进 reserved-memory（`mmode_resv0/1`），Linux 不使用 [测试 QEMU 同布局] |
| DTB | rvmon 装入 0xC800_0000（任意不重叠位置），fw_jump 复制到 **0xCF00_0000** 再交给内核 | `FW_JUMP_FDT_ADDR` 覆盖 generic 平台的 `FW_JUMP_FDT_OFFSET` [源码 `fw_jump.S:46-56`] |
| 内存描述 | `memory@c0000000`，256 MiB（板级与仿真 DTB 相同） | 与 NOMMU 版一致；Linux 可用约 252 MiB [测试 QEMU 同布局：Memory 252948K/262144K] |
| rvmon | 本地 RAM 0x8000_0000；加载并校验 fw_jump.bin、Image、DTB，在 M 模式跳 0xCFC0_0000，a0=0、a1=DTB | 固件不改；`rvmon_script.py --sbi --saddr 0xCFC00000`；板上 `rvload.ps1` 需要支持第三个文件 |
| 同布局软件验证 | `linux/scripts/qemu_mmu_layout_c0.sh` | QEMU 内存描述为 0xC000_0000 起 256 MiB，载入同一 OpenSBI 与 Image：启动到 shell，`mmutest` 全部通过 |

### 5.3 OpenSBI / PMP 结论

- OpenSBI 1.8.1 generic + fw_jump 适合本 SoC：入口、DTB 复制、保留区都由 `FW_TEXT_START` 决定，只需把它设为 0xC000_0000 [源码 + 测试 S0]。
- 需要的平台设备：`riscv,clint0`（OpenSBI 的 aclint-mswi/mtimer 驱动支持）、`ns16550a`（uart8250 驱动）。SoC 的 CLINT/UART 寄存器布局与
  NOMMU 版 Linux 已用的一致；OpenSBI 驱动对 `reg-shift=2`、`reg-io-width=4` 的支持在 S3 用真实 DTS 在 QEMU 或仿真中确认 [待验]。
- 没有 PLIC 时 OpenSBI 不需要外部中断控制器；Linux 的 UART 继续轮询。
- PMP：建议 0 个，见 §2.5。

## 6. 验证矩阵

| 层级 | 内容 | 通过标准 |
|---|---|---|
| QEMU（S0，已通过） | OpenSBI + Linux + musl 用户态，CPU 只开计划中的扩展，PMP=0 与 16 各一次 | `mmutest` 9/9 PASS；只证明软件栈可行 [测试 S0] |
| CSR/特权（S1） | 每个新 CSR 的 WARL、读写权限、委托、SRET/MRET 返回、TSR/TVM/TW、MPRV、中断优先级与使能；`rv32si-p-*` 6 项全部；`rv32mi-p-*` 16 项中 14 项须通过，`pmpaddr` 在零 PMP 下不适用（§2.5），`breakpoint` 取决于是否把 tselect 做成"写 0 读回非 0"的硬连线（测试据此跳过，见 riscv-tests `breakpoint.S:32-35`），二者都单列说明 | 定向测试 + riscv-tests + Spike 差分（`--priv=msu`，isa 含 svade，`--pmpregions=0`，触发器配置与硬件一致） |
| Sv32（S2） | `rv32ui-v`、`rv32ua-v`、`rv32um-v`（需仿真用大 RAM 或把 `env/v` 的 DRAM_BASE 改为 0xC000_0000 重编，`env/v` 需约 0.5 MiB 物理页）；§3.3-3.10 每条规则一个定向用例 | 全部通过；Spike 差分一致 |
| 定向用例清单 | 超页未对齐；非叶 PTE 在最后一级；W=1 R=0；U/SUM；S 执行 U 页；MXR；A=0 / D=0（load、store、AMO、LR、SC 的 cause）；PTE 或 satp 指向非 DDR 时报访问错误且总线上没有读；Bare/Sv32 切换；SFENCE.VMA 各种 rs1/rs2；U 执行 SFENCE、TVM、TSR；MPRV+MPP=S/U；双发射第二槽缺页且第一槽是 store；投机缺页被 kill；页末指令取指；ITLB 缺失与 LSU 在途请求同时发生；PTE store→SFENCE→取指；写 satp 后立即取指；遍历中到达中断；STIP 注入与委托 | |
| 参数关闭 | `PrivS=0, MmuSv32=0` | 现有回归和 Linux NOMMU 短仿真的退休流 SHA、周期数完全相同 |
| 系统仿真（S3） | soc_linux_top + MMU，稀疏 DDR 模型，跑 OpenSBI + 内核 | 到 `Run /init`，或与 QEMU 日志在同一阶段一致 |
| PDS（S4） | 100 MHz | CPU 慢角 WNS ≥ +0.10 ns，其余 setup/hold 不为负；RAM 映射与 INIT 检查通过；最终候选做门级仿真 |
| 实板 | 用户烧录 | 串口原文：OpenSBI → Linux → shell，`mmutest` ALL PASS |

## 7. 时序与资源风险

- 现有 Linux 版 CPU 慢角 WNS 只有 +0.113 ns（cand4，D3 记录），关键路径尚未单独归档；S4 前必须先取得基线关键路径。
- 风险最大的点：取指侧 ITLB 比较与 I-cache 标签比较串联（§3.7）。缓解：用"当前取指页"寄存器，在页内取指时不走比较器；换页时多停 1 拍。
- 数据侧采用独立的转换拍（§3.8），不串在 EX 加法器后面。
- 资源粗估：12 项 TLB（每项约 50 位）+ 遍历器 + S 模式 CSR，约 1.5-3 k LUT（当前 22.7 k / 66.6 k）。[待验]

## 8. 决策记录（2026-10-28 用户授权自主决策后采用）

1. 遍历器访问路径：**方案 A**（复用 D 端口）。实现上不需要额外 owner：遍历器只在 LSU 没有在途访问、且本拍不需要端口时发请求，
   因此下一个 D 响应必然属于遍历器（`rtl/core/mmu_sv32.sv`）。
2. PMP：0 个，访问为非法指令；`rv32mi-p-pmpaddr` 记为不适用。
3. tselect：不实现；`rv32mi-p-breakpoint` 记为不适用。
4. TLB：ITLB 4 项 + 当前取指页寄存器，DTLB 8 项，轮转替换。
5. 数据侧转换：转换生效时 DTLB 命中结果寄存一拍再发请求（+1 拍）；DTLB 缺失走遍历器，填表后再查一次。
6. 非叶 PTE 的 A/D/U 不为 0：按缺页处理（与 Spike 一致）。
7. 内核关闭 `STRICT_KERNEL_RWX`。
8. satp 的 ASID：9 位全部可写保存（与 Spike 一致），TLB 不按 ASID 区分；**每次写 satp 都清空 TLB**，因此 Linux 使用 ASID 也是正确的
   （代价是切换进程时不能保留 TLB）。§2.1 表中"ASID 只读 0"的说法作废。
9. mstatus.FS：可写（有 S 而无 F 时规范允许，与 Spike 一致），SD=FS==11；Linux 的 FP 关闭配置不受影响。
10. mtvec/stvec 支持向量模式，EBREAK 的 tval 写断点地址（仅 PrivS=1），与 Spike 一致。
