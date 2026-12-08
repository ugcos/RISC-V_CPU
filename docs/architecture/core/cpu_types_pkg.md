# cpu_types_pkg — 译码与退休载荷的跨模块类型契约

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/core/cpu_types_pkg.sv](../../../rtl/core/cpu_types_pkg.sv)。
- 正式需求：FR-001 FR-015；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C0，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#types)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 消费关系与编译顺序

本package必须在decoder/cpu及导入它的TB之前编译。无时钟、复位、状态机或参数；类型布局是硬件接口，不能按普通文案重排成员。pipeline_slot_t为原cpu.slot_t的451位同布局共享实现类型，cpu保留slot_t别名；无新增状态。另见[cpu控制](cpu_control.md#pipeline)。

## instruction_kind_e与系统编码

instruction_kind_e为logic[3:0]：KindAlu=0、KindBranch=1、KindJal=2、KindJalr=3、KindLoad=4、KindStore=5、KindM=6、KindCsr=7、KindSystem=8。SysEcall/Ebreak/Mret/Fence/FenceI/Wfi为3-bit localparam，依次0..5，decoder与WB必须共同使用。

## packed载荷字段

| 类型/字段 | 宽度 | 实际职责 |
|---|---|---|
| decoded_t.illegal / illegal_tval | 1 / 32 | 不合法资格及Trap报告位型 |
| kind / rs1,rs2,rd | 4 / 每项5 | 路径类别与GPR索引 |
| use_rs1,use_rs2,write_rd,a_pc,b_imm | 每项1 | 源/目的及ALU选择 |
| immediate / alu_op / function3 | 32 / 4 / 3 | 已扩展立即数与运算选择 |
| csr_addr / system_op | 12 / 3 | WB串行CSR/System控制 |
| retirement_t.valid / order | 1 / 64 | 本拍退休资格与单调序号 |
| pc,insn,rd | 32,32,5 | 原PC/编码/架构目的 |
| value,next_pc,mem_addr,mem_rdata,mem_wdata | 每项32 | GPR、解析后控制流及访存记录 |
| mem_rmask,mem_wmask | 每项4 | 对齐后的byte观察 |

decoded_t不是指令完成记录；retirement_t不是完整RVFI：没有Owner、CSR独立写记录或Trap字段。Trap走cpu.trap_o/trap_pc_o/trap_cause_o/trap_tval_o；Owner需内部监视。无C实现固定pc+4，不在类型中虚构length或epoch。

## 更新责任与验证边界

类型无“每拍更新”；cpu在一次合法slot transfer整体复制decoded_t，退休时逐字段填retirement_t。非法/invalid载荷不得只靠位型判断有效。改成员宽度/含义需同步所有实例、TB、独立trace解析，单纯package能编译不能证明序列化正确；tb_decoder检查字段，tb_cpu/ISS检查可见退休行为。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
package cpu_types_pkg;
  typedef enum logic [3:0] {
    KindAlu=0, KindBranch=1, KindJal=2, KindJalr=3, KindLoad=4,
    KindStore=5, KindM=6, KindCsr=7, KindSystem=8
  } instruction_kind_e;
  // Stable 3-bit decoder/WB contract. Keep explicit encodings and field width.
  localparam logic [2:0] SysEcall = 3'd0;
  localparam logic [2:0] SysEbreak = 3'd1;
  localparam logic [2:0] SysMret = 3'd2;
  localparam logic [2:0] SysFence = 3'd3;
  localparam logic [2:0] SysFenceI = 3'd4;
  localparam logic [2:0] SysWfi = 3'd5;

  typedef struct packed {
    logic illegal;
    logic [31:0] illegal_tval;
    instruction_kind_e kind;
    logic [4:0] rs1, rs2, rd;
    logic use_rs1, use_rs2, write_rd;
    logic a_pc, b_imm;
    logic [31:0] immediate;
    logic [3:0] alu_op;
    logic [2:0] function3;
    logic [11:0] csr_addr;
    logic [2:0] system_op; // Sys*: serialized effects become architectural at WB.
  } decoded_t;
  typedef struct packed {
    logic valid;
    logic [63:0] order;
    logic [31:0] pc,insn;
    logic [4:0] rd;
    logic [31:0] value,next_pc,mem_addr,mem_rdata,mem_wdata;
    logic [3:0] mem_rmask,mem_wmask;
  } retirement_t;

    // Exact legacy CPU slot layout; shared only to expose typed unit boundaries.
    typedef struct packed {
        logic valid,done,started,fault;
        logic [2:0] owner;
        logic a_ready,b_ready;
        logic [2:0] a_owner,b_owner;
        logic [31:0] pc,insn,a,b,result,next_pc,predicted_next,address,raw_read;
        logic [4:0] cause;
        logic [31:0] tval;
        decoded_t dec;
    } pipeline_slot_t;
endpackage
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_decoder.sv](../../../tb/core/tb_decoder.sv)。
- 测试/入口：[tb/core/tb_cpu.sv](../../../tb/core/tb_cpu.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T008/case-20261016T161749414940Z-b6a32169/result.json)。T049同源码Vendor/stalls/Spike单程序集成smoke（57退休/1Trap/6访存）；不证明本单元所有边界或参数均通过。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。

T054新增共享pipeline_slot_t：valid/done/started/fault4、owner3、ready2、源Owner6、九个32位数据字段288、cause5/tval32/decoded_t111，合计451位。字段顺序与旧cpu局部定义逐项一致；类型移动本身不移寄存边界，单元bits断言与冻结原核逐拍检查共同验证。
