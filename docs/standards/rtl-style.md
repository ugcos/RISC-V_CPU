# RTL 编码与接口标准

适用：V2 手写 SystemVerilog/Verilog；生成 IP 保持原样。**MUST（强制）**是合入要求，**SHOULD（建议）**是可说明理由的风格，**OPEN（待确定/实测）**须归入 feature 决策与证据。本文件不选择缓存、总线、槽位能力或队列参数。来源编号见末尾；PDS 支持范围优先于通用编码指南，不能以风格规则覆盖官方技术约束。

## 强制要求

| 项目 | 要求 | 验收 |
|---|---|---|
| 语言/综合 | 在 plan 固定语言版本、filelist、宏及工具；禁止可综合路径中的 TB delay、force、未获工具支持的仿真构造；禁止隐式 net、意外 latch、多驱动/组合环 | Lint/编译/综合诊断逐项处理；有意特殊结构写需求与实现依据 |
| 位宽/符号 | 端口、常量、比较、移位、截断与扩展的宽度/符号明确；跨 signed/unsigned 显式转换；先扩展再做需保留进位的运算 | 0/最大值/负值/溢出边界定向测试；不得依赖无尺寸常量的隐含截断 |
| 时序逻辑 | 时钟过程对状态使用非阻塞赋值；组合过程使用阻塞赋值并覆盖所有输出/分支；同一寄存器只有一个时序所有者 | 无意外锁存/驱动冲突，保持/使能/flush/优先级行为可复现 |
| 复位 | 规格明确极性、同步/异步、优先级、每域释放及复位后可见状态；架构状态/valid 的复位责任明确；不为未验证的数据阵列强加整阵列 reset | 冷启动、运行中复位及旧响应处理；RAM reset 能力见 FPGA 标准 |
| 参数化 | 参数范围与依赖明示；防止 $clog2(1)=0、零宽向量、越界索引和非法 generate；非法配置在 elaboration/任务检查中报错 | 最小/默认/边界合法配置编译与行为验证，非法配置负例 |
| 模块接口 | 核实真实 header/实例；显式命名端口连接；定义请求接受、响应消费、背压、取消排空及提交身份；跨域接口单列 | 连接/宽度检查、保持与同拍交接、取消/异常年龄测试；store/MMIO 副作用单次且年龄正确 |
| 未知态 | 不用 X/don't-care 隐藏可见行为；内部未知态定位来源与资格；断言/比较屏蔽仅按协议定义的 invalid 状态 | 有非零有效观察；X 传播与非法输入负例不能被静默掩盖 |

SV 优先用 `always_ff`/`always_comb`；需 Verilog 时用等价的时钟过程和 `always @*` 完整赋值。使用 `default_nettype none` 时在文件边界恢复，避免污染 Vendor 文件；对不能改的生成物从连接/诊断核实隐式网络。

## PDS 2025.2 ADS 校准（强制）

来源编号/版本见 [FPGA 标准的官方依据](fpga-design.md#官方依据与检索边界)。下列是工程合入要求，硬件验证仍需真实入口。

| 项目 | 可执行要求与官方依据 |
|---|---|
| SV 子集/编译单元 | ADS 支持 `always_comb`/`always_ff`，两者 LHS 不得由其他过程写；组合过程不得含 timing/event/wait 等控制。不能据此宣称完整 IEEE 1800 支持。固定语言模式、文件顺序、宏/include 与 MFCU/SFCU 策略并对齐仿真；ADS 默认 MFCU，二维数组端口需启用 SV。[ADS-L] §2.4–2.5.1，p25–26；[ADS-S] §9.5.1，p188 |
| RAM 初始化例外 | 允许按 ADS RAM 推断支持的 `initial` 数组赋值/`$readmemb`/`$readmemh` 固定上电内容，记录初始化文件身份并验证实际映射/加载；不把它当运行时 reset 或允许任意可综合 `initial`。分布式 RAM 为异步读，Block RAM 为同步读；LOGOS2 对应 `GTP_DRM36K_E1/GTP_DRM18K_E1`。[ADS-L] §7.1–7.1.1，p134–136 |
| 综合属性 | 属性名、对象及放置渠道必须在 ADS 手册有依据，核日志和 Map 报告；如 `syn_keep/syn_preserve` 不支持 FDC/global，不照搬别家属性。`PAP_DSP_STYLE` 等价 `syn_dspstyle`，`block_mult`/`logic` 指向 APM/LUT，但不证明周期/时序资格。[ADS-S] §8.2，p66–68；§8.2.7，p89–90 |
| RAM/仿真分歧 | 默认不使用 `syn_ramstyle=no_rw_check`：官方指出它不插入读写检查 bypass，可能造成 RTL/综合后仿真不一致。例外须先明确无碰撞契约及证明、后仿差分；`hrm288k` 仅 PG3T500，不能用于目标 LOGOS2。`translate_off/on` 会移除代码，不得在其中隐藏设计功能/副作用。[ADS-S] §8.2.18，p125–126；§8.2.28，p161–163 |

断言、`bind` 等的 ADS 忽略规则及仿真执行门见 [验证标准](verification.md#pds-20252-校准强制)。

## 实现规则与检查

下表适用于新写/修改的手写 RTL；迁移的参考和 Vendor 文件不做全局风格重写。MUST 属于本项目的合入契约；来源说明技术依据或结构参考，不表示参考工程强制采用同一规则。检查需在任务中落实实际命令/用例，当前能力见末尾。

| ID | 等级 | 适用范围 | 规则 | 来源与可执行检查 |
|---|---|---|---|---|
| R01 | SHOULD | 命名/排版 | 新模块/实例/信号用 lower_snake_case；端口方向后缀 `_i/_o`，低有效标记 `_n` 在方向后缀前，状态 `_q/_d`，类型 `_t/_e`。新 parameter/localparam 默认 UpperCamelCase；修改已有模块可沿用其 ALL_CAPS，不全局改名。按项目 .editorconfig 使用两空格缩进、不用 tab，UTF-8/LF/末尾换行；控制分支用 begin/end，约100列为建议；不把排版与行为重构混在一起 | [LR] Naming、Indentation、Begin / End；[IB] controller；Review 对照下方示例及 [.editorconfig](../../.editorconfig)，可用 formatter/lint、git diff --check；100列不是综合限制 |
| R02 | MUST | 接口注释/契约 | 注释解释原因、单位、延迟、资格、优先级、合法配置和风险；请求接受、响应消费、退休/异常身份分别命名。TODO 指向 Spec Kit 任务/OPEN，不用“已验证”代替证据；注释与逻辑变化同步 | [LR] Comments；[OT-H] Detailed Specification；[BI] pipe_ctrl；逐接口对照规格与定向测试，不只看命名 |
| R03 | SHOULD | 模块组织 | 一个文件一个主要模块/清晰职责；端口按时钟复位和协议分组，声明→组合/next-state→状态更新→实例/断言组织。共用类型放有实际消费者的 package，派生量用 localparam；generate 块命名，函数优先 automatic、纯组合、明确输入/返回类型，无隐藏状态/副作用。不为排版新增薄空模块 | [LR] Module Declaration、Package Dependencies、Functions and Tasks；[IB]；编译固定 package/filelist 顺序，审查依赖和重复定义 |
| R04 | MUST | 组合/时序过程 | assign 或 always_comb / Verilog always @*；所有路径赋值、临时变量先写后读。时钟状态只用 NBA，组合只用阻塞；每个状态一个 owner，同一位的多次 NBA 改成互斥分支或先算 d，优先级显式。纯组合函数也不得形成 latch；禁止靠手写敏感表维持正确性 | [LR] Combinational Logic、Sequential Logic；[ADS-L] §2.4–2.5.1 p25–26；[UE] 敏感表仅作结构参考；Lint/编译诊断，输入单独变化、保持/flush/同拍交接测试 |
| R05 | MUST | FSM/译码 | 默认完整赋值，非法状态/指令不授权写回、store、CSR 等副作用；非法处理策略另由规格决定。禁 casex 及 full_case/parallel_case；casez 仅用于明确的掩码译码且检查选择量已知/分支不重叠。unique/priority 须符合真实互斥/优先语义，default 和独立合法性检查不能省略 | [LR] Case Statements、Don't Cares；[OT-DV] Security & Error Tests；Lint、非法/未知状态负例、状态转移和重叠译码测试；default 存在时 unique 不保证报告未匹配 |
| R06 | MUST | 运算/位宽 | 常量、端口、比较、索引、移位、拼接/切片、中间值显式宽度/符号；先扩展后保留进位/乘积，再显式切片。拼接和切片可能丢 signed，$signed 只改解释不增宽；不可把混合 signed/unsigned、三目分支或 unsized literal 的隐式转换当设计。RV32 M 高半乘法、DIV/REM 除零与最小负数/-1 的结果按所选 ISA 契约验证 | [LR] Signal Widths、Signed Arithmetic；[IB] alu 的扩展/比较；Lint signed/width 诊断，独立算术参考测试0/边界/符号组合/移位0与最大/除零溢出 |
| R07 | MUST | 参数/generate/数组 | 参数类型、合法范围和依赖固定；$clog2(1) 最小宽度保护不能让 Depth=0 合法。非2幂深度需索引界限契约和非法输入检测。只暴露可验证配置，不用 defparam/全局宏隐式改模块参数；宏仅限有来源的编译选项/兼容层。非法配置在任务配置检查/elaboration 阶段拒绝，不只依赖综合会忽略的 $fatal/断言 | [LR] Parameterized Objects、Dynamic Array Indexing；[ADS-L] 断言忽略见验证标准；最小/默认/最大合法参数编译与功能，0/非法组合负例 |
| R08 | MUST | reset/初始化 | 规定极性、同步性、域、优先级和可见状态；valid/控制复位责任明确。数据不复位仅在 invalid/未初始化不会被消费的契约及测试下允许。运行时 reset 与 FPGA 上电初始化分开；异步释放/CDC、RAM reset 按 FPGA 标准，不照搬 lowRISC 全局异步低有效策略 | [LR] Resets（需适配）；[RAM] §2.7.3–5 p69–72；冷启动/运行中复位/旧响应/失锁与逐域释放测试，Map reset/fanout 报告 |
| R09 | MUST | ready/valid/副作用 | 在指定时钟沿，以实际协议定义 fire；ready/valid 接口通常为 valid && ready，不能只用 valid 触发一次性副作用。背压下 valid 与 qualified payload 稳定，协议明确的取消例外除外；定义同拍弹出/填入、reset/flush 优先级，避免 ready 组合环。发起、接受、响应消费、退休各自记录资格 | [BI] valid/accept/stall；[OT-DV] Assertions；定向背压/交接/取消测试，稳定性/计数/身份断言和非零触发；事件接收器不能假定 ready/valid 通用契约 |
| R10 | MUST | CPU 流水线/双槽 | valid、PC/指令、目的寄存器、结果、异常及事务身份随同一推进事件更新/保持；每级独立定义 enable，不能用一个前端 hold 推断所有执行推进。flush 区分年轻工作取消与已接受事务排空；老槽异常/redirect 抑制年轻副作用。不得凭清 valid 丢掉仍需接收的响应 | 项目接口/年龄要求；[BI] 流水资格结构；[IB] multdiv hold；覆盖 RAW/WAW、保持中完成、flush+stall、迟响应、双槽异常年龄及独立提交比较；具体槽能力/ID/队列由 Stage 1 确认 |
| R11 | MUST | X/仿真综合一致性 | 手写功能 RTL 不用 'x/'z 表示优化 don't-care（板级三态 IO 按实际原语契约例外）；功能控制/有效数据保留4态观察。屏蔽未知值只能依据 invalid 契约；已知性检查不能因附加内部条件掩盖真实错误。TB 可在 invalid 时注入 X；不照搬其他仿真器 xprop 参数 | [LR] Don't Cares；[OT-DV] X-Propagation；4态仿真、故意违例负例及断言非零观察；2态解析/模拟不能证明无 X，ADS忽略断言不能授予资格 |
| R12 | MUST | 变更/优化审查 | 功能变更须通过 plan 定义的相关功能验证；更新延迟/复位/协议时同步测试和独立参考对齐。PPA 收益声明、基于 PPA 的采用或取舍须有可比的 PDS 证据及同配置功能回归；未测只标候选，不能以 operators 数量或 HDL 行数判 PPA。普通 RTL 修改不自动要求完整布局布线，按映射/约束/时序风险在 plan 明确所需检查；纯注释/排版说明功能验证不适用理由 | [OT-H] Full Design；[PDS] §3.6.2.1 p178–181；本项目证据门禁；声明 PPA/决定优化取舍时执行下文 A/B，正式交付仍按 FPGA/验证标准物理门，不借旧配置成绩 |

**R01 默认示例（SHOULD）**：模块 `decode_stage`、实例 `u_decode_stage`；时钟/复位端口 `clk_i`、`rst_ni`（仅示意低有效命名，不指定复位策略）；握手 `req_valid_i`、`req_ready_o`；流水状态 `ex_pc_q/ex_pc_d`，写回端口 `wb_rd_addr_o`，退休事件 `commit_valid_o`；结构体/枚举类型 `issue_payload_t/ctrl_state_e`；参数/派生量 `DataWidth/AddrWidth`。这些名称不定义槽位、接口或事件资格；仍须由规格确定。`.editorconfig` 只对 HDL 扩展名设置格式，不批量重写既有文件或 Vendor IP。

**R02 模块接口注释示例（MUST：契约准确；SHOULD：简短组织）**：以下描述 E8 的内部缓冲，不增加模块或逐行翻译代码；实际模块必须按自身协议修改，不能沿用不成立的承诺。

```text
// 时钟域：所有端口属 clk_i 上升沿；rst_i 为同步高有效复位。
// 握手：输入接受/输出消费分别为 in/out 的 valid && ready；reset/flush 时均禁止。
// 延迟：输入接受后最早下一上升沿消费，无组合直通；背压可延长等待。
// 背压：out_valid_o && !out_ready_i 时保持 valid/payload，reset/flush 取消除外。
// Flush：flush_i 丢弃内部 token，优先级 reset > flush > 交接；无外部 outstanding。
// 边界：不能撤销已接受的总线事务；外部响应排空必须另有接口契约。
```

**SHOULD（FSM 组织）**：优先 enum 状态、组合 next-state/输出与单一时序更新两过程，Moore/Mealy 输出资格写清；简单计数/使能不强制引入 d 网络。**OPEN**：FSM 编码、安全恢复、reset 具体策略、信号/类型约定的局部豁免由 feature 确认，禁止声称 enum/one-hot 一定更快更小。

## 简短正反例

以下为独立、互斥的说明片段；同一组 BAD/GOOD 不能同时放进模块。省略模块壳和时钟/接口声明的片段须由任务补齐契约。这里做语义说明，未授予 ModelSim/ADS 编译或综合资格；不是可直接移植的 CPU 实现。

### E1：完整组合赋值与求值次序（R04）

```systemverilog
// BAD: b_i 改变不触发该过程；sel_i=0 还会保持历史 y_o。
always @(a_i or sel_i) begin
  if (sel_i) y_o = a_i + b_i;
end
// BAD: always_comb 不是反复迭代求解；tmp 被写，不保证重触发。
always_comb begin
  y_o = tmp;
  tmp = a_i;
end
// GOOD: 先写后读，每条路径赋值。宽度/是否保留进位另按 R06。
always_comb begin
  tmp = a_i + b_i;
  y_o = '0;
  if (sel_i) y_o = tmp;
end
```

检查：固定 a/sel 只改 b；sel 从1变0；a 多次变化。不能靠 TB 的输入恰好同拍变化隐藏漏敏感表。

### E2：寄存器链与赋值调度（R04）

```systemverilog
// BAD: b_q 同沿读取更新后的 a_q；与其他时钟过程还可能竞态。
always @(posedge clk_i) begin
  a_q = d_i;
  b_q = a_q;
end
// GOOD: b_q 接收上一周期 a_q。片段仅示意两级延迟，复位另定。
always_ff @(posedge clk_i) begin
  a_q <= d_i;
  b_q <= a_q;
end
```

检查：连续两个不同输入，第二级在相应周期得到前一级旧值；不是“换成 NBA 就已证明流水正确”。

### E3：在截断前保存进位（R06）

```systemverilog
logic [7:0] a_i, b_i, narrow_sum;
logic [8:0] bad_sum, good_sum;
// BAD: 中间8位结果已经丢了 carry，后面的9位接收者不能恢复。
assign narrow_sum = a_i + b_i;
assign bad_sum = {1'b0, narrow_sum};
// GOOD: 明确两个9位 unsigned 操作数；若规格只要低8位再显式切片。
assign good_sum = {1'b0, a_i} + {1'b0, b_i};
```

检查：8'hff + 8'h01 的完整结果应为9'h100；模256结果为8'h00，两种接口语义不要混淆。乘法同样先确定数学结果宽度/符号，不能先窄截断再取 MULH 高半。

### E4：算术右移由左操作数的 signed 决定（R06）

```systemverilog
logic [31:0] value_i, bad_shift, good_shift;
logic [4:0] shamt_i;  // 本例契约为0..31；不是所有移位接口的默认规则。
assign bad_shift  = value_i >>> shamt_i;  // BAD: value_i unsigned，仍填0。
assign good_shift = $signed(value_i) >>> shamt_i;  // GOOD: 按符号位填充。
```

检查：32'h8000_0000 右移1，分别得到32'h4000_0000/32'hc000_0000。拼接后若需 signed 要再显式转换；signed 除以2幂向零取整，不能无条件替换为对负数向下取整的算术右移（如 -3/2=-1，而 -3>>>1=-2）。

### E5：非法/未知译码不能获得副作用资格（R05/R11）

```systemverilog
// BAD: casex 把选择值中的 X 当通配符，2'bx1 可误命中并写入。
always_comb begin
  write_en = 1'b0;
  casex (op_i)
    2'b01: write_en = 1'b1;
    default: ;
  endcase
end
// GOOD: 普通 case 精确匹配；valid 时 op 已知/合法仍须独立断言。
always_comb begin
  write_en = 1'b0;
  case (op_i)
    2'b01: write_en = valid_i;
    default: ;
  endcase
end
```

FSM 同理先置副作用为0和 state_d 保持，再逐合法 enum 状态更新；default 报告非法状态并按已批准策略恢复/报错。例中的默认禁写不证明已检测错误；测试 valid=1/op=x1、非法编码和所有合法状态。不要凭 unique + default 代替已知性/合法性断言。

### E6：Depth=1 保护与非法配置是两件事（R07）

```systemverilog
parameter int unsigned Depth = 1;  // 契约：Depth>=1，0须在配置检查中拒绝。
// BAD: Depth=1 得到[-1:0]范围，不是合法的“0位地址”。
localparam int unsigned BadAw = $clog2(Depth);
logic [BadAw-1:0] bad_index;
// GOOD: 类型始终有位；范围守卫不等于允许非法配置/错误地址静默通过。
localparam int unsigned AddrWidth = (Depth > 1) ? $clog2(Depth) : 1;
logic [AddrWidth-1:0] index_i;
logic [31:0] words [Depth];
logic [31:0] read_data;
assign read_data = ($unsigned(index_i) < Depth) ? words[index_i] : 32'b0;
```

本例是组合数组范围示意，**不能当同步 DRM 模板**。Depth=1 的 index=1、Depth=3 的 index=3 应触发独立非法地址检查；返回0仅防越界传播，不能让负例 PASS。Depth=0 必须在任务入口拒绝，而非因 AddrWidth=1 宣称合法。

### E7：单次副作用由接受事件触发（R09/R10）

```systemverilog
// BAD: valid 在背压下保持多拍，若接收端每拍执行将重复写。
assign store_we_bad = req_valid_i;
// GOOD: 本例接收端约定 req_ready_i=1 才在本沿接受；其他资格另审。
assign req_fire = req_valid_i && req_ready_i;
assign store_we = req_fire && req_is_store_i;
```

检查：valid 连续3拍而 ready 仅末拍为1，接受/写入各一次。发起请求前须已完成年龄/提交资格判断；已被总线接受的写不能随后靠 flush 清计数“撤销”。这个片段没有实现 store buffer 或证明精确异常。

### E8：单项弹性缓冲的 valid/payload 同步推进（R08–R10）

契约限于**同域、无外部 outstanding 的可取消内部 token**；本例同步高有效 reset，flush 同拍禁止输入接受/输出消费并丢弃已有项，优先级 reset→flush→交接。仅下述契约允许取消；不能用于撤销已接受总线请求或直接套作全 CPU flush。

```systemverilog
logic valid_q, take_in;
logic [31:0] data_q;
// BAD: 无视 ready/保持/flush，可能覆盖尚未消费的 payload。
// always_ff @(posedge clk_i) if (in_valid_i) data_q <= in_data_i;

assign out_valid_o = !rst_i && !flush_i && valid_q;
assign in_ready_o  = !rst_i && !flush_i && (!valid_q || out_ready_i);
assign take_in = in_valid_i && in_ready_o;
assign out_data_o = data_q;  // invalid 时不可消费；不要求数据 reset。
always_ff @(posedge clk_i) begin
  if (rst_i) begin
    valid_q <= 1'b0;
  end else if (flush_i) begin
    valid_q <= 1'b0;
  end else if (in_ready_o) begin
    valid_q <= in_valid_i;
  end
end
always_ff @(posedge clk_i) begin
  if (take_in) data_q <= in_data_i;
end
```

检查：空项填入、满项背压保持、仅弹出、同沿弹出并填入、flush+stall/valid/ready、reset 中零接受；统计输入/输出/取消 token，除取消外无丢失/重复且数据顺序相同。ready 组合路径须在集成后查环/时序；PC/异常/ID 等附带字段若存在，必须与 data 使用相同 take_in，而非另套全局 hold。

## PPA 候选的实现与验证

**MUST（所有手写优化候选）**：先列功能不变量与可反驳的 PPA 假设，功能变更按任务范围验证；在声明收益或基于 PPA 决定采用/取舍前执行下方 A/B。未测候选保持 **OPEN**，不要求每次普通 RTL 修改完整布局布线。下表建议实现均为 **SHOULD**，资源/时序/功耗收益均为 **OPEN**，不能由代码形式、属性或参考核成绩推断。引用 [FPGA 标准](fpga-design.md#logos2--ads-技术校准强制) 的官方映射约束和 [验证门禁](verification.md#强制门禁)，不重复规定 IP 参数或 CPU 配对能力。

| 候选/适用条件 | SHOULD：建议实现 | MUST：语义风险与检查 | OPEN：收益判定/依据 |
|---|---|---|---|
| 缩窄计数/索引/中间值：有已证明的范围 | 区分值范围与进位/饱和/环回，localparam 推导最小合法宽度；只在输出契约明确处切片 | 溢出、比较上下文、非2幂越界、地址别名；边界/非法配置及独立算术参考 | Map LUT/FF与完整路径；[LR] Signal Widths，[PDS] Map；不能靠减位数宣布改善 |
| 算术化简/移位/比较：数学域固定 | 显式 signed/扩展，先写清低半/高半及舍入；简单运算符为可读基线，再与拆分/常量化候选比较 | signed/unsigned 乘积、进位、DIV/REM 特例；除法换移位、加法重排的截断/溢出必须证明等价 | APM/LUT/寄存/延迟实测；[IB] alu/multdiv、[UE] 桶移位仅供结构学习，不代表手工网络比运算符快 |
| 共享 ALU/乘除法：互斥或有明确仲裁 | 需求定义端口、接受率/II、结果身份和冲突仲裁后，用明确 Mux/仲裁封装共享 | 新结构冒险、双槽组合/RAW、stall/flush/饥饿/年龄；完整功能及吞吐/CPI回归 | 资源下降可能伴随Mux延迟/CPI上升；[IB] multdiv共享结构、[BI]；共享策略由 Stage 1 定 |
| RAM 推断：同步读/端口契约能满足接口 | 按官方模板写 clocked read/write 或独立 IP wrapper；固定模式/latency/byte enable/初始化，不强加 array reset | 同址冲突、输出保持/OCE、partial write、复位后资格；真实 Vendor RAM/初始化和后仿门 | Map 确认 DRM/分布式/FF/级联，不因声明 array 推断 Block RAM；[ADS-L] §7.1 p134–140、[RAM]见FPGA标准 |
| DSP/APM 推断：宽度/符号/寄存能映射 | 明确乘积宽度和所需截取，再选择原生乘法或 IP/受支持属性；CE/reset与结果 valid 对齐 | MULH/MULHSU/MULHU 扩展、内部流水延迟、暂停/取消；真实模型和整核差分 | APM数量/级联/fabric寄存及关键路径；[ADS-S] §8.2.7 p89–90、[APM] §2.7.1 p35–36；不承诺32×32单APM单周期 |
| Mux/译码：互斥或优先关系已知 | 互斥用完整 case，优先用清晰 if/else；候选 balanced/one-hot 网络须写互斥和非法选择契约 | one-hot 多选OR错误、优先级改变、X掩盖、扇出；重叠/非法选择/最大路径测试 | 综合会变换结构；查Map与布局后选择→结果/高扇出路径，[LR] Case Statements；平衡写法未必更快 |
| reset/CE 简化：invalid 数据确实不消费 | 只对必需状态 reset，其余用valid资格；时钟使能表达保持，不用逻辑 AND 门控时钟 | 启动/热复位泄露旧值，清元数据误丢事务，reset/CE冲突或不同步；定向复位/旧响应与稳定性检查 | reset/CE负载、RAM/APM映射及布线路径；[RAM] p69、[PDS] Clock/Reset/CE；去reset不自动证明PPA改善 |
| 流水切分/寄存复制：真实关键路径有证据 | 明确阶段边界，数据+valid+异常+身份同延迟；优先局部切分，复制状态保持同一更新/reset契约 | 延迟/旁路/flush年龄变化、outstanding增加、ready环；独立提交差分、协议和CPI/CoreMark | 新寄存/控制成本及双板布局后时序；[PDS] timing限制见验证标准；是否增加级数/深度由 Stage 1 确认 |
| 降低切换：有效数据资格和活动证据明确 | 以正确 CE/操作数隔离候选减少无用翻转，不为低功耗改变合法输出/观测 | 加Mux/使能扇出、资格错误、旁路/调试误取旧值；等价功能回归及活动窗口审查 | 相同工作负载/频率/活动输入和工具功耗模型，注明估计或实测；无功耗入口/活动证据时仅报告候选，LUT减少不等于功耗降低 |

### MUST：同配置 A/B 证据契约

适用范围：PPA 收益声明及基于 PPA 的优化采用/取舍；不是所有 RTL 修改的固定执行步骤。普通功能修改仍须功能门；是否需要综合/布局检查由 plan 按风险明确，未执行的物理检查标 NOT RUN，不能据此授予时序资格。正式交付的双板物理/性能门保持不变。

1. 以一个已通过功能门的基线 A 与仅含候选改动的 B 比较；各自固定提交/dirty diff/输入 SHA256。板卡、精确器件/封装、ADS/PDS版本、top/filelist/宏/参数、IP/初始化镜像、时钟/约束、优化选项、工作负载/编译 flags 与 seed 逐项对齐。预期更改（如批准的延迟）明确列出，禁止隐含同时变更；两板各自独立 A/B，不能跨板比较归因。
2. A/B **各跑**任务所需定向、协议、ISA/整核回归及真实 Vendor 门；以退休身份对齐独立参考，不能只比固定周期输出。回归范围和未测项按 [verification.md](verification.md)；若无入口，标 BLOCKED，不以文档/语法成功代替。
3. 资源收益须有可比的 PDS Map 总量/By Entity（LUT、FF、DRM、APM及fabric寄存）；时序收益或含时序目标的优化取舍须有 A/B 新鲜布局后时序，分析关键路径/扇出/布线及适用的全corner检查，只看综合 Fmax 无效。仅 Map 的面积结论不能证明时序达标或总体 PPA 更优；未测维度明确保留。改变吞吐/延迟还要测有效配对、等待/CPI与完整 CoreMark正确性/性能，不能以频率收益隐藏CM/MHz退化。
4. 报告面积、时序、性能/功耗的实际取舍。配对 seed 保持一致；单seed仅证明该布局结果，小幅收益需计划中的多seed配对复测，不能称普遍改善。没有功耗模型/活动或板测则功耗 NOT MEASURED。功能合格与PPA采用是两项结论，候选可因无收益保留为参考；不得调整 false/multicycle 例外掩盖真实功能路径。

## 来源与适配边界

这些规则按项目用途选择性改编；短例子为本项目说明，不复制整核或整份指南。lowRISC 文档为 CC BY 4.0，注明来源并作 Pango/项目适配；OpenTitan/Ibex/biriscv 为 Apache-2.0，ultraembedded/riscv 为 BSD-3-Clause，Vendor 子目录须另核许可。固定线上正文与读取输入哈希见 [本轮来源记录](../evidence/rtl-guidelines/20261014-01/T005/sources.json)。

| 编号 | 阅读来源/定位 | 使用边界 |
|---|---|---|
| LR | [lowRISC Verilog Coding Style Guide](https://github.com/lowRISC/style-guides/blob/9c15ff5dce23eef969e00ab3715153967419eadd/VerilogCodingStyle.md)，commit 9c15ff5；Naming、Comments、Module Declaration、Combinational/Sequential Logic、Case Statements、Signal Widths、Signed Arithmetic、Parameterized Objects、Functions and Tasks | 采用语义/组织方法；100列、参数大小写为建议，不导入ASIC全局复位约定或未经ADS验证的构造/宏 |
| OT-H | [OpenTitan Designing Hardware](https://github.com/lowRISC/opentitan/blob/2127a9dd6f20045f6613c1d017a8f1eff360b19a/doc/contributing/hw/design.md)，commit 2127a9d；Detailed Specification、Full Design、Top Level Inclusion | 规格/增量审查方法，继续使用 Spec Kit，不引入 Google Docs/Hjson/reggen 流程 |
| OT-DV | [OpenTitan DV Methodology](https://github.com/lowRISC/opentitan/blob/2127a9dd6f20045f6613c1d017a8f1eff360b19a/doc/contributing/dv/methodology/README.md)，同commit；DV document/Testplan、Assertions、Regressions、Coverage Collection、X-Propagation、Reviews | 学习独立检查、需求覆盖和未知态负例；VCS/Xcelium xprop、UVM/DPI与覆盖命令不作为本机ModelSim可用入口，也不照搬覆盖百分比 |
| IB | [本地 Ibex 身份](../reference_inventory.json)；`C:/Project/riscvcpu/references/ibex-master/ibex-master/rtl/ibex_controller.sv`（header/状态），`ibex_alu.sv`（adder/Comparison），`ibex_multdiv_fast.sv`（mult_hold/共享adder） | ZIP快照、提交未知，含扩展配置，不能当纯RV32IM规格；借鉴显式扩展、资格和结构，不承诺其延迟/PPA |
| BI | 同一[参考清单](../reference_inventory.json)；`C:/Project/riscvcpu/references/biriscv-master/biriscv-master/src/core/biriscv_pipe_ctrl.v` 的 E1 valid/accept/stall/squash、payload与exception更新 | 仅作流水资格结构参考，复位/冲刷优先级与双槽能力需按 V2 规格重审 |
| UE | 同一[参考清单](../reference_inventory.json)；`C:/Project/riscvcpu/references/riscv-master/riscv-master/core/riscv/riscv_alu.v` 的 ALU/shift分级 | 手写敏感表不作为新代码模板；手工移位网络不代表优于运算符推断 |
| ADS-L/ADS-S/RAM/APM/PDS | [官方文档版本/页码入口](fpga-design.md#官方依据与检索边界)及上方保留的 ADS 校准段 | 官方支持范围与实际映射/时序资格分开，官方未说明的配置/收益仍OPEN |

## 待确定与执行入口

流水级职责、双槽组合、复位地址、预测/缓存/队列、总线、中断与 CSR 范围均由 Spec Kit feature 决策。五级非对称顺序双发射是目标，不是现成实现。

实现任务须在 plan/tasks 写入 **真实命令、输入身份、预期诊断/结果及失败退出**，规则 ID 关联测试需求/豁免。验证门见 [verification.md](verification.md)，存储/时钟门见 [fpga-design.md](fpga-design.md)。

| 检查层 | 当前能力 | Stage 1 的落实要求 |
|---|---|---|
| 文档/工作流 | Stage 0/0-B 自检、Git whitespace、task-local来源/链接/保护检查可执行；示例本轮仅人工语义审查 | 保留实际命令、日志与输入身份；本轮check不解析SV、不验证PPA |
| 格式/Lint/编译 | 无V2固定filelist、formatter/lint配置或RTL runner，BLOCKED；参考Verible规则文件不等于已安装工具 | 用实际ADS/SV支持范围选择规则，禁隐式net、多owner/latch、漏敏感/读后写、width/signed/索引告警逐项处置；例外有范围/理由/证据，不全局禁警告 |
| 仿真/断言/独立参考 | V2 ModelSim TB/ISA runner尚无，BLOCKED；全局pyslang/wave绑定V1，工具存在不代表V2入口 | 把E1–E8边界与本任务协议/ISA风险落实为定向正反例和非零观察，断言执行按验证标准；格式/语法通过不是功能门 |
| PDS/PPA | 无V2构建/测量入口，本轮NOT RUN，收益OPEN | PPA 声明/优化取舍按上述 A/B；普通修改按 plan 风险检查，正式交付按双板物理门；不得从编码规范宣称实现已达100MHz或CoreMark目标 |
