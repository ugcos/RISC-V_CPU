# operand_resolver — Issue时最新生产者选择与稳定Owner绑定

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/core/operand_resolver.sv](../../../rtl/core/operand_resolver.sv)。
- 正式需求：FR-003 FR-014；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C0 C2，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#dependencies)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 输入排序是接口的一部分

cpu.u_sources接4项source_addr_i[4]（每项5位）与rf_value_i[4]（每项32位）；6个producer依次为WB L0/L1、MEM L0/L1、EX L0/L1，必须oldest→youngest。每producer有valid/ready/fault位、rd[4:0]、owner[2:0]和value[31:0]。输出ready_o/bound_o各4位、owner_o[4]每项3位、value_o[4]32位。

## 组合解析算法

每源初始ready=1、bound=0、owner=0，x0直接值0，否则RF值。遍历全部6个生产者：匹配非零源、有效producer及非零rd时，覆盖bound/owner/ready/value。由于最年轻最后覆盖，选择最新老写者；若该写者未ready或fault，ready=0且value=0，不能退回更老ready值。

| 情况 | ready/bound | 使用者含义 |
|---|---|---|
| x0或无匹配生产者 | 1/0 | 直接捕获0/RF值 |
| 最新匹配ready且无fault | 1/1 | 捕获该值，Owner仅记录身份 |
| 最新匹配未ready或fault | 0/1 | DeferredOperands允许绑定Owner，不能消费value=0当真值 |

例如WB P0与MEM P1都写x5，P0 ready/P1未ready：C读x5必须绑定P1，不能用P0。producer的Owner数值不表达年龄；更改数组顺序会静默改变优先级。

## 与EX补捕获的分工

本模块无状态、clk/reset、stall/flush或重命名表，只在Issue时解析。cpu把ready值或bound Owner捕获进slot；随后EX只按绑定Owner查MEM/WB完成，不再按rd重选。捕获后的值不会受年轻同rd写入影响；hold时保持由slot实现。DeferredOperands=1时cpu把EX producer_ready屏蔽为0，切断EX ALU→下一Issue长路径。

## 验证与局限

tb_operand_resolver把多级写者重叠、ready/fault、x0与Owner分别对照独立期望；整核Owner重用、WAR/取消和未捕获源保留还须tb_cpu/依赖程序检查。将EX输出接入ready不是单纯局部性能变化，须新鲜PDS与整核年龄验证。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module operand_resolver (
  input wire [4:0] source_addr_i [4],
  input wire [31:0] rf_value_i [4],
  input wire [5:0] producer_valid_i,
  input wire [5:0] producer_ready_i,
  input wire [5:0] producer_fault_i,
  input wire [4:0] producer_rd_i [6],
  input wire [2:0] producer_owner_i [6],
  input wire [31:0] producer_value_i [6],
  output logic [3:0] ready_o,
  output logic [3:0] bound_o,
  output logic [2:0] owner_o [4],
  output logic [31:0] value_o [4]
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_operand_resolver.sv](../../../tb/core/tb_operand_resolver.sv)。
- 测试/入口：[tb/core/tb_cpu.sv](../../../tb/core/tb_cpu.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T008/case-20261016T161749414940Z-b6a32169/result.json)。T049同源码Vendor/stalls/Spike单程序集成smoke（57退休/1Trap/6访存）；不证明本单元所有边界或参数均通过。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。
