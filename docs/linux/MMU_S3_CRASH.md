# S3 实板确定性崩溃：根因与修复（2026-10-28）

## 现象（实板，用户烧录）

Sv32 Linux（`Image-nogz` #8，OpenSBI fw_jump 0xCFC0_0000）每次在 55–155 s 于 kworker（`async_run_entry_fn`）中
Oops：epc=0、ra=0、cause=12，sp=c0845d60/c0845ce0，s0/s1/s2=0，s3=c0168f3c，s4=c0845dd0。三种镜像/启动参数
都复现；同一镜像在 QEMU 上正常。冻结证据：`build/runs/linux/crash-20261028/`（SHA256SUMS）。

## 定位（实板追踪，docs/linux/MMU_TRACE.md）

比特流 `build/runs/linux/board-mmu-trace1/soc_linux_top.sbit`（fe10af4a…，提交 4e7087c0，TRACE=1，调试用）。

1. dump2（栈窗口过滤，`dump2/uart.raw` b74edea5…）：`mnt_want_write` 的三个保存槽正确写入并正确写回 DDR
   （退休 VA、D 端口 PA、AXI 写三处一致）。随后无任何陷入，执行出现在 `pick_next_task_fair` 尾声 0xC0050100，
   用同一 sp 从这些槽读出 ra/s0/s1/s2=0、s4、s3=c0168f3c，正是 Oops 寄存器 → 存储/Cache/DDR 正常，是控制流偏差。
2. dump3（CTRL=0x3F 全量退休 + D + AXI，`dump3/uart.raw` d6e25c2c…）给出确切一步：
   - `4915db59` 执行 `c00501e0: beq s4,a5,c0050220`（taken），BTB 学到 c00501e0→c0050220；
   - `4916b0d1` 退休 `c01501e0: csrs sstatus,a5`，下一条退休指令是 **c0050220**（不是 c01501e4），中间无陷入。
   c01501e0 与 c00501e0 只差 bit 20。

## 根因（RTL）

- `branch_predictor` 采用部分标签（T080 L1a，`BtbTagBits=12`，提交 1d616e4f）：64 项 2 路时标签为 pc[19:8]，
  只在对齐的 1 MiB 内精确。提交说明假设"别名只会误预测，由正常重定向恢复"。
- `cpu.sv` EX 阶段的重定向检查 `next_pc != predicted_next` 把 `KindCsr`/`KindSystem` 排除在外（全标签时代的
  假设：BTB 永远不会命中 CSR/SYSTEM 指令）。
- 两者结合：Linux 内核代码跨越 1 MiB，CSR 指令与已训练的 taken 分支同槽别名时被预测跳转，错误路径无人纠正 →
  精确执行被破坏（无陷入的非法控制流转移）。NOMMU 固件/CoreMark 在 1 MiB 内，因此以前从未触发。

## 修复

`cpu.sv` EX 重定向检查覆盖所有指令类型（去掉 CSR/SYSTEM 排除）。CSR/SYSTEM 的 EX next_pc 为 pc+4；
MRET/SRET/陷入/FENCE.I/SFENCE.VMA 仍在 WB 再次重定向，顺序不变。它们串行发射，被 kill 的较年轻指令不存在。
不改 BTB 标签宽度、不改时序策略、不屏蔽异常。

## 验证

| 项 | 层级 | 结果 |
|---|---|---|
| 定向用例 `tb/isa/csr_btb_alias.S`：CSR 写与 FENCE 位于 +0x8_0000 别名处（真实 12 位标签，1 MiB TB RAM），与 Spike 逐条比对 | RTL 仿真 | 修复前（`--source-root` HEAD RTL）baseline/btb32_ras8 均 FAIL（tohost=3）；修复后均 PASS |
| sv32.S ×2、privs.S、privs_irq.S、t080_btb_alias.S ×2（Spike 比对） | RTL 仿真 | 全部 PASS |
| 官方 rv32ui/um 49、rv32ua 10（btb32_ras8）、rv32mi/si 20（MMU 核） | RTL 仿真 | 全部 PASS |
| 上游 env/v 59 项（MMU 核） | RTL 仿真 | 59/59 PASS（`official-vm-20261028T064939Z-77d8a520`） |
| 参数关闭对照 `linux/nommu`（19 配置，逐行 + 结束周期） | RTL 仿真 | 19/19 一致（`param-off-20261028T070436Z-dc767094`）：别名不出现时行为与周期完全不变 |
| PDS `linux-20261028T064053Z-mmu-csrfix1`（MMU=1，生产 rvmon，无追踪） | PDS | CPU 慢角 setup WNS +0.240 ns、hold +0.069 ns；RAM INIT / DCache LUT-RAM 检查 PASS；LUT 23,609 / FF 20,012 / DRM 13；sbit 60e762f8… |
| 原故障复现（同一镜像实板启动） | 实板 | 越过原崩溃区间，运行到 `Run /init`，无 Oops（见下方"实板验证"） |

回归明细：`build/runs/linux/s3fix/regress.log`。门级网表仿真未跑（只在最终候选上板前跑）。

## 影响其他分支（未修改，需决定）

`linux/nommu` 及其他启用 `BtbTagBits=12` 的分支含同一缺陷；代码在 1 MiB 内时不会触发（CoreMark 成绩不受影响），
NOMMU Linux 内核超过 1 MiB，存在同类风险。

## 实板验证（2026-10-28，修复版 `board-mmu-csrfix1`，sbit 60e762f8…）

同一镜像（`Image-nogz` + sync DTB）实板启动：原崩溃区间（55–155 s，`populate_rootfs` 内）无 Oops，`populate_rootfs`
31→115 s 正常完成，内核一直运行到 300 s `Run /init`（`build/runs/linux/board-mmu-csrfix1/boot1/uart.raw`）。
原故障在实板上不再出现，且根因已由追踪与定向用例独立证明。

## 新问题：`/init` 之后无输出（性能活锁，不是功能故障）

修复版 + 追踪（`board-mmu-csrfix1-trace`，sbit 949cc2c6…）三次抓取，均为 KEY0 冻结：

| 抓取 | 配置 | 结论 |
|---|---|---|
| dump1 | 全量退休 + D + AXI，约 1.9 ms | 只有定时器软中断、调度器、8250 轮询；无用户态指令；平均约 75 周期/指令；113k 周期内 161 次 I-cache 行填充（各不相同，无重复），约占 60% 周期 |
| dump2 | 用户态 PC + 全部陷入，约 2 s | 零用户态指令、零缺页、零用户系统调用；只有 M/S 定时器中断和 SBI set_timer |
| dump3 | `__switch_to` + 全部陷入，约 2.3 s | 恰好 3 个任务（c0834000、c083c000、c083dc00）轮转，每次都是 tick 抢占，idle 从未运行 |

1229 个定时器中断 PC 样本（dump2+dump3）里约 97% 落在 tick、调度器或 SBI 定时器路径；其中 523 个正好在
`finish_task_switch` 重新开中断处，说明一次上下文切换结束时下一个 tick 已经到期。每个 tick（4 ms，HZ=250）里，
OpenSBI 转发定时器 + S 中断 + 软中断 + 调度切换的代码工作集超过 16 KiB I-cache，每个 tick 都重新从 DDR 填充
（每行约 430 周期），开销接近一个 tick 周期；有多个可运行任务时任务本身几乎得不到执行。内核早期大多只有一个
可运行任务，所以只是慢；`/init` 之后出现 3 个可运行任务，进入活锁。没有观察到功能错误（无异常陷入、无 LR/SC 循环）。
