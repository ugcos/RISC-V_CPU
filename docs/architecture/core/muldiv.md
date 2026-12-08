# muldiv — 容量一的乘除法执行、结果保持与取消

**核对日期：2026-10-17。IMPLEMENTED；T059相关局部、整核、独立参考与100H时序已验证；正式十秒与实板另门。**

- RTL：[rtl/core/muldiv.sv](../../../rtl/core/muldiv.sv)。
- 正式需求：FR-004 FR-007 FR-014；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C3，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#multiply)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 接口和内部状态

cpu.u_m从EX L0的已登记a/b和owner启动；req_owner_i/req_op_i各3位、req_a_i/req_b_i各32位。req_valid_i/req_ready_o为接受；rsp_valid_o/rsp_ready_i为结果消费，rsp_owner_o3/rsp_result_o32；kill_valid_i+kill_owner_i只匹配本任务。cpu实际rsp_ready_i绑1，模块TB仍覆盖结果背压。

~~~mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Result: FastMultiply乘法或除数0
    Idle --> MulWait: 非Fast乘法
    Idle --> DivRun: 非零除数
    MulWait --> Result: product复制
    DivRun --> DivRun: remaining大于1
    DivRun --> Result: 最后一次迭代
    MulWait --> Idle: discard或kill
    DivRun --> Idle: 最后迭代且discard或kill
    Result --> Idle: 消费或kill或discard且无新接受
    Result --> Result: Turnover新Fast MUL或除零
    Result --> MulWait: Turnover新非Fast MUL
    Result --> DivRun: Turnover新非零除数
~~~

state_q为2-bit Idle/MulWait/DivRun/Result；owner_q/op_q3，product_q66；multiply_a/b为signed33；quotient_q/divisor_q/result_q32；remainder_q33、remaining_q6；discard_q及结果符号标记各1。

## 算术与结果选择

op0..3为MUL/MULH/MULHSU/MULHU：a在op1/2才符号扩展，b仅op1符号扩展，统一33×33→66位。MUL取[31:0]，高半取[63:32]。FastMultiply默认1：接受沿直接登记product并state=Result，下一周期有效；0多一拍MulWait把选定32位复制进result_q。

op4..7为DIV/DIVU/REM/REMU。除数0直接返回quotient全1或原被除数余数。否则取幅值，32轮每拍左移余数/quotient、比较减divisor并产生1bit商；最后按negative_quotient_q或negative_remainder_q恢复符号。最小负数/-1通过32位位模式得到规范结果，无算术Trap。

## 周期和容量

| 接受沿E | 随后沿 | 最早结果周期（相对E后） |
|---|---|---|
| Fast乘法登记product | E+1可消费 | E后当周期rsp_valid=1 |
| 非Fast乘法进入MulWait | E+1复制result | E+1后rsp_valid=1 |
| 非零除数进入DivRun，remaining=32 | E+1..E+32迭代 | E+32后Result有效 |

ResultTurnover默认0时req_ready_o仅Idle且非reset/同Owner kill；cpu显式启用1时还允许已释放Result沿接受新任务，精确条件见下节。busy_o=非Idle；div_block_o=busy且op_q[2]，CPU用它阻新Issue，独立ALU与乘法可有限重叠；启用周转的叶级II1不等于CPU所有M流都能每拍Issue。

## 取消/复位/优先级

同步reset清全部状态。匹配kill立即屏蔽rsp_valid，discard登记；MulWait可下一沿丢弃，DivRun不中途复用容量，而是继续迭代到最后丢弃，期间busy/Owner仍保留；Result则kill/消费释放。错误Owner kill不取消；kill与结果消费同沿以屏蔽/丢弃为准。cpu的m_kill_q另注册一拍，防completion→retire→kill→completion组合环，取消年轻slot当沿已无架构写入。

TB覆盖符号高半、除零/溢出、hold、错Owner kill、kill与done同沿及capacity不能覆盖；tb_muldiv_latency针对Fast的登记结果和无同沿重接受。PDS APM切分/时序依赖实际构建，源码乘号不证明单APM或主频。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module muldiv #(parameter bit ResultTurnover=0, parameter bit FastMultiply=1)(
    input wire clk_i, rst_i,
    input wire req_valid_i,
    output logic req_ready_o,
    input wire [2:0] req_owner_i, req_op_i,
    input wire [31:0] req_a_i, req_b_i,
    output logic rsp_valid_o,
    input wire rsp_ready_i,
    output logic [2:0] rsp_owner_o,
    output logic [31:0] rsp_result_o,
    input wire kill_valid_i,
    input wire [2:0] kill_owner_i,
    output logic busy_o, div_block_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_muldiv.sv](../../../tb/core/tb_muldiv.sv)。
- 测试/入口：[tb/core/tb_muldiv_latency.sv](../../../tb/core/tb_muldiv_latency.sv)。
- 测试/入口：[tb/core/tb_cpu_m_cancel.sv](../../../tb/core/tb_cpu_m_cancel.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T008/case-20261016T161749414940Z-b6a32169/result.json)。T049同源码Vendor/stalls/Spike单程序集成smoke（57退休/1Trap/6访存）；不证明本单元所有边界或参数均通过。
- T049文档审查轮只交叉读取；本轮T059已按下节证据执行相关真实专项、整核/独立参考与100H PDS，验证边界以C16和本轮记录为准。


## T059单容量Result周转（IMPLEMENTED / 局部与整核VERIFIED）

新增ResultTurnover默认0；cpu.u_m显式启用1。`req_ready_o = !rst_i && (Idle || (ResultTurnover && Result && (kill_match || discard_q || rsp_ready_i))) && !(kill_valid_i && kill_owner_i==req_owner_i)`。只有旧Result确定释放才接受；MulWait/DivRun期间仍不能覆盖。`busy_o`仍为state非Idle，`div_block_o`仍是busy与旧op[2]，没有放松DIV序列化。

时序块在reset后优先处理真实新accept；共用原owner/op/discard/product/DIV初态登记逻辑，没有复制乘法器或移除CPU的已登记a_ready/b_ready输入边界。沿前response始终是旧owner/旧result，接收方在同沿取得它；沿后状态与payload属于新请求。匹配旧kill/discard允许不同新Owner接受，新Owner若被kill则禁止接受；新accept清discard，不能继承旧取消。无新accept时原case消费/计算/排空逻辑不变。

| 周期 | 旧结果 | 新请求与沿后状态 |
|---|---|
| E0前 | Result且rsp_ready=0：稳定保持 | req_ready=0，任何新valid不得覆盖 |
| E0沿 | 旧Result被消费或确定取消 | 若新valid/ready成立，登记新Owner和运算；无中间Idle沿 |
| E0后 | 旧response不再存在 | Fast MUL为新Result，普通DIV为DivRun；没有组合产生乘积 |
| E1沿 | 新Fast MUL可消费 | 可继续周转，叶级II可为1；CPU仍受Issue/登记源/年龄约束 |

非Fast MUL叶级最短II为2；DIV仍32轮且途中取消继续drain至最后，不能借周转提前复用。CoreMark1800次Result消费沿等待被消除，实际端到端只省1728拍，不把本地机会全部计收益。[交接定向](../../../tb/core/tb_muldiv_turnover.sv)检查旧/新Owner、背压、MUL→DIV→REM、kill/reset；[算术与取消](../../../tb/core/tb_muldiv_turnover_math.sv)Fast与非Fast各4384项。旧默认Fast/非Fast黄金4384项各自不变并通过，整核/49ISA/Spike与物理资格见[C16](../../../specs/003-cpu-architecture/contracts/core.md)及[T059](../../evidence/rtl/T059/predictor-20261017-01/analysis.md)。
