# lsu — 单事务访存、响应保持与年龄授权交接

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/core/lsu.sv](../../../rtl/core/lsu.sv)。
- 正式需求：FR-006 FR-009 FR-010 FR-011；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C4，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#lsu)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 位置与四个不同事件

cpu.u_lsu仅处理选定L0 Load/Store，CPU先过年龄门，再把authorized_i绑1。模块也能独立保留未授权请求，见TB；不能省掉CPU年龄门。owner_i3/function_i3/addr_i32/data_i32/write_i为内部请求；ready_o是内部捕获资格，native req_*接受另由req_valid_o&&req_ready_i判定；done消费与CPU退休仍是另外两层。

| 事件 | 判据 | 身份 |
|---|---|---|
| 内部捕获A | valid_i && ready_o | incoming owner_i及payload登记 |
| native接受B | req_valid_o && req_ready_i | req_owner_o，与A可同沿或之后 |
| 响应接收C | rsp_valid_i && rsp_ready_o | 沿前owner_q，必须等rsp_owner_i |
| 完成消费D | done_o && done_ready_i | done_owner_o=沿前owner_q；随后CPU按Owner找slot |

## 内部结构与输出选择

state_q为2-bit Idle/Send/WaitResponse/Holding；owner_q/function_q各3位，addr_q/data_q/value_q/raw_q各32，cause_q5，write_q/discard_q/fault_q各1。busy_o仅state!=Idle，不能用它等价判断“这一拍没有direct accept”。kill_match要求kill_i、非Idle和kill_owner_i==owner_q。

input_misaligned：fn低2位=1看addr[0]，=2看addr[1:0]；字节自然对齐。input_payload在Idle或合法turnover时取新输入，否则取q。req_size_o=bus_function[1:0]；write data按addr[1:0]*8左移，write mask为1/3/f左移，读req_mask_o=0。读回用原addr_q移位，fn0/1符号扩展byte/half，fn2 word，fn4/5零扩展。Store的value为0，raw_value另留原32-bit总线值。成功响应时cause_o仍可能输出5/7，只有fault_o=1才有异常含义；tval_o总取原addr_q，不凭cause或data电平推断完成。

## 状态机（当前T048整合后源码）

~~~mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Holding: 内部接受且非对齐
    Idle --> WaitResponse: 内部接受且native同沿接受
    Idle --> Send: 内部接受但尚未native接受
    Send --> WaitResponse: 授权后native接受
    Send --> Idle: 匹配kill（未接受）
    WaitResponse --> Holding: rsp接受且done背压
    WaitResponse --> Idle: 完成消费或discard排空
    WaitResponse --> WaitResponse: success交接且新native接受
    WaitResponse --> Send: success交接且新native未接受
    WaitResponse --> Holding: success交接的新请求非对齐
    Holding --> Idle: 完成消费或匹配kill
~~~

Idle捕获请求并清discard/fault/value；自然非对齐只生成自身Holding cause4(load)/6(store)，不发bus。Send保持payload、等authorized和bus ready；WaitResponse的rsp_ready_o为非reset且该状态，与done_ready独立，响应空间已预留；Holding输出稳定直到消费或kill，不再接下一项。

## 交接资格与写优先级

turnover精确为WaitResponse && rsp_valid_i && !rsp_error_i && !discard_q && !kill_match && done_ready_i。ready_o仅Idle或turnover，且非reset、incoming Owner没有被同拍kill。turnover本身不要求新valid；只有turnover && valid_i && ready_o才执行always_ff末尾的新payload覆盖。

同沿旧完成输出仍全来自q与旧rsp：done_owner_o=owner_q、tval_o=addr_q、incoming_done选择旧write_q/function_q。末尾新捕获的NBA覆盖旧完成分支对state/value/fault等赋值，沿后只保留新请求；若它尚未authorized/native-ready则锁存Send。不能把incoming owner或addr直接送旧done。

## 完整周期样例：旧Load A与新Store B交接

这是独立LSU协议/TB的背压演练，不是当前CPU逐拍记录：集成CPU把done_ready_i绑1，因此E2–E4的Holding用于验证模块保留接口。假定A已native接受、当前WaitResponse，A/B不同Owner，B已经上游年龄授权；表中事件均采样沿前信号。

| 沿/阶段 | 沿前值与判据 | 该沿事件 | 沿后状态 |
|---|---|---|---|
| E0 | Idle，valid A，authorized=1，bus ready=1 | A内部与native同时accept，owner_q锁存A | WaitResponse(A) |
| E1 | rsp A success；done_ready=1；valid B；bus ready=1 | done/value/tval属于A；B内部/native各接受一次 | WaitResponse(B)，A不再占q |
| E2 | rsp B success，done_ready=0 | 接B响应、value_q=0、raw_q/fault_q保存；不能交接C | Holding(B) |
| E3 | done_ready=0 | 不消费，不发新store | Holding(B)，payload稳定 |
| E4 | done_ready=1 | 完成B一次 | Idle；下一拍才允许新内部accept |

变体：E1的B未authorized或bus ready=0，则沿后Send(B)，A仍已完成；B非对齐则Holding(B)且无B bus接受。A error时禁止E1交接，仍按旧Owner输出cause5/7，由CPU精确Trap决定后续。

## 异常、kill和复位

WaitResponse匹配kill会置discard，继续收旧rsp并丢弃；kill与rsp同沿也不送done。已接受store处于WaitResponse再被kill是非法上游年龄行为，guard直接拒绝；error写零效果由下游保证，LSU不能回滚已经发生的非法副作用。错Owner响应有guard，不能只比data相同。

同步rst_i清全部q并Idle，前提为平台quiesce已排空；不能通过裸reset吞旧rsp。req地址/数据在无valid时可为无关值，必须按接受资格解释。当前CPU kill_i=0、done_ready_i=1，所有同步D fault仍须完成并归原slot，不能cancel它自身。

## 测试设计与风险边界

tb_lsu检查延迟授权、对齐/扩展/mask、背压、holding和取消；tb_lsu_turnover检查旧done/新Owner独立、error禁止替换、未授权新store和非对齐；tb_lsu_vendor_turnover在真实共享RAM检查I/D碰撞、独立字面数据、物理store次数/错误零效果和接受store取消负例。调整req/done旁路还须原错误路径、独立ISS和新PDS路径，不以缩短FSM代码判性能。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module lsu(
 input wire clk_i,rst_i,valid_i,write_i,authorized_i,kill_i,
 input wire [2:0] owner_i,function_i,kill_owner_i,
 input wire [31:0] addr_i,data_i,
 output wire ready_o,done_o,busy_o,fault_o,
 input wire done_ready_i,
 output wire [2:0] done_owner_o,
 output wire [31:0] value_o,tval_o,raw_value_o,
 output wire [4:0] cause_o,
 output wire req_valid_o,req_write_o,
 input wire req_ready_i,
 output wire [31:0] req_addr_o,req_data_o,
 output wire [3:0] req_mask_o,
 output wire [1:0] req_size_o,
 output wire [2:0] req_owner_o,
 input wire rsp_valid_i,rsp_error_i,
 output wire rsp_ready_o,
 input wire [2:0] rsp_owner_i,
 input wire [31:0] rsp_data_i
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_lsu_turnover.sv](../../../tb/core/tb_lsu_turnover.sv)。
- 测试/入口：[tb/core/tb_lsu.sv](../../../tb/core/tb_lsu.sv)。
- 测试/入口：[tb/platform/tb_lsu_vendor_turnover.sv](../../../tb/platform/tb_lsu_vendor_turnover.sv)。
- 测试/入口：[scripts/verify_issue_candidate.py](../../../scripts/verify_issue_candidate.py)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T008/case-20261016T161749414940Z-b6a32169/result.json)。T049同源码Vendor/stalls/Spike单程序集成smoke（57退休/1Trap/6访存）；不证明本单元所有边界或参数均通过。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。
- 本轮没有重跑T048专项或新PDS；上游年龄与下游零效果保证是正确性前提，不由模块文档证明。
