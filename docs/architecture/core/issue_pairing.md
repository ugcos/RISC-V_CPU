# issue_pairing — 非对称双槽Issue配对策略

**2026-10-17 / IMPLEMENTED；单元2,680检查PASS，整核资格待本任务实测。**

RTL计划位置：rtl/core/issue_pairing.sv；正式FR-002 FR-003 FR-007 FR-014，C0 C2 C9 见[契约](../../../specs/003-cpu-architecture/contracts/core.md)。本手册解释已批准政策的组合实现；真正Issue接受仍由[cpu控制](cpu_control.md#issue)决定。

<a id="design"></a>

## 边界与接口

输入两个decoded_t、fetch_valid/error各2位、fetch_pc/next各2项32位、issue_source_ok4位；参数DualIssue与BranchAluPair各1bit默认1。head_serial输出L0 CSR/System属性，pair_ok输出配对资格，issue_count[1:0]只给Owner所需数量；无clk/reset、状态机、Owner分配或独立ready/valid协议。

## 决策与优先级

L1必须有效且非取指/译码错误、KindAlu、源2/3均可用。PC1须等PC0+4且预测next0=PC1；L0不能错误/串行，类别仅ALU/Load/Store/M或BranchAluPair允许的Branch。L0写非零rd时，L1任一实际使用源读该rd构成RAW，L1写相同rd构成WAW；无论初始资格怎样，冲突最终清pair_ok。L0不写或rd=x0不形成冲突。L0读、L1写同rd（WAR）允许，源捕获/Owner绑定保证老值。

该单元不检查fetch_valid0：旧全局接受门已检查，invalid0时pair/count仍可能有组合值，不能把count当已发射。head_serial也不等于serial_live，后者检查已在流水内的CSR/System。issue_count=pair_ok?2:1沿用四态三目语义；未知不能静默转换为可靠单发射资格。

## 周期、背压、取消与验证计划

沿前解码/源可用改变立即更新policy；同沿cpu在原退休→移动→Issue顺序判断空间/kill/Owner。只有issue_fire时consume=count并捕获，stall/flush/reset抑制由顶层完成。无新缓存或延迟；global kill/branch_kill优先级不移到此模块。TB需枚举9种L0/L1类别、四参数组合、RAW两源/WAW/WAR/x0、源/PC/错误条件和X边界，正反例及整核逐拍验证；不以政策PASS代替完整整核或PDS资格。

## 实际接口摘录

<!-- interface -->
~~~systemverilog
module issue_pairing #(
    parameter bit DualIssue = 1,
    parameter bit BranchAluPair = 1
) (
    input  wire cpu_types_pkg::decoded_t decoded_i [2],
    input  logic [1:0]  fetch_valid_i,
    input  logic [1:0]  fetch_error_i,
    input  wire  [31:0] fetch_pc_i [2],
    input  wire  [31:0] fetch_next_i [2],
    input  logic [3:0]  source_ok_i,
    output logic       head_serial_o,
    output logic       pair_ok_o,
    output logic [1:0] issue_count_o
);
~~~

<a id="verification"></a>

## 测试与证据

- [tb/core/tb_issue_pairing.sv](../../../tb/core/tb_issue_pairing.sv)：9×9种类/8类相关性/4参数组合，边界含pc32溢出、lane0无效与X值，独立拒绝表。
- [单元GREEN](../../evidence/rtl/T052/20261016T182258369855Z-3909a82a/result.json)：2,680项PASS；[期望损坏负例](../../evidence/rtl/T052/20261016T182313331661Z-58623bda/result.json)按预定PAIR mismatch拒绝。
- [tb/core/tb_cpu_modular_equivalence.sv](../../../tb/core/tb_cpu_modular_equivalence.sv)用于冻结原核逐拍对照；[tb/core/tb_cpu_control.sv](../../../tb/core/tb_cpu_control.sv)与ISS另门。无新P&R/板验资格。

~~~mermaid
flowchart LR
    D[双译码与fetch连续性] --> Q[种类和错误资格]
    S[Lane1源可用] --> Q
    R[L0写rd与L1读写集合] --> H[RAW/WAW冲突]
    Q --> P[最终pair_ok]
    H --> P
    P --> C[issue_count 1或2]
    C --> O[Owner容量判断]
    O --> G[cpu同沿全局接受]
~~~

| 组合周期 | policy | cpu边沿动作 |
|---|---|---|
| 两条合法且独立，Owner容量足但EX被保持 | pair_ok=1 count=2 | issue_fire=0，consume=0 |
| 同样输入，下游本拍释放EX | pair_ok=1 count=2 | 原全局门许可才捕获两条 |
| L1读L0非零写rd | pair_ok=0 count=1 | 可仅捕获L0，L1留fetch |
| Branch配ALU且当拍解析taken | 只决定资格 | 取消年轻工作仍按原branch_kill/同组规则 |

[本轮控制门](../../evidence/rtl/T052/pairing-20261017-01/integrated-control/result.json)与[冻结原核矩阵](../../evidence/rtl/T052/pairing-20261017-01/pairing-equivalence/result.json)是采用资格；每个结果只适用其记录的源和参数。T051旧映射不能作为当前新源时序或面积证据。

## T056受限Load评估（隔离候选，未采用）

当前生产仍为上述L1 ALU政策。ALU+L1 Load单LSU设计、年龄条件与采用决定在[正式C13处置](../../../specs/003-cpu-architecture/contracts/core.md)；实验源未复制到rtl，禁止从候选测试通过推断当前支持L1 Load。下一阶段存储/Cache/DMA从[正式C14](../../../specs/003-cpu-architecture/contracts/core.md#soc-memory-next)恢复。
