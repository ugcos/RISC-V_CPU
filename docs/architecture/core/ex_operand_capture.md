# ex_operand_capture — EX按稳定Owner补捕获源操作数

**2026-10-17 / IMPLEMENTED；VERIFIED(PARTIAL)：5,028项单元检查、当前配置12项控制门和有界原核逐周期对照。非形式等价或物理资格。**

正式映射：FR-003 FR-007 FR-014；C0 C2 C8，原[正式契约](../../../specs/003-cpu-architecture/contracts/core.md)的最新写者/Owner规则不变。[cpu内部现状](cpu_control.md#forwarding)是被提取逻辑来源，由cpu.gen_lane[n].u_ex_operands承接，cpu.sv保留顶层生命周期协调。

<a id="design"></a>

## 边界与不变项

每lane一个纯组合单元，无clk/reset/寄存器/valid/start/队列。输入该lane沿前captured a/b、各ready与3-bit Owner、kind/fault，以及更老WB/MEM四个producer的valid/ready/fault/Owner/value；输出补捕获a/b、各ready与operands_ready。既有slot存储和ex_complete捕获仍在cpu，不增加一拍，不改变接受事件。

按p=0..3遍历有效、ready、非fault生产者，只在原captured_ready为0且Owner匹配时覆盖输出；始终使用原ready判据，不因本循环先匹配而阻后匹配（旧实现重复Owner时最后匹配优先，正常整核Owner应唯一）。已ready源值不得重选；未知ready不应被二态化。fault仅让operands_ready通过以携带异常，不把fault生产者作为可转发值。

## RegisteredBranchKill参数与控制语义

参数默认1，对应cpu既有同名参数。0且kind为Branch/Jalr时，operands_ready只看沿前captured ready或fault，不能因为本拍旁路使控制提前一拍；1允许组合补捕获ready。ALU/M/访存各自额外启动条件仍由cpu决定，M和EarlyMemory仍要求登记源，不能借本模块输出改变地址或M启动路径。

## 周期与保持

E前 producer完成与相应Owner匹配，组合a_o/a_ready_o可在该周期给ex_complete；E沿cpu决定是捕获后hold，还是和整个组一起move。E后q已捕获则以后相同rd/Owner电平变化不覆盖。无独立flush输入：Trap/Redirect清年轻slot并抑制执行由cpu完成，模块仍为沿前slot给出相同组合函数。

## 验证方法与限制

新增tb_ex_operand_capture同时检查RegisteredBranchKill0/1、两源独立、四生产者优先级、ready源保持、fault源屏蔽、无匹配、部分补捕获及四态边界。独立期望按优先选择表达，不共用DUT代码；错误实现/故意违例必须失败。集成后旧TB与旧cpu快照逐周期比较请求/响应、退休、Owner、EX/MEM/WB状态，另跑真实Vendor/ISS与控制负例。静态/仿真通过不授新的面积/Fmax；有新PDS前T048镜像仍仅对应冻结旧源。

## 数据通路

~~~mermaid
flowchart LR
    Q[EX q: 值 ready Owner] --> PICK[仅未捕获源按稳定Owner选择]
    P[WB0 WB1 MEM0 MEM1: valid ready 非fault] --> PICK
    PICK --> OUT[ex_a/b 与各ready]
    OUT --> COMPLETE[cpu.ex_complete 补捕获或推进]
    Q --> READY[模式0 Branch/Jalr仅原ready]
    OUT --> READY
~~~

| E前状态 | 本拍组合输出 | E后由cpu保存 |
|---|---|---|
| A未ready，老Owner本拍WB完成，B已ready | A取WB值并ready；B保持捕获值 | hold也捕获A，或随组move |
| 两源皆捕获，另一个生产者同rd | 不按rd重选，值不变 | q/d稳定身份 |
| 参数0 Branch/Jalr刚补齐 | a/b可补捕获，operands_ready仍按原ready为0 | 下一拍登记源再参与控制 |
| fault槽未ready | operands_ready=1，fault随槽传播 | 不凭它产生副作用 |

只接producer[0:3]的unpacked slice；原数组WB0/WB1/MEM0/MEM1/EX0/EX1的后两项未接入，避免EX自反馈。ModelSim和slang已接受此连接；ADS映射必须另门确认。无外部参数控制producer数量；宽度与当前3位Owner契约固定。

## 实际接口摘录

<!-- interface -->
~~~systemverilog
module ex_operand_capture #(
    parameter bit RegisteredBranchKill = 1
) (
    input  logic [31:0] captured_a_i,
    input  logic [31:0] captured_b_i,
    input  logic        captured_a_ready_i,
    input  logic        captured_b_ready_i,
    input  logic [2:0]  captured_a_owner_i,
    input  logic [2:0]  captured_b_owner_i,
    input  cpu_types_pkg::instruction_kind_e kind_i,
    input  logic        fault_i,
    input  logic [3:0]  producer_valid_i,
    input  logic [3:0]  producer_ready_i,
    input  logic [3:0]  producer_fault_i,
    input  wire  [2:0]  producer_owner_i [4],
    input  wire  [31:0] producer_value_i [4],
    output logic [31:0] a_o,
    output logic [31:0] b_o,
    output logic        a_ready_o,
    output logic        b_ready_o,
    output logic        operands_ready_o
);
~~~

<a id="verification"></a>

## 可复核测试与当前证据

- 新单元测试：[tb/core/tb_ex_operand_capture.sv](../../../tb/core/tb_ex_operand_capture.sv)。双模式、种子向量、5类X边界；错误DUT在真实数据不旁路处失败，故意改期望在首向量失败。
- 冻结原核对照：[tb/core/tb_cpu_modular_equivalence.sv](../../../tb/core/tb_cpu_modular_equivalence.sv)。请求/响应有效载荷、退休所有字段、Trap、Owner、EX/MEM/WB q/d及启动/推进事件逐拍比较，两个独立真实Vendor RAM。仅覆盖实际程序，不是全输入形式证明。
- 既有整核/控制：[tb/core/tb_cpu.sv](../../../tb/core/tb_cpu.sv)、[tb/core/tb_cpu_control.sv](../../../tb/core/tb_cpu_control.sv)未改黄金。
- [单元GREEN](../../evidence/rtl/T051/20261016T175749835182Z-3480f9eb/result.json)、[错误DUT RED](../../evidence/rtl/T051/20261016T175739420178Z-0a5c7f2f/result.json)、[期望损坏负例](../../evidence/rtl/T051/20261016T175803271904Z-f14388db/result.json)。
- [接入后控制门](../../evidence/rtl/T051/modular-20261017-01/integrated-control/result.json)：含真实Vendor/Spike、Owner、partial fault、M取消、Store/IRQ/reset、CSR和前端负例。

- [16组参数/程序对照及1项负例](../../evidence/rtl/T051/modular-20261017-01/ex-capture-equivalence/result.json)：owner_dependencies、smoke、branch_pairs、faults，每个分别当前/登记控制流/单发射/保守模式；同拍时钟和mcycle未屏蔽。
- [ADS编译/综合/技术映射](../../evidence/pds/T031/board-20261016T180845839166Z-00e5095b/result.json)已完成，确认unpacked slice和新模块可在当前100H目标映射。仅MAP，不含P&R/时序资格；原T048资格只对应旧冻结源。

- [完整49项适用RV32UI/UM](../../evidence/rtl/T029/20261016T180647846260Z-497fdc1d/result.json)PASS，独立Spike合计15,849条退休比较；不包含不适用ma_data或完整特权认证。


## T064 真实依赖与执行资格观测（无RTL变化）

T063同源快照将Issue捕获的稳定Owner代次与按序退休最后写者图逐项交叉核对，完成→EX资格的额外等待不能直接从RAW次数推断。当前样本未发现非M指令超过`max(Issue+1, 已绑定生产者首次可用)`的额外EX等待；M的登记源边界独立且有当前APM输入时序依据。此结论只针对样本与“EX资格”，不代表Load结果/MEM/退休完成同拍，更不允许移除登记源或加深旁路。

互斥15296EX主因、Load/ALU/M身份、单/双发重叠、已知FIFO受限ILP与后续决策见[T064证据](../../evidence/rtl/T064/execution-ilp-20261017-01/analysis.md)。本模块未修改；年轻私有ALU提前计算不授OoO或直接周期收益，实际功能资格仍沿原测试。
