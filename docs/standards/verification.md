# 验证与交付门禁

**强制**要求落到 Spec Kit plan/tasks 的真实命令、通过条件与证据；**建议**可按范围裁剪；**待实测**不能写 PASS。Lint、仿真、独立参考与物理/性能证据各自说明边界。

## 强制门禁

| 层次 | 所需检查 | 通过条件/限制 |
|---|---|---|
| Lint/编译 | 固定语言/filelist/宏/库/工具；检查位宽/符号、latch、多驱动、组合环、非法配置与未连接接口 | 无未处理错误；警告逐项修复或给出范围化理由；语法成功不证明功能 |
| ModelSim | 功能变更先复现预期功能 RED，再最小 GREEN；plan 指定定向/集成/整核及配置矩阵，真实 Vendor RAM 另验证 | testcase 非零执行，预期结果一致；解析 transcript/断言与结束标记，不能只看工具退出码；超时、缺日志、未加载镜像均 FAIL/BLOCKED |
| ISA 差分 | 固定 ISA/特权版本、ABI/编译器、镜像、seed 与独立 ISS；对齐按序提交身份与 PC/指令/寄存器/CSR/访存/异常 | 非零退休比较、零不一致；覆盖 M 边界、CSR 权限、双槽依赖、精确异常、单次 store/MMIO/取消排空等选定范围；不以同 RTL 派生模型自证 |
| 断言 | 定义请求接受/响应消费/退休，保持/背压、取消/排空、异常年龄及副作用资格；复位屏蔽限定有效窗口 | 零失败并有非零触发/有效观察；vacuous pass、未绑定断言或观测窗口为零不能验收 |
| 覆盖 | plan 将需求映射到定向场景、协议/ISA/配置交叉及覆盖门槛；记录 seed、次数、遗漏和豁免理由 | 达到任务已审查门槛；不机械要求所有 RTL 100%；筛选/有界模型不能冒充完整联合回归 |
| PDS | 功能门通过后核对双板器件、RAM/IP/约束与新鲜布局后报告 | 满足 [FPGA 标准](fpga-design.md) 时序/资源要求；未运行/旧配置报告不能借用，布局后合格再生成正式 bitstream |
| CoreMark | 固定源码版本、编译器/flags、迭代与官方有效计时规则、频率来源、固件/初始化 IP/bitstream 身份 | 完整正确性/CRC 与正式 performance；CM/MHz = iterations/s ÷ 实测/确认 MHz；目标 ≥3.9，CALIBRATION/短窗/截断串口不能代替；仿真与板上结果单列 |
| Review/收尾 | 实际读取 tracked diff、untracked 正文、验证日志；核对需求、质量、测试有效性、未解决项及保护边界 | unresolved 为空才 close；self-review 明示；git working/index diff --check，选择性提交；失败原始证据不可清理 |

不相关门禁在 plan 写 N/A 与理由，硬件合入/正式交付所需项不能因工具缺失变为 N/A。重大架构、安全/破坏性行为按 AGENTS 的授权边界执行。

## PDS 2025.2 校准（强制）

文档编号/版本与印刷页偏移见 [官方依据](fpga-design.md#官方依据与检索边界)。工程门槛落到实际任务，不能以文档阅读代替硬件验证。

| 门禁 | 执行与判定补充 | 官方依据 |
|---|---|---|
| 断言执行 | ADS解析后忽略 immediate/deferred/concurrent assertions及sequence/property/clocking/`bind`/expect/let；综合通过不证明它们存在或执行。仿真明确断言开关、绑定实例、非零有效触发与故意违例负例；仅零报错不能PASS | [ADS-L] §2.13.1–2.13.7，p76–78 |
| 功能库/后仿 | 固定LOGOS2实际功能库、编译器/版本/filelist及初始化输入。安装的 `arch/vendor/pango/verilog/simulation/GTP_DRM36K_E1.v` header标注 `Fake module`，单编译此声明不能声称真实RAM验证；有 `simulation/modelsim10.2c/common_lib/logos2_primitive.vp`/`logos2_lib.vp` 模型候选，须证明成功加载与非零读写/初始化/OCE/冲突规避测试。库编译usim为GTP前仿、vsim为VOP后仿；行为/GTP综合后/布局后功能/SDF时序仿真资格分别记录。目录名10.2c与手册支持ModelSim/Questa不证明本机2020.4兼容 | [SIM] §3.1，p4–5；§3.2，p7；安装声明/模型为静态线索 |
| 布局后时序 | 保存Slow/Fast的setup/hold/recovery/removal/minimum pulse width与Clock Interaction、Check Timing。检查no_clock、缺I/O delay、partial min/max、loop/latch；只填I/O min或max时工具假设另一项相同，不能当完整板接口约束。Fmax仅考虑同域最差路径、不考虑跨域；禁止单凭Fmax≥100MHz声称收敛。工程验收：10ns目标下所有适用检查无负余量/失败、未约束项和unsafe CDC/PhaseError/例外逐项审查 | [PDS] §3.6.2.3，p192–198（Fmax限制p197） |

## 证据规则与当前可执行入口

- 每次运行用新 evidence 目录；记录提交/dirty diff、配置、命令 argv、版本、seed、输入 SHA256、退出码、原始 stdout/stderr/报告、断言/比较/覆盖数量与限制。保留成功和失败结果；不同配置分别判定，不跨配置借用资格。
- `scripts/workflow_gate.py` 为本地事实门禁，不判断硬件测试语义、不提供沙箱。Review 保存 tracked `changes.diff` 与 `untracked-files.json`（原始字节 base64、可解码 UTF-8 正文及身份）；排除当前任务 evidence 树防递归。其自身证据靠 record 哈希核验，ignored IP/工具/外部输入须显式审查和固定身份。
- 当前可执行自检：`./scripts/check-stage0.ps1`、`./scripts/check-stage0b.ps1`；Python 环境按 README。它们只验工作流/配置。尚无 V2 Lint/filelist/ModelSim TB/ISS/PDS/CoreMark runner，硬件各项 BLOCKED，本轮 NOT RUN。
- Stage 1 的每个硬件任务先落实 **真实命令、日志判定、正反例、超时/失败退出、所需许可与权限**，再执行对应门禁。不得把 pyslang 语法检查、波形查看或工具存在视为上述全套通过。

## 建议与待实测

优先用小定向场景定位首次分歧，再扩大整核/系统回归；将随机 seed、覆盖数据库与人工判定关联。实际 ISA/CSR/中断范围、独立 ISS、覆盖门槛、联合回归、双板物理与性能指标由 feature 明确，当前不预设实现参数。
