# wb_retirement — WB退休记录、RF写回与连续边界

**2026-10-17 / IMPLEMENTED；18,432项单元检查PASS，整核资格按T054结果。**

RTL计划：rtl/core/wb_retirement.sv。FR-003 FR-007 FR-015，C0 C2 C5 C10 C11 见[正式契约](../../../specs/003-cpu-architecture/contracts/core.md)。本单元复用[retire_prefix](retire_prefix.md#design)，不改年龄政策。

<a id="design"></a>

## 输入与输出职责

wb_i[2]是451位pipeline_slot_t，和旧cpu.slot_t完全同位序布局。输入order_i64/boundary_i32；输出retirement_t[2]、write_enable2、write_addr[2]各5、write_data[2]各32、count2、order_o64/boundary_o32、blocked/partial_fault及首同步trap字段32。无clk/reset/valid-ready或内部状态。

## 数据通路与优先级

先prefix按WB年龄产生有效退休位；对每个合法槽构造pc/insn/next_pc和访存记录，order从order_i开始按前缀内计数递增。dec.write_rd为0则rd=0，rd=0则value=0和write_enable=0；否则value=result。非退休槽的trace/写回输出全0。

Load mem_rmask按function3[1:0]为byte/half/其他word，再左移address[1:0]并截为4位。Store相同生成mem_wmask、b按byte偏移左移输出mem_wdata；mem_addr/raw_read随记录复制。该单元不接受Store请求，也不因trace产生副作用。自然对齐/异常已由LSU/complete确认，不在此擅自改mask政策。

最后一个实际退休槽的next_pc覆盖boundary_o；无退休保持boundary_i。order_o=order_i+count。partial fault当沿仍只提交老合法槽；同步trap字段来自prefix。CPU用这些输出清已退休wb_d.valid，之后按原IRQ/MRET/kill优先级覆盖boundary/流水，不由此模块抢占。

## 周期与验证计划

E前wb_complete决定组合trace和RF写；E沿RF、order_q、boundary_q按原规则登记。无新拍、队列或接受。原槽在WB保持时本模块仍随合法完成事件变化。测试需独立检查单/双退休、partial fault、阻断、x0、load/store掩码与偏移、order溢出、layout及原核逐拍。语义/文档成功不替代完整ISA/PDS/板验。

## 实际接口摘录

<!-- interface -->
~~~systemverilog
module wb_retirement (
    input  wire cpu_types_pkg::pipeline_slot_t wb_i [2],
    input  logic [63:0] order_i,
    input  logic [31:0] boundary_i,
    output cpu_types_pkg::retirement_t retire_o [2],
    output logic [1:0] write_enable_o,
    output logic [4:0] write_addr_o [2],
    output logic [31:0] write_data_o [2],
    output logic [1:0] retire_count_o,
    output logic [63:0] order_o,
    output logic [31:0] boundary_o,
    output wire blocked_o,
    output wire partial_fault_o,
    output wire sync_trap_o,
    output wire [31:0] trap_pc_o,
    output wire [31:0] trap_cause_o,
    output wire [31:0] trap_tval_o
);
~~~

<a id="verification"></a>

## 测试与证据

`tb/core/tb_wb_retirement.sv`独立byte-lane构造检查mask/store数据、64位order溢出、x0抑制、9类Kind/8类function/4偏移和两槽valid/done/fault矩阵，共18,432项；`tb/core/tb_cpu_modular_equivalence.sv`原核逐拍另门。prefix的X/异常政策由其独立专项与整核控制覆盖，本数据通路的矩阵是已知输入范围，不称所有X穷举。

~~~mermaid
flowchart LR
    W[WB complete两槽451位] --> P[retire_prefix年龄资格]
    W --> T[退休记录字段/byte lanes]
    P --> T
    O[order_q/boundary_q] --> T
    T --> R[retirement_t双槽]
    T --> RF[RF write enable/addr/data]
    T --> N[order/boundary next]
    P --> G[cpu同步Trap/partial/global协调]
~~~

| E前WB情况 | 本拍输出 | E沿顶层动作 |
|---|---|---|
| 两合法done槽 | 两trace，order与order+1 | RF双写，WB释放，order+2 |
| 老成功/年轻fault | 仅老trace，partial=1 | 老槽退休，年轻保留下一拍Trap |
| 老未done/年轻完成 | 无trace | 两槽保持，年轻不能越过 |
| 无退休 | 输出trace/写回0，boundary/order保持 | 不产生退休副作用 |

无valid input总线协议；wb_i是当前complete快照。复位通过cpu清q、RF不复位x1..31，不能给本模块增加时钟/复位树。资源/时序须当前源实际PDS，不借T048位流资格。
