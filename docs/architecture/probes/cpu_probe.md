# cpu_probe — 隔离PDS探针（非生产CPU单元）

**核对日期：2026-10-17。IMPLEMENTED（实验wrapper）；本轮NOT RUN，无新物理资格。**

RTL：[analysis/pds/cpu_probe.sv](../../../analysis/pds/cpu_probe.sv)。正式追溯：FR-016 FR-017 FR-019，[spec/plan](../../../specs/003-cpu-architecture/plan.md)，契约 C0 C4 只覆盖被包裹CPU/RF接口，不授C7板级资格。

<a id="design"></a>

## 用途与当前调用

这是run_pds_probe.py选择的整核Map/可选P&R实验top，非正式board_top_pg100或可下载程序。clk_i/rst_i/irq_i为探针输入，signature_o[31:0]只是避免观测路径被优化掉的诊断输出；没有板引脚、GPLL、UART或完整固件资格。

## 组成与周期

u_cpu接通native I64/D32与32KiB u_ram，quiesce绑0，software/timer IRQ绑0，external IRQ来自两级irq_meta_q/irq_q；reset_q对rst_i登记一拍后给CPU/RAM。clocks[63:0]在reset_q时清0，否则加1，连time_i。signature_q[31:0]在每非reset沿异或退休0/1的pc/value及trap PC/cause/tval；signature_o另登记signature_q，隔离任意外部诊断pin与核内反馈。

| 沿 | 输入采样/寄存 | 影响 |
|---|---|---|
| E0 | irq_meta<=irq_i，irq_q<=旧meta，reset_q<=rst_i | 不把外部irq电平直接送核 |
| E1 | CPU/RAM采样沿前reset_q；checksum取本拍退休 | 更新signature_q |
| E2 | signature_o采样旧signature_q | 观察输出多登记一拍 |

CPU微架构、LSU排空等责任没有由wrapper重设计；外部rst_i不具备board_reset_ctrl的quiesce/held热复位保证。RAM InitLow/High未在源码指定（默认NONE），因此该probe不是带正式运行镜像的板包。

## 验证边界

run_pds_probe.py使用本源、analysis/pds/cpu_probe.fdc与固定Vendor库；Map或探针路径报告不等价C7真实PLL/引脚/I/O约束。NOT RUN：本轮不重跑综合/布局；历史探针结果按003 plan限定，不向T048借新物理资格。

## 实际接口摘录

<!-- interface -->
~~~systemverilog
module cpu_probe(input wire clk_i,rst_i,input wire irq_i,output logic [31:0] signature_o);
~~~

## 验证与输入身份

[scripts/run_pds_probe.py](../../../scripts/run_pds_probe.py)为实际入口或明确的计划边界；[源身份基线](../../../docs/evidence/architecture/20261017-modules-01/baseline.json)保存探针指纹，不表示执行成功。冻结历史原件、正式CPU/约束和T048结论保持。
