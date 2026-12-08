# register_file — 4R2W架构寄存器与退休写穿透

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/core/register_file.sv](../../../rtl/core/register_file.sv)。
- 正式需求：FR-001 FR-002 FR-003；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C2，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#regfile)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 位置与数据通路

cpu.u_rf有4个组合读口，对应两槽各rs1/rs2；两个写口对应WB原L0/L1退休。rs_addr_i[4]每项5位，rs_data_o[4]每项32位；we_i[1:0]、rd_addr_i[2]5位、rd_data_i[2]32位。唯一状态registers_q[1:31]每项32位，x0不存储。

## 写入、穿透与优先级

posedge clk_i时，we_i[n]且rd_addr_i[n]!=0才写；无reset端口，x1..31上电/CPU复位后不保证为0。软件启动和valid契约负责初始化。每个组合读口先置0，非x0读取阵列；同地址写口0覆盖，再由写口1覆盖。因此非法双写同非零rd在仿真应触发RF duplicate architectural destination，而不是依赖最后写者实现任意WAW。

| 沿前情况 | 读结果 | E沿作用 |
|---|---|---|
| rs=0，任意写0 | 0 | 不写x0 |
| rs=rd0且we0 | rd_data_i[0] | 保存退休0值 |
| rs=rd1且we1 | rd_data_i[1] | 保存退休1值 |
| 不匹配写口 | registers_q[rs] | 只有有效非零写更新 |

写穿透属于退休写回到RF读，不是EX完成旁路；最新尚未ready生产者由operand_resolver覆盖旧RF候选。无内部hold/flush：cpu在错误路径/未退休时必须we=0。把本模块改成同步RAM会改变ID时序和旁路契约，必须另做设计、TB和映射评估。

## 复位、物理实现与验证

tb_register_file使用字面期望和固定seed检查4读、2写、x0、写穿透；negative制造重复目的验证guard。源是FF式数组，但实际LUT/FF资源必须以目标PDS为准，不能假定映射单块DRM；没有本模块独立无界正确性证明。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module register_file (
  input logic clk_i,
  input wire [4:0] rs_addr_i [4],
  output logic [31:0] rs_data_o [4],
  input logic [1:0] we_i,
  input wire [4:0] rd_addr_i [2],
  input wire [31:0] rd_data_i [2]
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_register_file.sv](../../../tb/core/tb_register_file.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T008/case-20261016T161749414940Z-b6a32169/result.json)。T049同源码Vendor/stalls/Spike单程序集成smoke（57退休/1Trap/6访存）；不证明本单元所有边界或参数均通过。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。
- 未初始化GPR允许未知；不能用新增reset树只为消除仿真X。
