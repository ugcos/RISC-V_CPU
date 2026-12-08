# cpu内部功能单元 — Issue、推进、前递、退休与全局控制

**核对：2026-10-17；IMPLEMENTED。本页解释cpu的全局协调；EX源补捕获已由T051提取为独立组合单元，周期契约不变。**

[RTL](../../../rtl/core/cpu.sv) · [顶层接口](cpu.md) · [正式spec](../../../specs/003-cpu-architecture/spec.md) · [C0/C2/C3/C4/C5](../../../specs/003-cpu-architecture/contracts/core.md) · [决策](../../../specs/003-cpu-architecture/plan.md)

<a id="design"></a>

## 组合域与寄存边界

WB退休记录/RF数据由[wb_retirement](wb_retirement.md#design)生成，内部[retire_prefix](retire_prefix.md#design)选择合法前缀；cpu协调Trap/IRQ/MRET、WB清空和移动。

~~~mermaid
flowchart TB
    Q[沿前 EX/MEM/WB q + fetch word] --> CAP[绑定源补捕获 ex_a/ex_b]
    CAP --> DONE[ex_complete / mem_complete / wb_complete]
    M[M响应 Owner] --> DONE
    L[LSU done Owner] --> DONE
    DONE --> RET[WB合法前缀 retire]
    RET --> MOVE[WB释放空间 -> MEM move -> EX move]
    MOVE --> ISSUE[新Issue写入空ex_d]
    ISSUE --> D[ex_d/mem_d/wb_d]
    D --> FF[时钟沿登记 q]
    RET --> K[Trap/MRET core_kill]
    MOVE --> B[branch_redirect]
    B --> REG[flush_q/branch_kill_q]
    K --> REG
~~~

下述E沿均以沿前q、ready/valid/response判据决定；E后才见NBA登记的新q。always_comb中的赋值次序是优先级实现，不是多个独立时钟步骤；不能重排以追求外观而改变同沿容量或年龄。

<a id="issue"></a>

## Issue/Pairing（FR-002/003/007；C0/C2）

配对资格现由[issue_pairing](issue_pairing.md#design)组合实现；cpu保留同沿接受/捕获、Owner和取消协调。

### 译码、配对与冲突

两decoder读fetch_insn[2]；rf_addr[4]按use_rs1/use_rs2选rs或x0。issue_source_ok=source_ready | (DeferredOperands?source_bound:0)，既可捕获ready值，也可绑定最新未ready Owner。

pair_ok初始条件：DualIssue、fetch_valid[1]、两条取指/译码合法；L1必须KindAlu；PC1=PC0+4且fetch_next[0]=PC1；L0非CSR/System且属于ALU/Load/Store/M或启用BranchAluPair的条件分支；L1两源可捕获/绑定。若L0写非零rd且L1读该rd或也写它，pair_ok清0。不提供组内RAW转发；WAR可通过同沿捕获/绑定保留老读值，不一概禁止。

| L0 | L1 ALU且无RAW/WAW | L1非ALU或有冲突 |
|---|---|---|
| ALU/Load/Store/M | 可配，仍受全局Issue条件 | 仅L0，L1留前端 |
| 条件Branch | BranchAluPair允许，taken/fault取消L1 | 单L0 |
| JAL/JALR/CSR/System | 单L0 | 单L0 |

### 真正接受与串行门

issue_count=pair_ok?2:1；只有issue_fire时consume=issue_count、u_owners.request=1，向ex_d写valid/owner/pc/insn/dec、预测nextPC、源值/ready/owner。非法/取指错误在此填fault/done，fetch错误cause1优先于illegal cause2。

Issue还要求：非reset、没有flush_q/quiesce/irq_pending/serial_live/div_block；当前取消策略允许；ex_d两槽为空；fetch_valid0、L0两源可用、owner_ready。head_serial（CSR/System）必须pipeline_empty；当M除法刚启动时也不允许新的Issue穿过。RegisteredBranchKill=1允许redirect解析当拍出现年轻Issue，但下一拍branch_kill_q必须阻执行并清它。

<a id="pipeline"></a>

## 流水级推进与完成（FR-010/014/015；C0/C3/C4/C5）

### complete数组和保留

ex_complete/mem_complete/wb_complete先复制各自q，再只对真实事件覆盖。ALU用ex_a/ex_b计算并done；Load/Store计算address但不凭计算宣布done；M只有req接受才started；M响应可按Owner更新EX/MEM/WB任一位置，LSU done更新MEM/WB（EX提前请求的响应不得同拍零延迟返回）。CSR/System只有WB最老槽产生可见完成。

ex_d/mem_d/wb_d从complete开始，hold不等于冻结完成：一个被WB阻住的MEM槽仍可捕获迟到响应并持有done。started随slot移动，不能因物理槽变更重复start M/LSU。

### 空间与移动顺序

1. WB先清本拍已退休slot；core_kill可清全流水。
2. wb_space要求wb_d两槽均空、无core_kill/partial_fault。MEM group可以占用本拍退休刚腾出的空间。
3. mem_move复制mem_complete到WB，清mem_d；ex_space由更新后的mem_d决定。
4. ex_move要求EX L0有效、非branch_kill_q、两有效槽源均ready（fault可通过）、下游空间；M必须已started或fault。
5. EX group进入MEM；条件branch实际next_pc!=pc+4或fault时清同组L1。释放的EX可在同沿接下组Issue，最后branch_kill_q优先清ex_d。

| 边沿 | 无等待ALU组G动作 | G所在q（沿后） |
|---|---|---|
| E0 | Issue捕获 | EX |
| E1 | ALU done + ex_move | MEM |
| E2 | mem_move到空/本拍释放WB | WB |
| E3 | 最老合法prefix退休 | 无live，RF/order/minstret更新 |

M/Load可使done延后，表不承诺固定延迟。L0已退休L1仍占WB时，不从MEM拼年轻槽凑双退休；下一组须等整个WB可接收。

<a id="forwarding"></a>

EX按稳定Owner补捕获现由[ex_operand_capture](ex_operand_capture.md#design)实现；下文保留与Issue/生命周期的协调关系，独立端口、四态及参数细节见该手册。

## Forwarding与延迟源捕获（FR-003/014；C0/C2）

producer[0..5]排列WB0/1→MEM0/1→EX0/1。valid是slot valid且write_rd；ready/fault/value来自complete数组。DeferredOperands=1时EX的producer_ready强制0、producer_value置0：消费者可绑定它，却不能走EX ALU→同拍Issue数据链。

已进入EX的未ready源只扫描更老MEM/WB四项，以a_owner/b_owner匹配，无rd重搜索。成功时组合ex_a/ex_b及ready有效，写回ex_complete.a/b和ready位；一旦捕获不再覆盖。fault生产者不能转发，消费者保持等待直至老Trap取消。

- 普通ALU、地址完成计算可使用本拍较老结果；M req使用ex_q.a/b与已登记ready，不用临时ex_a/ex_b，切断返回Load→乘法器。
- EarlyMemory EX请求同样只用ex_q已登记源，不以刚返回Load组合形成下一RAM地址。
- branch_a/b在RegisteredBranchKill=1取补捕获ex_a/b；关闭时取ex_q，且分支/JALR要求登记ready。不能笼统称所有分支只用登记源。

例：P0已ready写x5，较年轻P1未ready也写x5，C只能绑定P1 Owner。C捕获后P1可退休并回收；源未捕获引用、M/D busy或live槽都要retain。cpu断言禁止生产者退休时丢失尚未捕获的源，不以RF旧值填洞。

<a id="memory-age"></a>

## LSU启动仲裁（FR-006/009/011；C4）

d_age_clear检查原WB每个有效槽的wb_complete.done且!fault，不是仅看L0。优先选WB L0尚未started的Load/Store；否则在d_age_clear时，若MEM任一槽有效选原MEM L0，不能跳过它去EX；只有MEM两槽空、EarlyMemory、无branch_kill_q且EX源已登记ready才选EX L0并用q.a+immediate算地址。

l_valid再要求所选valid、Load/Store、!started、!fault、!core_kill。LSU内部接受后按Owner标对应complete.started；即使native尚未接受，payload也已在LSU Send保持，不能重复发起。CPU把authorized_i绑1/kill_i绑0/done_ready_i绑1正是依赖上述年龄门与排空保证。trap来自D fault时不能取消引发自己的完成。

<a id="retirement"></a>

## Retirement、RF与CSR（FR-005/007/015；C5）

组合控制先清retire[2]/write_enable/事件，遍历原WB L0→L1。valid且未blocked：fault时若本拍尚无退休，立刻trap；若已有L0退休，仅置partial_fault保留L1，下一拍再trap。未done则blocked，禁止年轻越过。合法done才填retirement_t、清wb_d[n].valid、推进boundary_d=actual next_pc。

retire.order=order_q+本拍先前退休数；rd=write_rd?rd:0，value在rd=0时0。write_enable只有有效非零rd；访存rmask/wmask按function与原address移位，Store wdata为原b对齐后的值。retire_count和order增加真实指令数0/1/2，不按group计数；Trace无Owner/CSR/Trap独立字段，不等于完整RVFI。

CSR value/illegal在WB完成；illegal置cause2+tval原illegal_tval，csr_commit只有合法retire0。MRET只有成功retire后mret_event，exception_pc成为actual nextPC。ECALL/EBREAK置fault cause11/3而不正常退休；WFI立即done（无睡眠）；FENCE默认等sync_i（与FENCE.I共用同步，全局失效I）；参数FenceDrainOnly=1（soc_linux_top，cpu_subsys按LinuxMap设置）时FENCE不发sync_o，只等d_drained_i（store buffer与已投递写排空）即完成，不做Cache维护；FENCE.I先started和刷新前端，再等started&&sync_i。

<a id="trap"></a>

## Trap、Redirect、IRQ与注册取消（FR-006/007/008/013/014；C0/C5）

### 实际控制流解析

L0 branch/JAL/JALR在EX解析next_pc；JALR清bit0后仍非4对齐则cause0/目标tval。控制指令结果为pc+4。ex_move时比较所有非fault、非CSR/System指令actual next_pc与predicted_next，连“原非branch但BTB误命中”也会redirect。循环先看L1再L0，使更老L0覆盖年轻冲突。

条件branch的next_pc!=pc+4或fault时取消同组fallthrough ALU，即使预测正确也不能将它作为delay slot退休。错误预测对更老MEM/WB不做无年龄全清。

### Trap/MRET与IRQ

trap_event或mret_event置core_kill，清EX/MEM/WB并flush_fetch，选择trap_vector或exception_pc，boundary同步更新。IRQ资格由CSR产生；irq_pending先停Issue/取指，只有pipeline_empty、!m_busy、!l_busy且!quiesce才trap，mepc=boundary_q、cause高bit1，MEI>MSI>MTI。masked pending不形成irq_pending。同步D fault/更老异常先完成，不能让IRQ吞掉响应。

### 注册边界与取消表

| 沿前事件 | 本沿动作 | 下一周期 |
|---|---|---|
| branch_redirect且RegisteredBranchKill | older group正常move，年轻Issue可能暂登记 | branch_kill_q=1阻ex_move/m_start/Issue/EX早访存，清ex_d |
| trap/MRET core_kill | 年轻slot清除、禁止架构写 | flush_q/flush_pc_q送fetch；m_kill_q登记Owner |
| M完成与老Trap同沿 | M可交付/释放，但年轻slot已无幸存接收者 | 无RF写；未完成M保持busy Owner到drain |
| FENCE.I开始 | fence_start清预测、flush下游word | 保持sync请求至平台registered ack |

flush_q总是登记flush_fetch；branch_kill_q仅登记配置允许的branch事件，不等于所有Trap kill。m_kill_q与m_kill_owner_q一起登记，避免组合core_kill抑制M rsp造成环。已accept I响应由fetch discard排空；D只能已年龄授权，不取消accepted store。

## 复位/停机与验证边界

T068 100MHz交互修复候选（`output/T068_REPAIR100`）将EX源分为补捕获与计算视图：前者在LSU完成当拍保存Owner匹配的值，后者排除当前LSU组合返回，下一拍才用于ALU/branch。MEM/WB的登记结果与已登记的M结果仍可供计算。为防止完成丢失，无MEM占用时的EX早访存同时要求L1计算就绪，保证接受当拍整组推进；load handoff沿用更严格的登记源检查。接口未变，周期可能增加；其新鲜资格由T068修复证据给出，不能套用冻结T063或旧交互版时序。

rst_i同步清三组slot、order=0、boundary=BootPc、flush/branch/m_kill寄存。quiesce停新Issue/取指，排完pipeline后flush；quiescent_o同时要求M/D不busy和fetch pending为0，不要求FIFO原本已空。

验证路径：[tb_cpu](../../../tb/core/tb_cpu.sv)、[tb_cpu_control](../../../tb/core/tb_cpu_control.sv)、[cancel boundary](../../../tb/core/tb_cpu_cancel_boundary.sv)、[M cancel](../../../tb/core/tb_cpu_m_cancel.sv)、[issue observer](../../../tb/core/tb_issue_analysis.sv)、[run_cpu --iss](../../../scripts/run_cpu.py)。T049[既有集成结果](../../../docs/evidence/rtl/T008/case-20261016T161749414940Z-b6a32169/result.json)只有57退休/1Trap/6访存smoke；更复杂IRQ、partial、kill、M/LSU交叠按003任务原证据逐项核对，不从文档存在声称已重跑。控制组合顺序或旁路变更必须相关整核/独立参考及必要新PDS，当前板完整资格仍开放。

T051结构提取验证见[ex_operand_capture证据](ex_operand_capture.md#verification)：原控制门12项及16组有界逐周期对照已实际重跑，覆盖Owner/partial/取消/IRQ/reset/CSR等相应场景；仍不等于完整异常组合穷举或板验。

## A 扩展（Linux 分支，`AtomicA` 参数，默认关闭）

`KindAmo` 和 CSR、System 指令同级串行执行，只在最老的 WB 槽位用 LSU 完成"读、再写"两步；保留寄存器在 LR 退休时设置，在 SC、陷入或 MRET 时清除。参数关闭时这部分逻辑全部恒为假。细节、aq/rl 的论证和与 Spike 的差异见 [docs/linux/A_EXTENSION.md](../../linux/A_EXTENSION.md)。

## U 模式（Linux 分支，`PrivU` 参数，默认关闭）

M+U 两级：`csr_file` 增加当前特权级、可写的 MPP/MPRV/TW 和 `mcounteren`；U 模式下的 ECALL 报 cause 8；U 模式执行 MRET 报非法指令；U 模式访问非用户 CSR 报非法；U 模式下 M 中断始终开启。特权级只在陷入或 MRET 时改变，这两者都会冲刷流水线。细节见 [docs/linux/PRIV_U.md](../../linux/PRIV_U.md)。
