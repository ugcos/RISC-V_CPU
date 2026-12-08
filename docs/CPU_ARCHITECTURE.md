# V2 RISC-V CPU 架构与模块手册入口

**核对日期：2026-10-17。** 本页保留总体结构、当前状态与覆盖；细节由下列独立模块设计文档展开。正式需求、契约、决策和任务唯一归specs/003-cpu-architecture；手册只解释当前RTL，不独立选择新架构。

<a id="scope"></a>

## 范围、状态与阅读顺序

当前RV32IMZicsr + Zifencei、M-mode、五级概念流水、非对称顺序双发射；唯一FPGA目标PG2L100H-6IFBG676。无C/Cache/AXI桥/DDR/DMA/NPU，AXI仅未来总线方向，不为它们生成冒充实现的手册。200H暂缓。

状态：DESIGNED为正式设计/契约已形成，IMPLEMENTED为源码已接入，VERIFIED只用于明确工具/输入范围，VERIFIED(PARTIAL)为局部证据，PLANNED/OPEN不当成已实现。文件/链接/语义检查不授功能资格。

先读[cpu顶层](architecture/core/cpu.md#design)，再读[cpu内部功能单元](architecture/core/cpu_control.md#design)和相应叶级/平台手册。正式依据：[spec](../specs/003-cpu-architecture/spec.md)、[contracts C0–C15](../specs/003-cpu-architecture/contracts/core.md)、[plan](../specs/003-cpu-architecture/plan.md)、[tasks](../specs/003-cpu-architecture/tasks.md)。操作命令/能力清单集中在[开发指南](DEVELOPMENT.md)，产物/保留规则见[目录说明](PROJECT_LAYOUT.md)。

<a id="hierarchy"></a>

## 总体结构

~~~mermaid
flowchart TB
    BOARD[board_top_pg100] --> CPU[cpu 通用核]
    BOARD --> CLOCK[pango_clock100 + board_reset_ctrl]
    subgraph CORE[CPU内部功能]
        IF[fetch_unit + branch_predictor] --> ID[双decoder + RF/operand_resolver]
        ID --> ISSUE[Issue/Pairing + owner_pool]
        ISSUE --> EX[EX双槽 + 双ALU + branch]
        EX --> MEM[MEM双槽]
        MEM --> WB[WB双槽 + 顺序退休 + csr_file]
        EX --> M[muldiv]
        M --> WB
        EX --> LSU[lsu 年龄授权]
        MEM --> LSU
        WB --> LSU
    end
    CPU --> CORE
    IF <--> RAM[pango_exec_ram I64/D32 shared RAM]
    LSU <--> RAM
    BOARD --> UART[uart_tx + console/signature观察]
~~~

这是功能/集成图，不表示每个框都是独立RTL。21个生产设计单元中含cpu_types_pkg；另有2个analysis/pds实验probe单列，TB/生成wrapper/Vendor原语不计生产单元；EX按Owner补捕获、Issue配对与WB退休前缀已分别提取为ex_operand_capture、issue_pairing、wb_retirement（内部retire_prefix）；Issue接受、推进、Retirement、Trap/Redirect、LSU年龄仲裁仍由cpu协调，细节见[cpu_control.md](architecture/core/cpu_control.md#design)。T051保持原周期/接受契约逐边界提取，不重设计CPU。

<a id="isa"></a>
<a id="types"></a>

## ISA、类型与数据通路

[类型/载荷](architecture/core/cpu_types_pkg.md#design)解释Kind/System编码、decoded_t和retirement_t；[decoder](architecture/core/decoder.md#design)解释立即数、合法性与无C非法编码tval。retirement_t没有Owner/独立CSR/Trap字段，Trap另走端口，不能称完整RVFI。

<a id="decode"></a>
<a id="regfile"></a>
<a id="dependencies"></a>

RF为[4R2W寄存器堆](architecture/core/register_file.md#design)，x0恒0、x1..31无CPU复位清零；[源解析](architecture/core/operand_resolver.md#design)只绑定最新老生产者，[Owner池](architecture/core/owner_pool.md#design)管理8个稳定3-bit身份。已捕获值不重选，未ready源不能回退旧RF。

<a id="fetch"></a>
<a id="prediction"></a>

## 取指与预测

[fetch_unit](architecture/core/fetch_unit.md#design)包含FIFO/预留信用/native ID/discard排空；cpu实例固定Outstanding=1、UseConsumeCredit=0，FetchBlocks默认4（8word）。独立模块的4块/N2有序响应能力不等于当前核启用。预测来自[BTB/BHT/可选RAS](architecture/core/branch_predictor.md#design)：核默认16/0，T048包32/8，必须分别记录资格。

<a id="pipeline"></a>
<a id="execute"></a>
<a id="multiply"></a>

## 双发射和流水推进

L0全功能、L1仅ALU；组内RAW/WAW不配对，没有L0→L1同拍RAW转发，JAL/JALR/CSR/System单发。Issue精确条件、partial退休和registered branch kill见[内部控制](architecture/core/cpu_control.md#issue)。[ALU](architecture/core/alu.md#design)纯组合，无虚构FSM；[muldiv](architecture/core/muldiv.md#design)容量1，乘法登记结果、除法32轮迭代，Owner保持到完成/取消排空。

<a id="lsu"></a>
<a id="memory"></a>

## 访存与平台存储

[LSU](architecture/core/lsu.md#design)详细区分内部捕获、native接受、响应、完成消费和退休；含WaitResponse成功交接周期表/error/kill边界。[共享可执行RAM](architecture/platform/pango_exec_ram.md#design)当前板32KiB/双bank，D写冲突抑制未接受I读，保留旧响应；sync ack登记，CPU reset不擦存储阵列。native I64/D32不是AXI。未来 I/D Cache 的接口、地址属性、fill 身份和 FENCE.I 维护草案见 [Cache 子系统技术设计](architecture/core/cache.md#design)，当前仍为 `PLANNED / OPEN`。

<a id="retirement"></a>
<a id="csr"></a>
<a id="exceptions"></a>
<a id="interrupts"></a>
<a id="system"></a>

## 退休、CSR与精确控制

[Retirement/Trap/Redirect](architecture/core/cpu_control.md#retirement)按最老WB合法前缀0/1/2退休，先合法老槽再年轻fault；IRQ在干净边界受理。[CSR手册](architecture/core/csr_file.md#design)给出真实地址/写掩码/RO/WARL、计数覆盖、MRET与Trap优先级。板IRQ三路绑0；WFI立即完成，不实现睡眠。FENCE.I先刷新/排空再等平台注册sync，不能将其当完整Cache一致性。

<a id="platform"></a>
<a id="reset"></a>
<a id="uart"></a>

## 100H平台

[board_top_pg100](architecture/platform/board_top_pg100.md#design)集成[27→100MHz GPLL](architecture/platform/pango_clock100.md#design)、[排空热复位](architecture/platform/board_reset_ctrl.md#design)、RAM和[UART](architecture/platform/uart_tx.md#design)。console0x80007fe0要求RAM/UART同一次accept；signature0x80007ff0只观察程序通知。冷reset、warm drain和同步释放的逐周期行为见各手册。

T048包状态PACKAGED_UNPROGRAMMED，实物CORE/BASE修订及芯片全料号仍DOCUMENTARY_MATCH_PHYSICAL_IDENTITY_PENDING；本轮不建议/执行Program，完整板CRC/有效时长/3.9成绩仍NOT RUN。[原板验说明](BOARD_ACCEPTANCE.md)保持原样。不得将T048默认以外参数或200H套用该包资格。

<a id="coverage"></a>

## 全部当前单元的详细设计追溯

每行链接指向独立说明，含当前RTL接口摘录、数据/控制流、实际TB和带范围的证据；checker动态核对单元、FR/契约/路径及接口摘录。它检查技术表达的可追溯性，不能判断功能覆盖是否充分。

| RTL文件 | 设计单元 | 章节/详细设计 | 正式需求 | 契约 | 验证源码/入口 | 源码状态 |
|---|---|---|---|---|---|---|
| `rtl/core/cpu_types_pkg.sv` | `cpu_types_pkg` | [正文](#types) · [详细设计](architecture/core/cpu_types_pkg.md#design) | FR-001 FR-015 | C0 | `tb/core/tb_decoder.sv` | IMPLEMENTED |
| `rtl/core/cpu.sv` | `cpu` | [正文](#pipeline) · [详细设计](architecture/core/cpu.md#design) | FR-001 FR-002 FR-003 FR-004 FR-005 FR-006 FR-007 FR-008 FR-009 FR-010 FR-011 FR-013 FR-014 FR-015 FR-021 FR-023 | C0 C1 C2 C3 C4 C5 | `tb/core/tb_cpu.sv` | IMPLEMENTED |
| `rtl/core/fetch_unit.sv` | `fetch_unit` | [正文](#fetch) · [详细设计](architecture/core/fetch_unit.md#design) | FR-001 FR-006 FR-010 FR-021 FR-022 | C1 | `tb/core/tb_fetch_unit.sv` | IMPLEMENTED |
| `rtl/core/branch_predictor.sv` | `branch_predictor` | [正文](#prediction) · [详细设计](architecture/core/branch_predictor.md#design) | FR-002 FR-014 FR-021 | C1 | `tb/core/tb_branch_predictor.sv` | IMPLEMENTED |
| `rtl/core/decoder.sv` | `decoder` | [正文](#decode) · [详细设计](architecture/core/decoder.md#design) | FR-001 FR-005 FR-006 FR-022 FR-023 | C2 | `tb/core/tb_decoder.sv` | IMPLEMENTED |
| `rtl/core/register_file.sv` | `register_file` | [正文](#regfile) · [详细设计](architecture/core/register_file.md#design) | FR-001 FR-002 FR-003 | C2 | `tb/core/tb_register_file.sv` | IMPLEMENTED |
| `rtl/core/wb_retirement.sv` | `wb_retirement` | [正文](#retirement) · [详细设计](architecture/core/wb_retirement.md#design) | FR-003 FR-007 FR-015 | C0 C2 C5 C10 C11 | `tb/core/tb_wb_retirement.sv` `tb/core/tb_cpu_modular_equivalence.sv` | IMPLEMENTED；局部VERIFIED |
| `rtl/core/retire_prefix.sv` | `retire_prefix` | [正文](#retirement) · [详细设计](architecture/core/retire_prefix.md#design) | FR-007 FR-015 | C0 C5 C10 | `tb/core/tb_retire_prefix.sv` `tb/core/tb_cpu_modular_equivalence.sv` | IMPLEMENTED；单元局部VERIFIED |
| `rtl/core/issue_pairing.sv` | `issue_pairing` | [正文](#pipeline) · [详细设计](architecture/core/issue_pairing.md#design) | FR-002 FR-003 FR-007 FR-014 | C0 C2 C9 | `tb/core/tb_issue_pairing.sv` `tb/core/tb_cpu_modular_equivalence.sv` | IMPLEMENTED；单元局部VERIFIED |
| `rtl/core/ex_operand_capture.sv` | `ex_operand_capture` | [正文](#dependencies) · [详细设计](architecture/core/ex_operand_capture.md#design) | FR-003 FR-007 FR-014 | C0 C2 C8 | `tb/core/tb_ex_operand_capture.sv` `tb/core/tb_cpu_modular_equivalence.sv` | IMPLEMENTED；局部VERIFIED |
| `rtl/core/operand_resolver.sv` | `operand_resolver` | [正文](#dependencies) · [详细设计](architecture/core/operand_resolver.md#design) | FR-003 FR-014 | C0 C2 | `tb/core/tb_operand_resolver.sv` | IMPLEMENTED |
| `rtl/core/owner_pool.sv` | `owner_pool` | [正文](#dependencies) · [详细设计](architecture/core/owner_pool.md#design) | FR-003 FR-010 FR-014 | C0 C2 | `tb/core/tb_owner_pool.sv` | IMPLEMENTED |
| `rtl/core/alu.sv` | `alu` | [正文](#execute) · [详细设计](architecture/core/alu.md#design) | FR-001 FR-003 | C2 | `tb/core/tb_alu.sv` | IMPLEMENTED |
| `rtl/core/muldiv.sv` | `muldiv` | [正文](#multiply) · [详细设计](architecture/core/muldiv.md#design) | FR-004 FR-007 FR-014 | C3 | `tb/core/tb_muldiv.sv` | IMPLEMENTED |
| `rtl/core/lsu.sv` | `lsu` | [正文](#lsu) · [详细设计](architecture/core/lsu.md#design) | FR-006 FR-009 FR-010 FR-011 | C4 | `tb/core/tb_lsu_turnover.sv` | IMPLEMENTED |
| `rtl/core/csr_file.sv` | `csr_file` | [正文](#csr) · [详细设计](architecture/core/csr_file.md#design) | FR-005 FR-006 FR-008 FR-013 FR-015 | C5 | `tb/core/tb_csr_file.sv` | IMPLEMENTED |
| `rtl/platform/board_top_pg100.sv` | `board_top_pg100` | [正文](#platform) · [详细设计](architecture/platform/board_top_pg100.md#design) | FR-016 FR-017 FR-018 | C7 | `tb/platform/tb_board_top.sv` | IMPLEMENTED |
| `rtl/platform/pango_exec_ram.sv` | `pango_exec_ram` | [正文](#memory) · [详细设计](architecture/platform/pango_exec_ram.md#design) | FR-009 FR-010 FR-011 FR-012 FR-023 | C4 C7 | `tb/vendor/tb_exec_ram32.sv` | IMPLEMENTED |
| `rtl/platform/pango_clock100.sv` | `pango_clock100` | [正文](#platform) · [详细设计](architecture/platform/pango_clock100.md#design) | FR-016 FR-017 | C7 | `tb/platform/tb_clock100.sv` | IMPLEMENTED |
| `rtl/platform/board_reset_ctrl.sv` | `board_reset_ctrl` | [正文](#reset) · [详细设计](architecture/platform/board_reset_ctrl.md#design) | FR-010 FR-014 FR-016 | C0 C7 | `tb/platform/tb_board_io.sv` | IMPLEMENTED |
| `rtl/platform/uart_tx.sv` | `uart_tx` | [正文](#uart) · [详细设计](architecture/platform/uart_tx.md#design) | FR-011 FR-016 FR-018 | C4 C7 | `tb/platform/tb_board_io.sv` | IMPLEMENTED |


### cpu.sv内部功能单元（没有新增RTL模块）

| 功能单元 | 真实控制/状态信号 | 详细设计 | 正式映射 | 验证源码 |
|---|---|---|---|---|
| cpu::issue | pair_ok issue_fire issue_source_ok | [详细设计](architecture/core/cpu_control.md#issue) | FR-002 FR-003；C2 | [tb/core/tb_cpu.sv](../tb/core/tb_cpu.sv) |
| cpu::pipeline | ex_move mem_move wb_space ex_space | [详细设计](architecture/core/cpu_control.md#pipeline) | FR-010 FR-014；C0 | [tb/core/tb_cpu_control.sv](../tb/core/tb_cpu_control.sv) |
| cpu::forwarding | producer_valid producer_owner ex_a_ready | [详细设计](architecture/core/cpu_control.md#forwarding) | FR-003 FR-014；C2 | [tb/core/tb_operand_resolver.sv](../tb/core/tb_operand_resolver.sv) |
| cpu::retirement | retire_count order_q boundary_q | [详细设计](architecture/core/cpu_control.md#retirement) | FR-007 FR-015；C5 | [tb/core/tb_cpu_cancel_boundary.sv](../tb/core/tb_cpu_cancel_boundary.sv) |
| cpu::trap | core_kill branch_redirect branch_kill_q m_kill_q | [详细设计](architecture/core/cpu_control.md#trap) | FR-006 FR-007 FR-008；C0 C5 | [tb/core/tb_cpu_control.sv](../tb/core/tb_cpu_control.sv) |
| cpu::memory_age | d_age_clear l_request l_valid | [详细设计](architecture/core/cpu_control.md#memory-age) | FR-009 FR-011；C4 | [tb/platform/tb_lsu_vendor_turnover.sv](../tb/platform/tb_lsu_vendor_turnover.sv) |


### 非生产探针（2个，单列避免遗漏与误授资格）

| RTL文件 | 设计单元 | 章节/详细设计 | 正式需求 | 契约 | 验证源码/入口 | 源码状态 |
|---|---|---|---|---|---|---|
| `analysis/pds/cpu_probe.sv` | `cpu_probe` | [正文](#ppa) · [详细设计](architecture/probes/cpu_probe.md#design) | FR-016 FR-017 FR-019 | C0 C4 | `scripts/run_pds_probe.py` | 实验wrapper / NOT RUN |
| `analysis/pds/rf_alu_probe.sv` | `rf_alu_probe` | [正文](#ppa) · [详细设计](architecture/probes/rf_alu_probe.md#design) | FR-003 FR-016 FR-017 | C2 | `specs/003-cpu-architecture/plan.md` | 实验wrapper / NOT RUN |

## 12. 需求—架构—验证覆盖

每个ID只引用正式spec中的要求，不重定义要求内容。VERIFIED始终限于关联构建、配置和既有证据，本轮文档/格式测试不升级ISA/PDS/板验资格。

| 正式需求 | 架构章节与责任 | 验证源码/入口 | 当前实现与验证边界 |
|---|---|---|---|
| FR-001 | [RV32I/M、CSR、x0、little-endian、IALIGN32](#isa) | `scripts/run_official_isa.py` | IMPLEMENTED；既有定向/49ISA证据，非本轮完整资格 |
| FR-002 | [顺序双槽Issue与退休上限、L1 ALU](#pipeline) | `tb/core/tb_issue_analysis.sv` | IMPLEMENTED；T046/T047已有观察 |
| FR-003 | [RAW/WAW/WAR与最新生产者Owner](#dependencies) | `tb/core/tb_operand_resolver.sv` | IMPLEMENTED；Owner/CPU定向 |
| FR-004 | [八种M运算与边界](#multiply) | `tb/core/tb_muldiv.sv` | IMPLEMENTED；M定向/ISS |
| FR-005 | [CSR合法性、WARL、写抑制](#csr) | `tb/core/tb_csr_file.sv` | IMPLEMENTED；CSR专项 |
| FR-006 | [取指/数据/非法/地址异常](#exceptions) | `tb/core/tb_cpu_control.sv` | IMPLEMENTED；异常专项 |
| FR-007 | [精确异常、合法退休前缀、年龄](#exceptions) | `tb/core/tb_cpu_cancel_boundary.sv` | IMPLEMENTED；控制/ISS专项 |
| FR-008 | [MEI/MSI/MTI、屏蔽、边界](#interrupts) | `scripts/verify_system_increment.py` | IMPLEMENTED；整核事件定向；板IRQ绑0 |
| FR-009 | [自然对齐、size、byte-mask、fault](#lsu) | `tb/core/tb_lsu.sv` | IMPLEMENTED；LSU专项 |
| FR-010 | [accept/response/completion/retire与排空](#lsu) | `tb/platform/tb_lsu_vendor_turnover.sv` | IMPLEMENTED；T048专项 |
| FR-011 | [Store/MMIO年龄与错误零效果](#memory) | `tb/core/tb_cpu_control.sv` | IMPLEMENTED；下游错误契约仍必要 |
| FR-012 | [同步Vendor RAM、reset/初始化/word错误](#memory) | `tb/vendor/tb_exec_ram32.sv` | IMPLEMENTED；T048真实RAM4198检查记录 |
| FR-013 | [FENCE/WFI/单hart顺序](#system) | `scripts/verify_system_increment.py` | IMPLEMENTED；WFI立即完成提示 |
| FR-014 | [payload/valid/Owner在hold/flush/reset一致](#reset) | `tb/core/tb_cpu_control.sv` | IMPLEMENTED；控制/复位专项 |
| FR-015 | [有序退休trace、cycle/instret](#retirement) | `tb/core/tb_cpu.sv` | IMPLEMENTED；trace非完整RVFI |
| FR-016 | [器件无关核/本地100H适配](#platform) | `scripts/run_pds_board.py` | IMPLEMENTED；物理身份待实物确认 |
| FR-017 | [100MHz全适用时序](#ppa) | `scripts/check_pds_timing.py` | VERIFIED(PARTIAL)；仅准确T048构建 |
| FR-018 | [完整CRC、有效时长与≥3.9](#ppa) | `scripts/parse_board_uart.py` | OPEN；板上完整成绩NOT RUN |
| FR-019 | [独立差分与非零观察/配置覆盖](#verification) | `scripts/verify_converged_board.py` | VERIFIED(PARTIAL)；按配置逐门授予 |
| FR-020 | [总体方案批准/来源/风险](#scope) | `specs/003-cpu-architecture/plan.md` | DESIGNED；批准演进见原T002/T011 |
| FR-021 | [FIFO信用、L/K、backpressure与discard](#fetch) | `tb/core/tb_fetch_conflicts.sv` | IMPLEMENTED；核当前N1与模块N2分开 |
| FR-022 | [首版无C、非法编码和IALIGN32](#isa) | `tb/core/tb_decoder.sv` | DESIGNED/IMPLEMENTED；无C不是缺项 |
| FR-023 | [真实FENCE.I与此前写代码可见](#system) | `tb/platform/tb_board_io.sv` | IMPLEMENTED；同步/自修改代码专项 |
| FR-024 | [模块契约、周期案例及测试映射](#hierarchy) | `specs/003-cpu-architecture/contracts/core.md` | DESIGNED；T049表达与检查，不授硬件资格 |


<a id="verification"></a>
<a id="ppa"></a>

## 验证与性能边界

各手册区分TB源码、实际历史执行结果和本轮NOT RUN的专项；功能完成由真实测试支持。前端/独立ISA/Vendor/ModelSim/Verilator/PDS入口保留，[能力清单](DEVELOPMENT.md#能力清单)标明范围。资源/关键路径/时序数字仍在精确构建报告，不在手册复制一套成绩。T054当前源已有新鲜PG2L100H PDS报告（100MHz setup/hold全适用检查无失败端点），状态仍需报告审查；完整ISA/PDS/性能/板验须按正式plan独立通过，不能用文件存在或图表数量替代。

T058已采用的预测器增量为[预测器新entry置信度](architecture/core/branch_predictor.md#design)的C15策略；单迭代诊断改善不授正式CoreMark/板验资格。T057存储入口保留，本轮按用户要求不实施。

T059当前生产在C15上启用[登记Flush补取](architecture/core/fetch_unit.md#design)与[M Result单容量周转](architecture/core/muldiv.md#design)，不改五级/双槽/Owner/退休接口。双slot BTB未采用；正式范围[C16](../specs/003-cpu-architecture/contracts/core.md)，新证据[T059](evidence/rtl/T059/predictor-20261017-01/analysis.md)。单迭代与新PDS通过不授正式十秒或实板资格，T057/C14继续保留。

T061仅调整[Registered Redirect载荷登记](architecture/core/cpu.md#design)的无效周期保持策略，valid/有效PC与T059逐拍一致；正式[C17](../specs/003-cpu-architecture/contracts/core.md)与[T061证据](evidence/rtl/T061/redirect-register-20261017-01/analysis.md)解释时序采用范围，不改变架构/接口或正式性能资格。

T063生产采用[同容量两路BTB块组织](architecture/core/branch_predictor.md#design)，每block仍单位置、BHT/RAS策略不变。CPU只有Ways参数连接；[C18](../specs/003-cpu-architecture/contracts/core.md)及[T063证据](evidence/rtl/T063/predictor-opt-20261017-01/analysis.md)限定周期与PPA收益和代价，T057/C14仍OPEN。
