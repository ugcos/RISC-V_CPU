# fetch_unit — 带预留信用与旧请求排空的I64前端

**核对日期：2026-10-17。IMPLEMENTED；T059相关局部、整核、独立参考与100H时序已验证；正式十秒与实板另门。**

- RTL：[rtl/core/fetch_unit.sv](../../../rtl/core/fetch_unit.sv)。
- 正式需求：FR-001 FR-006 FR-010 FR-021 FR-022；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C1，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#fetch)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 职责与配置

cpu.u_fetch向native I64端口发8-byte对齐请求，缓冲两个32-bit word供双译码。参数Blocks默认2、Outstanding默认1、UseConsumeCredit默认1、RefillOnFlush默认0、BootPc默认0；合法组合仅(2,1)、(4,1)、(4,2)，BootPc需4-byte对齐。cpu实际覆写Blocks=FetchBlocks（默认4）、Outstanding=1、UseConsumeCredit=0、RefillOnFlush=1，不能把独立N2资格套到当前核。

## 结构和寄存器

~~~mermaid
flowchart LR
    PC[next_pc_q + prediction] --> CREDIT[信用/ID选择]
    CREDIT --> REQ[native req addr/id]
    REQ --> P[pending/discard + 地址/预测元数据]
    RSP[64-bit rsp + word errors] --> P
    P --> Q[queue_q 每word PC/insn/error/predicted_next]
    Q --> ID[word 0/1]
    ID --> C[consume 0/1/2]
    C --> Q
~~~

| 状态 | 宽度/容量 | 含义 |
|---|---|---|
| queue_q | Words=2*Blocks个word_t | pc/insn/predicted_next各32、error1 |
| head_q/tail_q | $clog2(Words) | 环指针，不以PC排序 |
| count_q | $clog2(Words+1) | 已入队word数 |
| pending_q/discard_q/skip_q | 各2位 | 物理ID待返、需丢弃、跳过低word |
| address_q[2]/target_q[2] | 每项32 | 请求原地址/预测目标 |
| predicted_q/position_q | 各2位 | 对应ID的预测有效和槽位 |
| next_pc_q | 32 | 下一查询PC，accept后才改变 |
| allocate_id_q/expected_id_q | 各1 | N2交替分配与有序响应检查 |

I请求addr32/id1/valid/ready；响应data64/id1/error2/valid/ready；输出word_valid/error各2，word_pc/insn/next[2]各32。consume_i[1:0]是数量0..2，不是mask。

## 信用、请求与预测保存

used=count_q-(UseConsumeCredit?consume_i:0)+2*popcount(pending_q)，只有used+2<=Words且目标ID未pending才申请。N1的pending_d允许旧response回收与新accept同沿；N2用allocate_id_q交替，响应必须expected_id_q顺序。discard仍占信用；有discard未排空时暂停新request，避免epoch回绕。

req_addr_o清next_pc低3位；skip保存原PC bit2。从上word开始时仍物理读完整64位，但只入队upper。accept时捕获predict_taken/slot/target；低word预测taken则不入队upper，upper预测taken则低word顺序后继、upper后继target。元数据随请求ID到word，不能从实时预测器补回旧响应。

## 周期表：响应、消费和Flush

| 沿前事件 | 组合next-state | 沿后可见 |
|---|---|---|
| req_valid && req_ready | pending_d[id]=1、保存地址/预测、nextPC+8或target | 新请求身份登记 |
| rsp_valid && rsp_ready且pending | pending清，按skip/预测入1/2word | word仅从登记FIFO输出，无rsp→ID直通 |
| consume_i=1/2且非flush | head/count前缀扣除 | 按数量移动 |
| flush与旧response同沿 | 先清返回ID，再清FIFO/重定向、discard_d=pending_d | 同沿旧数据不入队；剩余旧ID继续drain |
| stop_i=1 | 禁新native request，不清FIFO/pending | 老响应仍可接收 |

rsp_ready_o=!rst_i，依靠预留空间而非ID是否停顿保证可接收。flush屏蔽word_valid并清queue，redirect必须IALIGN32；未知/重复响应、过量consume、环指针/信用关系错误均有guard。drained_o仅pending_q==0，不表示FIFO空；cpu quiesce在空pipeline后另flush掉未issue word。

## 复位与限制

同步rst_i清FIFO/指针/ID/预测元数据并nextPC=BootPc；前提是平台没有未排空旧响应，不能把运行中裸reset当取消机制。native未接受request允许stop/flush撤销；未来AXI桥必须独立保持已置VALID，不得直接复用这一例外。

TB覆盖2/4块配置、word错误/PC、backpressure、K1连续流、N2有序、half-block信用和flush交接。没有乱序响应重排器、Cache或C指令拼接。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module fetch_unit #(parameter integer Blocks=2, Outstanding=1,
    parameter bit RefillOnFlush=0,
    parameter bit UseConsumeCredit=1,
    parameter logic [31:0] BootPc=0)(
    input wire clk_i,rst_i,flush_i,stop_i,
    input wire [31:0] redirect_pc_i,
    output logic req_valid_o,
    input wire req_ready_i,
    output logic [31:0] req_addr_o,
    output logic req_id_o,
    input wire rsp_valid_i,rsp_id_i,
    output logic rsp_ready_o,
    input wire [63:0] rsp_data_i,
    input wire [1:0] rsp_error_i,consume_i,
    input wire predict_taken_i,predict_slot_i,
    input wire [31:0] predict_target_i,
    output wire [31:0] predict_pc_o,
    output logic [1:0] word_valid_o,word_error_o,
    output logic [31:0] word_pc_o[2],word_insn_o[2],word_next_o[2]
    ,output wire drained_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_fetch_unit.sv](../../../tb/core/tb_fetch_unit.sv)。
- 测试/入口：[tb/core/tb_fetch_conflicts.sv](../../../tb/core/tb_fetch_conflicts.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T008/case-20261016T161749414940Z-b6a32169/result.json)。T049同源码Vendor/stalls/Spike单程序集成smoke（57退休/1Trap/6访存）；不证明本单元所有边界或参数均通过。
- T049文档审查轮只交叉读取；本轮T059已按下节证据执行相关真实专项、整核/独立参考与100H PDS，验证边界以C16和本轮记录为准。
- Outstanding参数组合的TB源码不能单独授予每个频率/适配器的L/K物理资格。


## T059登记Flush补取（IMPLEMENTED / 局部与整核VERIFIED）

RefillOnFlush默认0保持原TB政策，cpu显式启用1，仅支持Outstanding=1（非法N2组合在initial报错）。`request_pc`在登记`flush_i`周期选`redirect_pc_i`，否则选`next_pc_q`；`predict_pc_o`与请求选同一PC。predictor仍沿前query读旧训练态，接口不变。

当flush有效，先消费旧response并清其pending，再清FIFO、置剩余pending为discard；信用只计剩余pending，`has_discard=|pending_d`。只有所有旧ID都排空、未reset/stop、地址对齐、ready成立时才可接受新请求，正常保存address/skip/predicted/position/target，新ID只在该沿登记。旧response即使同沿返回也不入队；新response后续才能入队。未返回旧请求、请求背压、stop与连续flush均不会丢失事务；AXI桥保持VALID的责任仍独立。

| 相对真实EX Redirect | 当前CPU动作 |
|---|---|
| E0 | 原EX按年龄纠错，登记flush_q/flush_pc_q与年轻kill，未改变全局路径 |
| E1 | flush输入有效、FIFO旧word不可issue；旧response排空后可接受登记目标请求 |
| E2 | 新响应登记入FIFO，无rsp→ID组合直通 |
| E3 | 正确目标首次Issue；原策略为E4 |

真实CoreMark5704次恢复均4→3拍；可变延迟下若旧请求尚未排空则等待，不能承诺每次3拍。[定向](../../../tb/core/tb_fetch_refill.sv)覆盖延迟旧response、同沿旧rsp/新req、上word起始、stop/reset/背压；[随机记分板](../../../tb/core/tb_fetch_refill_random.sv)对Blocks2/4各3000拍外部队列检查PC/word/error/预测/环绕和延迟drain。旧N1/N2/registered-credit/conflict黄金均保留并重跑。正式C16与[T059证据](../../evidence/rtl/T059/predictor-20261017-01/analysis.md)限定资格，不授新板验或AXI能力。


## T060 关键路径归属核对（无RTL变更）

本模块不生成CPU的`flush_pc_q` CE；`flush_i/redirect_pc_i`来自上游已登记事件。T059原始最差RAM→CE链实际使用D口返回及EX分支/Redirect资格，报告链未经过Fetch。按本轮明确边界停止Fetch RTL候选，不能用本模块改写造成的偶然布局波动宣称结构性优化。三拍补取、pending/discard/FIFO信用与M周转完整保留，当前源与完整退休复现见[T060](../../evidence/rtl/T060/fetch-critical-20261017-01/analysis.md)。
