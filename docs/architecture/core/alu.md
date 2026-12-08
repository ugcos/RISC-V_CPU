# alu — 双执行槽的纯组合整数数据通路

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/core/alu.sv](../../../rtl/core/alu.sv)。
- 正式需求：FR-001 FR-003；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C2，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#execute)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 位置与组合接口

cpu.gen_lane[0/1].u_alu各一个实例；alu_a[n]/alu_b[n]来自源捕获值与PC/立即数选择，op_i[3:0]来自decoded_t.alu_op，result_o[31:0]与legal_o为组合输出。没有clk/reset、寄存器、ready或stall。流水保持由cpu的slot负责；不能给ALU虚构内部busy。

## 操作码与位模式

| op_i | result_o | 有效性 |
|---|---|---|
| 0/1 | a_i+b_i / a_i-b_i，32位环绕 | legal_o=1 |
| 2/6/7 | 左移/逻辑右移/算术右移 | 位移仅b_i[4:0]，7用$signed(a_i) |
| 3/4 | signed/unsigned小于比较，零扩展为32位 | 差异在负数/高bit边界 |
| 5/8/9 | XOR/OR/AND | 逐位逻辑 |
| 10 | b_i直通（LUI） | 不读a_i作为结果 |
| 11..15 | 默认0 | legal_o=0 |

always_comb先赋result_o=0、legal_o=1，再case操作；default同时清legal_o。32位截断是RV32位模式，不产生算术溢出Trap。illegal指令与副作用资格由decoder/cpu控制，不能仅看结果0。cpu接到alu_legal[1:0]但当前控制不使用它作为独立fault源，正确性依赖decoder产生合法alu_op；不能声称legal_o会自动Trap。

## 周期与上下游职责

沿E前EX源或立即数变化，组合结果在该周期计算；E沿是否登记到mem_d取决于ex_move与年龄/异常控制。没有固定组合延迟纳秒承诺。EX被hold时slot身份与捕获数据保持，ALU电平输出本身不代表完成事件。M、分支目标比较不在此模块；增加新op需要同步decoded_t/decoder/参考测试，禁止改变旧编号含义。

TB check任务用独立reference和字面边界（进借位、signed/unsigned、shift31/32）遍历16个op及固定seed向量；不等于完整CPU ISA或PDS证明。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module alu (
  input  logic [3:0]  op_i,
  input  logic [31:0] a_i,
  input  logic [31:0] b_i,
  output logic [31:0] result_o,
  output logic        legal_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_alu.sv](../../../tb/core/tb_alu.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T049/20261016T161359551522Z-34ee50de/result.json)。T049原ALU TB 6408检查通过；不是完整CPU/物理资格。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。
- 没有单独验证X传播的完备性；CLI语义和TB不能替代ADS映射/时序。
