# csr_file — M模式CSR、计数器和Trap/IRQ状态更新

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/core/csr_file.sv](../../../rtl/core/csr_file.sv)。
- 正式需求：FR-005 FR-006 FR-008 FR-013 FR-015；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C5，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#csr)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 位置和时钟边界

cpu.u_csr只连接原WB L0串行指令：valid_i是CSR访问，commit_i来自retire[0].valid且KindCsr；address_i12/function_i3/source_i32给旧值value_o32与illegal_o。Trap/MRET是另行控制输入，不能由CSR读valid推断已写。retire_count_i2为0/1/2，time_i64为平台外部观察，三机器IRQ各1位。TrapEntry默认0x100，板实例传0x80000100。

## 实际CSR与写掩码

| 地址 | 返回值/寄存器 | 写语义 |
|---|---|---|
| 0x300 mstatus | 0x1800或MIE[3]/MPIE[7] | 只更新mie_q/mpie_q；MPP固定M |
| 0x301 misa / 0x310 mstatush | 0x40001100 / 0 | 合法写忽略，固定WARL |
| 0x304 mie | enables_q32 | updated & 0x888 |
| 0x344 mip | pending32来自IRQ输入 | 写忽略，非软件pending latch |
| 0x305 mtvec | mtvec_q32 | 低2位清0，只有Direct |
| 0x320 mcountinhibit | inhibit_q[2:0] | 仅CY/IR（mask101） |
| 0x340 mscratch | scratch_q32 | 任意32位 |
| 0x341 mepc | epc_q32 | 低2位清0，IALIGN32 |
| 0x342 mcause | cause_q32 | 软件写经legal_cause合法化 |
| 0x343 mtval | tval_q32 | 任意32位 |
| 0xB00/B80 mcycle，0xB02/B82 minstret | cycle_q/instret_q64低/高半 | 软件写对应半，保留另一半沿前值 |
| 0xC00/C80、C02/C82 | cycle/instret别名 | RO，写意图非法 |
| 0xC01/C81 | time_i低/高半 | RO，不在本模块计数 |
| 0xF11..F15 | 0 | RO标识存在，不写 |
| B03..B1F、B83..B9F、323..33F、C03..C1F、C83..C9F | 实现为存在且读0的HPM/event范围 | machine范围写忽略；C* RO写非法 |

其余地址exists=0。legal_cause允许同步0..7/11或机器IRQ 0x80000003/07/0b，其余软件写合法化为0；trap_i写入外部cause不走此函数，CPU须只生成实现cause。

## CSR命令和写意图

function_i[1:0]=1写、2置位、3清位；updated基于沿前value_o和source_i。write_intent=(low2==1)||source_nonzero_i；illegal=valid &&（不存在、low2=0或RO地址有写意图）。write_fire=valid && commit && write_intent && !illegal。

source_nonzero_i是CPU从指令rs1/uimm索引!=0生成，不是source_i数据!=0。CSRRW即使source=0也有写意图，CSRRS/RC用x0则只读；读旧值和写新值分开。未提交CSR可组合读/报illegal，不能更新状态。

## 计数、Trap/MRET与优先级

每非reset沿先按旧inhibit_q计cycle+1和instret+retire_count，再软件write_fire覆盖相应状态，随后mret_i，最后trap_i。该源码非阻塞赋值顺序意味着：软件写计数半会覆盖该拍整项自增；写inhibit当沿仍用旧抑制值；Trap比MRET更后赋MIE/MPIE/EPC/cause/tval。

~~~mermaid
flowchart LR
    READ[沿前CSR状态 + address] --> OLD[value_o / exists]
    OLD --> UPDATE[write/set/clear updated]
    UPDATE --> COMMIT[write_fire 合法且退休]
    IRQ[三IRQ输入 + enables_q + mie_q] --> QUAL[irq_o / irq_cause_o]
    TRAP[trap_i PC/cause/tval] --> NEXT[最终寄存器更新]
    COMMIT --> NEXT
    MRET[mret_i] --> NEXT
~~~

| E前事件 | E沿更新 | E后软件可见 |
|---|---|---|
| 正常退休2条且IR未抑制 | instret_q+=2 | 计2，不按group计1 |
| write mcycle low | 覆盖low，high取旧high | 不是加1后再写low |
| trap_i | mpie_q<=旧mie_q；mie_q<=0；epc对齐；cause/tval保存 | M-mode handler Direct mtvec |
| mret_i | mie_q<=mpie_q；mpie_q<=1 | 资格从新状态重评估 |

trap与MRET/有效CSR写同沿是上游禁止的组合，仿真guard拒绝，不能把代码后赋优先级当可随意并发的架构承诺。

## IRQ、复位与限制

pending[11/7/3]分别external/timer/software输入；irq_o=mie_q && |(enables_q & pending)，cause优先MEI11→MSI3→MTI7。无irq时irq_cause_o默认7无效，必须按irq_o资格采样。CPU在干净边界受理；本模块不决定排空或mepc边界，详见[cpu控制](cpu_control.md#trap)。

同步rst_i清enable、MIE/MPIE、scratch/EPC/cause/tval、inhibit、计数；mtvec按TrapEntry对齐。无独立stall/flush；未退休写用commit屏蔽。板级三IRQ绑0，无CLINT/PLIC/完整OS移植。tb_csr_file扫描4096地址/写意图/RO、WARL、计数覆盖和IRQ优先；整核IRQ+错误、CSR后受理必须另跑system/control TB。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module csr_file #(parameter logic [31:0] TrapEntry=32'h100)(
 input wire clk_i,rst_i,valid_i,commit_i,source_nonzero_i,trap_i,mret_i,
 input wire [11:0] address_i,
 input wire [2:0] function_i,
 input wire [31:0] source_i,trap_pc_i,trap_cause_i,trap_tval_i,
 input wire [1:0] retire_count_i,
 input wire [63:0] time_i,
 input wire irq_software_i,irq_timer_i,irq_external_i,
 output logic [31:0] value_o,trap_vector_o,exception_pc_o,
 output wire illegal_o,irq_o,
 output wire [4:0] irq_cause_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_csr_file.sv](../../../tb/core/tb_csr_file.sv)。
- 测试/入口：[scripts/verify_system_increment.py](../../../scripts/verify_system_increment.py)。
- 测试/入口：[tb/core/tb_cpu_control.sv](../../../tb/core/tb_cpu_control.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T008/case-20261016T161749414940Z-b6a32169/result.json)。T049同源码Vendor/stalls/Spike单程序集成smoke（57退休/1Trap/6访存）；不证明本单元所有边界或参数均通过。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。
