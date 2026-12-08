# rf_alu_probe — 隔离PDS探针（非生产CPU单元）

**核对日期：2026-10-17。IMPLEMENTED（实验wrapper）；本轮NOT RUN，无新物理资格。**

RTL：[analysis/pds/rf_alu_probe.sv](../../../analysis/pds/rf_alu_probe.sv)。正式追溯：FR-003 FR-016 FR-017，[spec/plan](../../../specs/003-cpu-architecture/plan.md)，契约 C2 只覆盖被包裹CPU/RF接口，不授C7板级资格。

<a id="design"></a>

## 用途与调用状态

独立RF/双ALU映射/时序探针，非CPU流水级。当前run_pds_probe.py已选择cpu_probe，不会自动运行本top；保留本源与同名FDC供历史复现。没有确认可删除的依据，也不把仅保留文件写为AVAILABLE的自动运行入口。

## 接口、结构和寄存器

输入clk_i/rst_i、seed_i[31:0]，输出signature_o[31:0]。sequence_q[31:0]同步reset载入seed；否则移位并以bit31/21/1/0异或反馈。低20bit给RF四个5bit读地址，sequence[24:20]为写口0地址，写口1地址异或0b10000，避免同拍同rd；rd_data0=sequence_q，rd_data1=seed_i，非reset时双写使能。

u_rf是实际register_file，两alu实例u_l0/u_l1的op分别sequence[3:0]/[7:4]，读两对32bit RF值，signature_o在每沿登记result0 XOR result1。它故意激励读写/ALU网络，不遵循CPU退休资格，不能搬到CPU当写回实现。

## 周期与reset

E沿sequence更新与signature取值均用沿前状态；组合RF读含当前退休式写穿透，ALU结果在同周期组合可见。reset清signature并载seed，不清register_file的x1..31。未初始化读、非法op和X在探针可造成无功能意义的signature，不能拿它当独立oracle或CRC。

## 验证/恢复边界

BLOCKED：当前没有已确认的独立自动runner/testbench为这个top授新资格；正式plan保存当时RF/ALU探针边界和风险，源/FDC保持只读。RF和ALU本身的TB已在各自手册追溯；它们通过不等于本探针完整physical通过。后续复用必须显式top/filelist/FDC和真实PDS报告，不能只改top字符串借用cpu_probe结果。

## 实际接口摘录

<!-- interface -->
~~~systemverilog
module rf_alu_probe (
  input wire clk_i,
  input wire rst_i,
  input wire [31:0] seed_i,
  output logic [31:0] signature_o
);
~~~

## 验证与输入身份

[specs/003-cpu-architecture/plan.md](../../../specs/003-cpu-architecture/plan.md)为实际入口或明确的计划边界；[源身份基线](../../../docs/evidence/architecture/20261017-modules-01/baseline.json)保存探针指纹，不表示执行成功。冻结历史原件、正式CPU/约束和T048结论保持。
