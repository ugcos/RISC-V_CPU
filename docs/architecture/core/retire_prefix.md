# retire_prefix — WB合法退休前缀与同步fault选择

**2026-10-17 / IMPLEMENTED；单元72项矩阵检查PASS，整核逐拍待收尾。**

RTL计划位置：rtl/core/retire_prefix.sv。正式FR-007 FR-015，C0 C5 C10 见[契约](../../../specs/003-cpu-architecture/contracts/core.md)。

<a id="design"></a>

## 边界和职责

输入WB L0/L1的valid、done、fault各2位，pc[2]各32、cause[2]各5、tval[2]各32。输出本沿合法退休前缀retire_valid[1:0]、blocked、partial_fault、sync_trap、trap_pc/cause/tval各32及retire_count[1:0]。不接retirement_t、不写RF、不清流水、不处理IRQ/MRET/CSR；cpu保留原同沿优先级。

## 顺序、异常和周期

按L0再L1：invalid跳过；valid且fault时，若此前count=0则sync_trap=1并返回该槽PC/cause/tval，否则partial_fault=1；两者均阻断后缀。非fault但未done也阻断；有效完成无fault则资格位置1、count递增。L0无效时L1可独立退休，与原循环一致；有L0 fault/未完成时L1不能越过。

~~~mermaid
flowchart LR
    W[WB complete valid done fault] --> P[L0 -> L1 prefix scan]
    P --> V[retire_valid/count]
    P --> B[blocked/partial_fault]
    P --> T[首同步fault字段]
    V --> C[cpu payload/RF/global event]
~~~

无状态/clk/reset；纯组合无新增周期。blocked/partial_fault用于顶层后续空间决策；partial fault保留年轻fault待下一拍精确报告。IRQ资格和MRET仍独立由cpu/CSR协调。未知输入维持原procedural if语义，不能用二态转换伪造安全性。

## 验证计划与限制

独立矩阵覆盖两槽invalid/done/fault、前缀阻断、partial fault、L0 invalid/L1有效、trap字段和X边界；错误DUT及比较器负例。集成比较原核逐拍退休、Trap、Owner和q/d，并跑控制/ISS；不以矩阵代替整核/PDS。后续新P&R另门，不授板验资格。

## 实际接口摘录

<!-- interface -->
~~~systemverilog
module retire_prefix (
    input  logic [1:0]  wb_valid_i,
    input  logic [1:0]  wb_done_i,
    input  logic [1:0]  wb_fault_i,
    input  wire  [31:0] wb_pc_i [2],
    input  wire  [4:0]  wb_cause_i [2],
    input  wire  [31:0] wb_tval_i [2],
    output logic [1:0]  retire_valid_o,
    output logic       blocked_o,
    output logic       partial_fault_o,
    output logic       sync_trap_o,
    output logic [31:0] trap_pc_o,
    output logic [31:0] trap_cause_o,
    output logic [31:0] trap_tval_o,
    output logic [1:0]  retire_count_o
);
~~~

<a id="verification"></a>

## 测试与证据

- `tb/core/tb_retire_prefix.sv`：72项矩阵与3类X边界；错误实现和损坏期望均按RETIRE mismatch拒绝。
- `tb/core/tb_cpu_modular_equivalence.sv`：冻结原核逐周期比较退休、Trap、Owner、q/d及总线；控制12项和ISS另门。
- 新鲜T053结果会记录在本目录；纯策略通过不代表完整特权/板级资格。

## 当前验证与限制

72项矩阵与X边界通过；单元期望采用分类拒绝表，与DUT的顺序循环分开。冻结原核16组程序/配置逐拍对照加故意损坏比较输入负例通过，共6,677个有效周期检查。原12项控制门通过（含当前配置Vendor/Spike与Owner/partial/fault/IRQ/reset/CSR）。

- [矩阵GREEN](../../evidence/rtl/T053/20261016T185032258520Z-bc8aad9e/result.json)
- [原核逐拍矩阵](../../evidence/rtl/T053/retire-prefix-20261017-01/prefix-equivalence/result.json)
- [控制/独立参考](../../evidence/rtl/T053/retire-prefix-20261017-01/integrated-control/result.json)

格式收尾只规范重复CR/空白，验收逐项比较实际仿真快照与当前源去普通空白后的内容；结构变化已经真实仿真。本边界尚无新完整49项ISA或PDS/板验资格，T048仅属于冻结旧构建。
