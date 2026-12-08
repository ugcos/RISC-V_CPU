# cpu — 通用核顶层与五级双槽集成

**核对日期：2026-10-17。IMPLEMENTED；T051结构提取已完成控制门/有界原核对照与ADS映射；新物理/板验资格仍未授予。**

- RTL：[rtl/core/cpu.sv](../../../rtl/core/cpu.sv)。
- 正式需求：FR-001 FR-002 FR-003 FR-004 FR-005 FR-006 FR-007 FR-008 FR-009 FR-010 FR-011 FR-013 FR-014 FR-015 FR-021 FR-023；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C0 C1 C2 C3 C4 C5，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#pipeline)。

<a id="design"></a>

## 顶层边界

本模块是器件无关核。board_top_pg100.u_cpu用native I64/D32接共享RAM，三IRQ端口绑0；TB可接入可控错误/IRQ。核无Cache、AXI桥、DDR或平台时钟原语。五级是IF→ID/Issue→EX→MEM→WB的功能划分，不是每级恰一条或固定5拍指令延迟。

复杂内部逻辑在[cpu_control.md](cpu_control.md#design)逐项展开：

- [Issue/Pairing](cpu_control.md#issue)：允许组合、RAW/WAW、Owner分配和序列化。
- [流水推进/完成](cpu_control.md#pipeline)：ex_complete/mem_complete/wb_complete与原槽保持。
- [Forwarding/源补捕获](cpu_control.md#forwarding)：沿前捕获与Owner匹配，避免RAM反馈长链。
- [Retirement/CSR](cpu_control.md#retirement)：合法前缀、partial fault和架构副作用。
- [Trap/Redirect/IRQ](cpu_control.md#trap)：年龄、注册取消与排空。
- [LSU年龄仲裁](cpu_control.md#memory-age)：WB→MEM→EX请求选择及EarlyMemory限制。

## 参数矩阵与真实覆写

| 参数 | 源默认 | 实现作用/范围 |
|---|---|---|
| BootPc / TrapEntry | 0 / 0x100（logic32） | fetch起点、CSR mtvec reset；板传0x80000000/0x80000100 |
| FetchBlocks | 4 | 传u_fetch.Blocks；Outstanding固定1，UseConsumeCredit固定0 |
| BtbEntries / RasDepth | 16 / 0 | 传predictor；模块guard支持16/32和0/4/8；T048wrapper用32/8 |
| EarlyMemory | 1 | 更老全成功且MEM空时允许EX L0访存；保守退路保留 |
| DeferredOperands | 1 | 未ready源绑定Owner，禁EX producer结果同拍旁路回Issue |
| RegisteredBranchKill | 1 | branch来源用ex_a/ex_b并登记年轻kill；0要求branch/JALR已捕获源且立即抑制flush issue |
| FastMultiply | 1 | M单元注册product直接交付 |
| BranchAluPair / DualIssue | 1 / 1 | 条件branch+ALU与总体L1 Issue开关 |
| PredictionEnable | 1 | 预测查询使能；EX仍核实际nextPC |

参数开关是实现/实验接口，不等于任意组合已资格。当前包参数与源码默认分开记录，禁止跨配置借T048物理结论。

<a id="instances"></a>

## 实例与信号连接

| 实例 | 数量/数据通路 | 控制责任 |
|---|---|---|
| u_fetch | 1；i_req/rsp ↔ fetch_pc/insn/next[2] | consume数量、flush_q/flush_pc_q、stop_fetch |
| u_predictor | 1；predict_pc→taken/slot/target | retire[0]训练、fence_start清表 |
| gen_lane[n].u_decoder / u_alu | 各2 | 组合译码与EX数据通路；不决定Issue/退休 |
| gen_lane[n].u_ex_operands | 各lane1 | [稳定Owner补捕获](ex_operand_capture.md#design)，四个更老WB/MEM producer；无新寄存器 |
| u_retirement | 1；WB complete/order/boundary | [退休数据通路](wb_retirement.md#design)，内部u_prefix年龄政策；产生trace/RF/下一边界，全局事件留cpu |
| u_pairing | 1；双decoded/fetch/source_ok | [配对策略](issue_pairing.md#design)，head_serial/pair_ok/count；接受仍由cpu协调 |
| u_rf | 1；4R/2W | write_enable只来自合法退休 |
| u_sources | 1；6生产者→4源 | Issue前最新写者选择 |
| u_owners | 1；8-bit retain→2个3-bit tag | request=issue_fire、count=issue_count |
| u_m | 1；EX L0 a/b、owner→M结果 | req通过m_valid；rsp_ready=1；m_kill_q登记取消 |
| u_lsu | 1；l_request→D口→l_done | authorized=1、kill=0、done_ready=1，依赖核年龄门 |
| u_csr | 1；WB L0 CSR与Trap/IRQ | csr_commit/mret_event/retire_count |

## 内部载荷和外部接口

slot_t是共享pipeline_slot_t的本地别名，451位原布局不变；其中valid/done/started/fault各1、owner3、a_ready/b_ready各1、a_owner/b_owner各3；pc/insn/a/b/result/next_pc/predicted_next/address/raw_read各32、cause5/tval32与decoded_t整体随EX/MEM/WB双槽搬移。物理槽每级2项，最多6个live；Owner引用另受M/LSU/未捕获源retain，不是ROB。

I请求addr32/id1、response64/error2/id1；D请求addr/data32、write1、mask4、size2、owner3，response32/error1/owner3。每条req/rsp独立valid/ready；sync_o/sync_i不是AXI barrier。time_i64与三IRQ来自平台，retire_o[2]是retirement_t数组，trap_*另行报告，不是完整RVFI。

## 复位、停机和可观察行为

同步rst_i清EX/MEM/WB、order_q、boundary_q=BootPc、flush/branch_kill/m_kill寄存；子模块各自复位，RF x1..31无reset。quiesce_i停新Issue/取指，让老工作继续完成；pipeline空后flush前端，quiescent_o还要求M/LSU不busy和fetch_drained。它不是“所有存储阵列清空”或外部协议可任意丢响应。

## 集成验证

tb_cpu在实际总线接受/响应、slot身份和退休边界独立检查；tb_cpu_control/tb_cpu_cancel_boundary故意构造同沿年龄和partial fault。run_cpu --iss逐退休/访存与独立Spike比较。叶级ALU或owner PASS不能替代本模块整核门，组合环/高扇出风险还需实际PDS。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module cpu #(
  parameter logic [31:0] BootPc=0,TrapEntry=32'h100,
  parameter integer FetchBlocks=4,
  parameter integer BtbEntries=16,RasDepth=0,
  parameter bit EarlyMemory=1,
  parameter bit DeferredOperands=1,
  parameter bit RegisteredBranchKill=1,
  parameter bit FastMultiply=1,
  parameter bit BranchAluPair=1,
  parameter bit DualIssue=1,
  parameter bit PredictionEnable=1
)(
  input wire clk_i,rst_i,quiesce_i,
  output wire quiescent_o,
  output wire i_req_valid_o,
  input wire i_req_ready_i,
  output wire [31:0] i_req_addr_o,
  output wire i_req_id_o,
  input wire i_rsp_valid_i,
  output wire i_rsp_ready_o,
  input wire [63:0] i_rsp_data_i,
  input wire [1:0] i_rsp_error_i,
  input wire i_rsp_id_i,
  output wire d_req_valid_o,
  input wire d_req_ready_i,
  output wire [31:0] d_req_addr_o,d_req_data_o,
  output wire d_req_write_o,
  output wire [3:0] d_req_mask_o,
  output wire [1:0] d_req_size_o,
  output wire [2:0] d_req_owner_o,
  input wire d_rsp_valid_i,
  output wire d_rsp_ready_o,
  input wire [31:0] d_rsp_data_i,
  input wire d_rsp_error_i,
  input wire [2:0] d_rsp_owner_i,
  output wire sync_o,
  input wire sync_i,
  input wire [63:0] time_i,
  input wire irq_software_i,irq_timer_i,irq_external_i,
  output cpu_types_pkg::retirement_t retire_o[2],
  output wire trap_o,
  output wire [31:0] trap_pc_o,trap_cause_o,trap_tval_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_cpu.sv](../../../tb/core/tb_cpu.sv)。
- 测试/入口：[tb/core/tb_cpu_control.sv](../../../tb/core/tb_cpu_control.sv)。
- 测试/入口：[tb/core/tb_cpu_cancel_boundary.sv](../../../tb/core/tb_cpu_cancel_boundary.sv)。
- 测试/入口：[scripts/run_cpu.py](../../../scripts/run_cpu.py)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T008/case-20261016T161749414940Z-b6a32169/result.json)。T049同源码Vendor/stalls/Spike单程序集成smoke（57退休/1Trap/6访存）；不证明本单元所有边界或参数均通过。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。

T058仅在u_predictor启用StrongAllocate=1；现有五级/Owner/Load与Store年龄/退休/异常边界不变。C15及预测器手册解释启发式，T056 Lane1 Load仍未安装；正式长时与新板级镜像资格独立。


## T059局部参数连接

u_fetch增加`.RefillOnFlush(1)`，u_m增加`.ResultTurnover(1)`；只有两个实例常量开关，CPU外部端口、流水级、ex_move/retire/Owner/LSU/异常优先级均不变。u_predictor仍为T058 StrongAllocate=1单slot，未安装DualSlot。前端登记redirect交接与M旧/新Owner沿行为由对应模块手册和正式C16管理，性能/物理资格见[T059](../../evidence/rtl/T059/predictor-20261017-01/analysis.md)。


## T060 时序责任边界（RTL未改）

原始布局最差链从RAM的B/D口，经LSU读数据处理、完成值与Owner绑定旁路、EX分支比较、actual_next与predicted_next比较，到`flush_fetch`驱动的`flush_pc_q` CE；并不经过u_fetch。`flush_pc_q`的使能来自本模块`if(flush_fetch)`，Fetch只消费已经登记的flush_q/flush_pc_q。不能因寄存器名称包含flush就修改Fetch FIFO/信用/排空逻辑。完整逐节点/源码映射与同条件复现见[T060证据](../../evidence/rtl/T060/fetch-critical-20261017-01/analysis.md)。后续若另授权，建议只研究已登记Redirect输出单元的valid/载荷/CE边界，先证明invalid周期保持载荷是否必要，再评估时序；本轮不实施，不改变年龄、Trap/IRQ/FENCE.I或三拍恢复。


## T061 Registered Redirect登记单元（IMPLEMENTED / VERIFIED）

flush_q每非reset沿采样flush_fetch，flush_pc_q每非reset沿采样redirect_pc；reset为0/BootPc。唯一payload读者u_fetch在flush_q=1才消费，RefillOnFlush请求选路与保存next_pc也受同一valid限定，invalid载荷无背压或跨周期义务。C17只取消payload条件登记，不触碰flush_fetch与redirect_pc生成或其他模块；已登记的valid/有效PC对应采样沿保持不变，三拍恢复不变。

| 采样沿条件 | 沿后flush_q | 沿后flush_pc_q | 消费义务 |
|---|---|---|---|
| rst_i=1 | 0 | BootPc | 排空复位契约不变 |
| flush_fetch=1 | 1 | 同沿redirect_pc | Fetch消费该事件；stop/旧ID可阻止请求但目标存入next_pc |
| flush_fetch=0 | 0 | 同沿redirect_pc（不保证历史目标） | 无有效事件，Fetch不得使用该payload |
| 连续flush_fetch=1 | 连续为1 | 每沿各自PC | 不合并、不重试旧payload，保持原事件优先级 |

形式推理是受valid限定的归纳关系，不要求内部invalid位全等；[原核逐周期测试](../../../tb/core/tb_cpu_redirect_equivalence.sv)仍比较完整外部握手/有效总线、Owner、全部流水槽、有效退休和每次valid/payload，只排除明确无消费的payload周期。候选物理使原CE最差路径转移到payload数据选择端：全设计WNS+0.070→+0.410ns、16→14级、LUT少10，FF/DRM/APM不变；这是两次同条件布局，不是跨seed裕量证明。完整边界/源码身份/原始日志见[T061](../../evidence/rtl/T061/redirect-register-20261017-01/analysis.md)与正式C17；正式十秒/实板、mtval独立限制不变。


## T063预测器实例参数

u_predictor增加`.Ways(2)`，BtbEntries仍是总项数（板配置32即16set×2），StrongAllocate=1/RasDepth8保持。仅常量连接，CPU控制/Fetch/Owner/异常/退休/已采纳T061登记语句无改动；表组织与资格由预测器手册及C18维护。
