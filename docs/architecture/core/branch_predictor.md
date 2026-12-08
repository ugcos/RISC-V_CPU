# branch_predictor — 按退休训练的BTB/BHT与可选RAS

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/core/branch_predictor.sv](../../../rtl/core/branch_predictor.sv)。
- 正式需求：FR-002 FR-014 FR-021；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C1，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#prediction)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 查询/训练边界

cpu.u_predictor组合查询predict_pc[31:0]，输出taken_o/slot_o各1位与target_o[31:0]。训练仅train_i=retire[0].valid；is_control/is_conditional/actual_taken、train_pc/actual_next/train_insn从原WB L0提供。L1不含控制流；不在查询时投机修改RAS。cpu把actual_taken_i定义为WB next_pc!=pc+4，目标恰顺序地址时按not-taken口径训练，不等价于所有条件比较为真场景。

参数Enable=1、Entries=16、RasDepth=0、StrongAllocate=0、Ways=1；声明guard只支持Entries16/32与RasDepth0/4/8。T048 wrapper是32/8，核默认16/0。RasWords在深度0时仍声明1项数组，但功能禁用，不能据语法数组数推断实际资源。

## BTB数据通路

| 字段 | 位宽 | 查询/更新 |
|---|---|---|
| valid_q,position_q,conditional_q,return_q | 每项Entries位 | 有效、控制在低/高word、条件/return类别 |
| tag_q[Entries] | 每项32 | 保存8-byte对齐block完整地址 |
| target_q[Entries] | 每项32 | 最近taken的实际nextPC |
| counter_q[Entries] | 每项2 | 饱和BHT，高bit表示预测taken |
| index_query/index_train | $clog2(Entries) | PC[IndexBits+2:3] |

查询需Enable、非reset/clear、valid/tag相同；从upper开始不能命中lower控制，条件分支需counter高位。一个8-byte block只有一个target+position槽，不是每word独立BTB。

## 训练、失效和清空优先级

posedge优先rst_i或clear_i：所有valid/位置/条件/return、tag/target、RAS清0，counter置01。否则train_i时：非control且same_entry则失效旧预测；control实际taken才分配target（避免首次not-taken把顺序地址当branch目标）。same_entry在taken/not-taken上饱和加减；首次taken新entry默认置10；StrongAllocate=1时置11，之后same_entry仍用原饱和加减。

counter可能先更新旧位置但新分配位置同沿变化，判断依据是沿前same_entry；因此不能从“所有branch都训练”推出多位置同时保留。clear来自fence_start，高于退休训练。

## RAS结构与call/return规则

ras_q[RasWords]每项32，ras_count_q宽$clog2(RasWords+1)。rd_link/rs_link只识别x1/x5；JAL或JALR写link即push，JALR读link且rd非link或不同link则pop。push+pop且非空替换栈顶；单push未满新增，满则移除最老/上移；单pop空栈无动作。记录train_pc+4。

return_q命中且RAS非空才覆盖BTB target为栈顶。所有动作在control退休时发生，因此错误路径不需要恢复投机栈指针；仍可能因有限深度、别名和未退休call导致预测不准，ISA正确性依赖EX实际nextPC核对/redirect。

## 周期与验证

查询当前周期组合输出；E沿退休训练后下一周期可查询新内容，fetch accept锁存当时元数据。hold/flush不直接写表；CPU rst会清预测（与V1跨reset保留策略不同）。tb_branch_predictor覆盖学习/饱和/tag/word位置；tb_ras覆盖link提示、满空栈和push/pop，整核验证还须取消/非branch旧entry误预测纠正。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module branch_predictor #(
    parameter integer Entries=16,RasDepth=0,
    parameter integer Ways=1,
    parameter bit Enable=1,
    parameter bit StrongAllocate=0
)(
    input wire clk_i,rst_i,clear_i,
    input wire [31:0] query_pc_i,
    output logic taken_o,slot_o,
    output logic [31:0] target_o,
    input wire train_i,is_control_i,is_conditional_i,actual_taken_i,
    input wire [31:0] train_pc_i,actual_next_i,
    input wire [31:0] train_insn_i
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_branch_predictor.sv](../../../tb/core/tb_branch_predictor.sv)。
- 测试/入口：[tb/core/tb_ras.sv](../../../tb/core/tb_ras.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T008/case-20261016T161749414940Z-b6a32169/result.json)。T049同源码Vendor/stalls/Spike单程序集成smoke（57退休/1Trap/6访存）；不证明本单元所有边界或参数均通过。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。

## T058分配置信度策略

[正式C15](../../../specs/003-cpu-architecture/contracts/core.md)定义StrongAllocate。cpu.u_predictor显式启用1；leaf默认0保证原定向政策仍可测试。只改变首次实际taken分配的计数器种子，避免部分交替序列卡在01/10的最差相位；没有增表/索引异或、改训练时机或投机RAS。新[定向测试](../../../tb/core/tb_predictor_allocation.sv)核交替序列、继续学习not-taken和clear；不是ISA正确性新规则。

新策略在当前固定镜像诊断净省1393周期，但其他分支可回退；完整热点/相位/前后PDS见[本轮报告](../../evidence/rtl/T058/pipeline-20261017-01/analysis.md)。正式CoreMark>=10秒与实板资格仍NOT RUN，新源不能借T048位流资格。


## T059双位置候选（隔离VERIFIED / NOT ADOPTED）

A候选DualSlot共享block tag，独立双word预测状态；同拍两taken选低PC，上word查询跳低PC。接口不变，表结构/清除/同沿查询训练/alias和非control失效详见正式C16；该隔离实现已完成独立功能/PDS验证，未采用理由见下文；生产模块没有DualSlot参数。

真实双slot候选250940拍、5120次错误、7135LUT/7107FF、WNS+0.171ns；与补取组合245820拍仅比本轮生产C+D快51拍，却多452LUT/1152FF。资源效率不足，本轮不安装DualSlot参数或CPU开关，生产预测器字节保持T058。候选源/逐沿模型校准/测试及报告留[T059隔离证据](../../evidence/rtl/T059/predictor-20261017-01/analysis.md)，不是当前CPU能力。


## T062 Python参考与诊断（工具VERIFIED，候选RTL未实现）

[独立模型](../../../tests/predictor_model.py)逐次还原当前32/8/StrongAllocate=1的无效表项保持、退休训练、query旧态、RAS与clear/reset优先级；[分析入口](../../../tests/analyze_predictor.py)按真实Fetch接受与FIFO/Owner身份对照RTL表项/RAS、退休预测和实际EX Redirect。单元与坏Trace测试在[test_predictor_model.py](../../../tests/test_predictor_model.py)，实际向量在[tb_predictor_model_vectors.sv](../../../tb/core/tb_predictor_model_vectors.sv)驱动原生产leaf；被动状态采集不加RTL统计。

所有局部历史/辅助表/GShare均仅Python建模。候选用相同已观测query/训练时间轴，不模拟新的错路与训练调度；隐藏上word单列，不能把少错乘恢复拍数当正式周期。当前CoreMark无clear动态样本，另有512叶级clear/reset/query-train同沿向量；不能把文件存在当资格。

诊断、容量公式、热点全序列、复现命令与下一轮唯一候选（1bit退休局部历史）在[T062报告](../../evidence/rtl/T062/predictor-model-20261017-01/analysis.md)。该候选不在当前生产中；只有后续定向/整核/同镜像周期/新PDS通过才可采用。T061性能与硬件字节保持原样。


## T063同容量两路块组织（IMPLEMENTED / VERIFIED）

[C18](../../../specs/003-cpu-architecture/contracts/core.md)只改变不同block的索引组织。Ways默认1保持原直映；cpu.u_predictor显式Ways=2，BtbEntries=32仍指总项，因此实际16set×2way。每项仍单position/target/2bit counter；同block另一word覆盖现有项，不能把两way理解为双slot。没有Local/GShare/辅助表或投机恢复。

`Sets=Entries/Ways`，`SetBits=$clog2(Sets)`。`lookup_index`对query_pc_i和train_pc_i分别读取沿前registered valid/tag；Ways2取block低SetBits定位连续两项，先匹配有效Tag，否则way0空优先、way1空其次、都满按`replace_q[set]`选victim。索引选择在always_comb中求值，表状态改变即使PC保持也必须重算；不能将依赖隐藏数组的函数当只依赖PC的连续调用。

新增replace_q每set1bit（32总项/2way为16bit）；仅is_control_i&&actual_taken_i退休沿置为`~index_train[0]`。NT训练只更新原匹配counter，不分配或改变替换；非control只失效匹配位置；reset/clear清valid和replace。训练/query同沿仍读旧状态，不组合前递新训练。RAS仍原退休hint共享栈、StrongAllocate原政策、上wordquery屏蔽低position不变。

| 场景 | 选中/更新 |
|---|---|
| 两Tag之一匹配block | 选该way，position不匹配也不另分配；首次taken可覆盖原位置 |
| 两way无匹配、存在invalid | way0优先，其次way1 |
| 两way均有效无匹配 | replace_q指定victim；taken写后置另一way为下个victim |
| same-entry NT / 普通非control | counter训练 / 对应valid失效，替换位不更新 |
| query维持同PC而另PC训练替换 | always_comb重选，必须立即看到沿后新表 |

[定向](../../../tb/core/tb_predictor_two_way.sv)覆盖常量query、block冲突、替换/空项、同block覆盖/upperword、首次NT、clear/reset同沿与RAS；[Python向量对照TB](../../../tb/core/tb_two_way_vectors.sv)32/8强、16/0强、32/8弱各512向量核query/物理way表项/RAS。模型复用T062、额外假设只在T063隔离证据。实际CoreMark179048次query/索引表项/RAS、263886退休与5076 EX Redirect逐项一致；14控制/49适用ISA/Spike/默认Ways1黄金通过。

采用有明确代价：周期245871→244076、全条件方向88.7709→90.0352%，own-slot BHT91.3230%(32592)→91.1859%(33764)，不可混用分母。实际修855/增227/净628，不把BTB减少的Miss全作收益。两次PDS7262LUT/6002FF/8DRM/4APM、WNS+0.342ns，相较T061多515LUT/47FF，仍通过100MHz；没有宣称LUT效率/估算Fmax或跨seed改善。[完整报告](../../evidence/rtl/T063/predictor-opt-20261017-01/analysis.md)记录全部PC和相反证据。正式十秒/实板NOT RUN，faults.S mtval独立BLOCKED。
