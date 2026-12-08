# S2 记录：Sv32 MMU（2026-10-28，RTL 仿真层级）

**结论：** `PrivS=MmuSv32=1` 的 CPU 在 RTL 仿真中通过自研 Sv32 定向测试、官方 rv32si/rv32mi 全部 20 项、上游虚存环境
（riscv-tests `env/v`）下的 rv32ui/um/ua 全部 59 项（两种预测器配置），全部与 Spike `--priv=msu` 逐条比对一致；
参数关闭时 19 个既有配置与 `linux/nommu` 逐行一致。**只到 RTL 仿真层级**：没有综合、PDS、SoC 级 Linux 启动或上板。
设计：`MMU_DESIGN.md` §3 与 §8（决策记录）；实现：`rtl/core/mmu_sv32.sv`。

## 结果

| 测试 | 配置 | 结果 | 证据（`build/runs/`） |
|---|---|---|---|
| `tb/isa/sv32.S`：只读页 store/AMO/SC、D=0、A=0、无效 PTE、W 无 R、SUM、MXR、超页未对齐、末级非叶、页表在 RAM 外（访问错误 5/7，无总线读）、取指缺页、执行权限别名、SFENCE.VMA 后重映射、U 代码页、MPRV（MPP=S/U） | `--mmu --iss --traps 18`；种子 1/3/7/11，baseline 与 btb32_ras8，有/无 stalls | 5/5 PASS；每次 543 条退休、18 个陷入、31 次访存与 Spike 一致 | `rtl/T008/case-20261027T2123*`、`case-20261027T213623*` |
| 官方 rv32mi 14 项 + rv32si 6 项（含 `dirty`） | 上游 `env/p` + V2 适配，MMU 核（64 KiB RAM） | 20/20 PASS（Spike 逐条） | `rtl/T029/20261027T213413520223Z-02cda1fc` |
| 上游 `env/v`：rv32ui（除 ma_data）、rv32um、rv32ua 共 59 项；U 模式测试主体在按需分页的内存上运行，S 模式内核（vm.c）在缺页时建立映射、补 A/D | baseline、种子 41001 | 59/59 PASS；合计 868,686 条退休、363 个陷入与 Spike 一致 | `linux/official-vm-20261027T215101Z-7ed7723b` |
| 同上 | btb32_ras8、种子 52001 | 59/59 PASS；868,691 条退休、363 个陷入 | `linux/official-vm-20261027T220357Z-7e0d644c` |
| S 模式回归（privs、privs_irq）在 MMU 核与无 MMU 的 PrivS 核上 | — | PASS | `rtl/T008/case-20261027T2124*`、`case-20261027T2136*` |
| 参数关闭对照 `linux/nommu` 716c6162 | 19 个既有配置 | 19/19 逐行一致 | `linux/param-off-20261027T221706Z-fd34b349` |

不适用：`rv32mi/pmpaddr`（无 PMP）、`rv32mi/breakpoint`（无触发器）、`rv32ui/ma_data`（硬件不支持不对齐访问，由陷入处理）。

## 过程中发现并修正的问题

1. 编码：结构体字段名 `super` 是 SystemVerilog 关键字 → 改名 `mega`。
2. 设计：遍历器占用端口与 LSU 转发之间的组合环 → LSU 优先，遍历器只在 LSU 不需要端口且无在途访问时发请求。
3. 断言：CPU 的"访存须由最老指令授权"断言看的是 D 端口，页表读会误报 → 改为检查 MMU 的 LSU 一侧（MMU 关闭时就是端口本身）。
4. 比对：启动 ROM 过滤把低于 0x8000_0000 的虚地址提交也丢了 → 只跳过程序第一条指令之前的记录。
5. 比对：`env/v` 内核通过 0xFFC0_0000 超页写 tohost，Spike 日志里是虚地址 → 比对单独传 tohost 虚地址。
6. TB：`env/v` 写完 tohost 低字紧接着写高字，固定 8 拍结束会遇到在途写 → 改为至少 8 拍且 D 事务排空后结束。
7. 与 Spike 对齐：mstatus.FS 可写（`env/v` 会写它）。
8. 构建：上游 `vm.c` 含一条被跳过、只作数据比较的 `fssr`，必须启用 F 才能汇编 → 按 rv32imaf/ilp32 编译，并用 objdump
   证明全镜像只有这一条 F 编码（`run_official_vm.py` 中的断言）。

## 时序与资源

未评估（S4）。已知风险：取指"当前页"比较器串在取指请求路径上；DTLB 8 项比较器在 LSU 请求地址之后（结果寄存）。

## 尚未覆盖

- SoC 级（soc_linux_top + Cache + AXI/DDR）运行 OpenSBI 与 MMU Linux：S3。
- 遍历器与 D-cache/store buffer 的交互在 SoC 级才完整出现（TB 中 D 端口直连 RAM）。
- 综合、PDS、门级网表、实板。
