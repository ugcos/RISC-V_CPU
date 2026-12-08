# 紫光 FPGA 实现标准

## 权威板型定义

型号映射仅在此维护；README 展示目标，constitution/规格模板及任务引用本表。后续变更先更新本表并审查引用。用户指定型号不等于 BOM、PDS device、引脚或布局已验证。

| 配置身份 | 使用位置 | 指定器件 | PDS 库静态标识（非已通过选型） |
|---|---|---|---|
| local | 本地板 | PG2L100H-6IFBG676 | device `PG2L100H`，package `FBG676`；明文检查脚本含 speed `-6` |
| remote | 远程板 | PG2L200H-6FBB676 | device `PG2L200H`，package `FBB676`；speed `-6` 的完整支持待核实 |

只读证据：安装目录 `arch/vendor/pango/logos2/pg2l100h/package/fbg676.eval`、`pg2l200h/package/fbb676.eval` 及各器件 `script/base.tcl` 存在对应包引用。PG2L100H 的 `check_timing_file.tcl` 含 `-6/FBG676`；PG2L200H 同名检查脚本却写 `FBG676`，与实际包目录/引用不一致，不作为选型或执行入口。完整器件索引为封装二进制，未据此枚举全部组合；完整料号中的 `I`、板卡 BOM/引脚、GUI 候选、许可与速度组合尚未验证，保留用户指定料号。

目标 CPU 100 MHz（10 ns），CoreMark ≥3.9 CM/MHz；均待正式物理/性能资格。远程板不默认授权访问实验箱、JTAG 或烧录。

## 强制要求

| 项目 | 要求 | 验收/证据 |
|---|---|---|
| Pango 同步 RAM | 明确读延迟、地址/使能采样、端口/字节写、read-during-write 同地址行为、初始化与 reset 能力；RTL 控制与实际 IP 参数一致 | 真实 Vendor 仿真模型覆盖读取/保持/冲突/partial write/初始化；综合确认映射到预期 RAM，不能用组合数组或简化 TB 代替资格 |
| 存储资格 | 数据未初始化/未完整回填不得因 valid 错误而可见；复位/失效由元数据与接口契约控制 | 定向测试及独立架构比较；若采用缓存，覆盖 victim 先失效、完整回填后置 valid、无效 word 的 partial store 等场景 |
| Vendor IP | 保存来源、PDS/IP 版本、生成配置、输入镜像和生成物哈希；固件变更重新生成对应初始化 IP，核对实际加载内容 | filelist/库/ROM 内容与交付镜像一致；不得手改 Vendor 生成实现；许可/外部绝对路径在 plan 明示 |
| 时钟/复位 | 使用受支持 PLL/时钟网络；时钟、PLL 输出、RTL 计时参数和固件频率一致；禁止未审查的逻辑门控时钟 | 每板核对主/生成时钟及周期；复位释放按域审查；改频率必须重新验证 IP/计时/布局 |
| CDC | 每条跨域信号定义来源/目的域、握手/稳定窗口及复位；单 bit 同步、脉冲/多 bit 握手或异步 FIFO 按语义选择 | CDC 清单与定向压力/复位测试；不能将任意总线逐位 2FF 当可靠传输；例外与实际同步结构一致 |
| PDS 时序 | 功能门后固定 device/filelist/宏/IP/约束/seed；检查布局后 Slow/Fast corner 的 setup/hold、recovery/removal、minimum pulse width、主/生成时钟、I/O min/max delay、例外与未约束路径 | 目标 10 ns 的适用检查无负余量/失败，未约束路径逐项有合理处置/批准；false/multicycle 需功能依据，不能掩盖失败；Fmax 非整体收敛资格，细则见验证标准 |
| 双板适配 | 分别维护板级约束、时钟/IP、资源和镜像身份；共享核与板级连接职责分离 | 每板独立解析/布局/验收；不得互借 bitstream、引脚、封装或时序成绩；构建入口限制到独立 V2 工程 |

## 建议风格

将板级 clock/reset/IO 与核接口适配集中在薄封装；用统一配置身份关联约束、IP 和验证矩阵，避免散布 device 常量。探索 PPA 时保持输入和 seed 可追溯，对单次布局比较标注限制。

## LOGOS2 / ADS 技术校准（强制）

| 项目 | 实施与验收要求 | 官方依据 |
|---|---|---|
| RAM 写模式/冲突 | 同端口 `NORMAL_WRITE` 写期间有效读数据为 Don't Care，不能一概当保持/no-change；`TRANSPARENT_WRITE` 返回新值，`READ_BEFORE_WRITE` 返回旧值。双口/简单双口同时同地址访问时禁止写入，用户逻辑规避；同端口模式不定义跨口冲突。混合宽度按实际存储重叠审查 | [RAM] §2.2.3，p24，表2-4，p28–30；§2.7.2，p69；[ADS-L] §7.1.3，p137–140 |
| 延迟/复位 | 第一级输出寄存位于 DRM，第二级位于 fabric；固定输出级数、OCE、时钟极性和保持行为并测实际延迟。reset 作用于输出，第二级只能复位为0；不得推断 reset 清空存储阵列 | [RAM] 表2-4，p29–30；§2.7.3，p69 |
| 配置/初始化/资源 | Byte Size 可为8/9，核实际子IP限制；18K多块级联不支持时钟使能、18K不支持地址锁存、64K模式不支持Byte Write，不能泛用参数。混合端口总容量一致，遵守表2-17；`.dat` 宽深按TDP的A口/SDP的写口生成初始化参数，固件更新重生成。Auto按宽深/低功耗选资源，64Kx1占2个DRM36K；核实际Map资源与级联 | [RAM] 表2-4，p27–30；§2.3.1脚注，p31；§2.7.1/4/5，p69–72 |
| APM/DSP | 固定 signed/unsigned、CE/reset及延迟；RV32 M运算的32位结果/扩展与APM切分需设计后验证，不承诺一个APM或单周期。未启用Optimal Timing/Advanced Mode时，Simple Multiplier/Multiply-Adder的Pipeline Stage 0–5依次加入无寄存/XYREG/PREG/MREG/OUTREG/INREG；INREG/OUTREG在APM外部，其余在APM内部。按实际配置覆盖stall/CE/flush与结果身份 | [APM] §2.2，p12–15；§2.7.1表2-21/22，p35–36 |
| PLL/频率 | 两目标板不能套用仅支持PG2L50M的FPLL。选用受支持类型并固定输入、VCO/分频、生成的Actual Frequency（最接近Desired的合法值），对齐约束/RTL/固件；100MHz目标不代表已实现。`lock`仅频率锁定标志，启动/失锁/复位释放策略须独立验证 | [PLL] §2.3，p14；§2.5.4表2-4脚注6，p22；§2.5.4参数说明/表2-6，p32–34 |
| 约束入口/映射 | 根据实际ADS flow核加载渠道：FDC用于有综合的时序/逻辑约束；SCF为timing、作用dev_map且有无综合均可；直接SDC/LCF仅无综合时加载；PCF为Map后的逻辑约束。不提供未经核实的SDC runner。核Device Map约束、Resource Usage Summary、By Entity详细资源及Clock/Reset/CE报告，确认RAM/APM/fabric寄存/复制 | [PDS] §3.2.4，p104；§3.6.2.1，p178–181 |

以上门槛是工程要求；手册中的支持范围不等于 V2 配置已经仿真或布局通过。

## 官方依据与检索边界

只读检索 `C:/app/pango/PDS_2025.2-ads` 的 `doc/`、`bin/helpDoc_pango.qch`、LOGOS2 `ip/module_ip/ipm2l_*` 与器件/仿真库；无独立 Documents/Help 目录。来源哈希及检索缺口见本轮独立 [证据](../evidence/pds-docs/20261014-01/T004/sources.json)。以下 p 为印刷页；UG990xxx 的 PDF 页 = p+2，UG041xxx 的 PDF 页 = p。

| 编号 | 本机官方文档 | 版本/日期 |
|---|---|---|
| ADS-L | [UG990101 ADS Language Support Reference Manual](C:/app/pango/PDS_2025.2-ads/doc/UG990101_ADS_Language_Support_Reference_Manual.pdf) | 2025.2 V1.0 / 2026-01-09 |
| ADS-S | [UG990102 ADS Synthesis User Guide](C:/app/pango/PDS_2025.2-ads/doc/UG990102_ADS_Synthesis_User_Guide.pdf) | 2025.2 V1.0 / 2026-01-12 |
| PDS | [UG990002 Pango Design Suite User Guide](C:/app/pango/PDS_2025.2-ads/doc/UG990002_Pango_Design_Suite_User_Guide.pdf) | 2025.2 V1.0 / 2026-01-12 |
| SIM | [UG990003 Simulation User Guide](C:/app/pango/PDS_2025.2-ads/doc/UG990003_Simulation_User_Guide.pdf) | 2025.2 V1.0 / 2026-01-12 |
| TCL | [UG990004 Tcl Command User Guide](C:/app/pango/PDS_2025.2-ads/doc/UG990004_Tcl_Command_User_Guide.pdf) | 2025.2 V1.0 / 2026-01-09 |
| RAM | [UG041002 DRM Based RAM IP](C:/app/pango/PDS_2025.2-ads/ip/module_ip/ipm2l_flex_ram/ipm2l_flex_ram_eval/ipm2l_spram/UG041002_DRM_Based_RAM_IP.pdf) | V1.15 / 2025-05-26 |
| PLL | [UG041001 PLL IP](C:/app/pango/PDS_2025.2-ads/ip/module_ip/ipm2l_flex_pll/ipm2l_flex_pll_eval/ipm2l_pll/UG041001_PLL_IP.pdf) | V1.8 / 2025-10-27 |
| APM | [UG041003 APM IP](C:/app/pango/PDS_2025.2-ads/ip/module_ip/ipm2l_flex_apm/ipm2l_flex_apm_eval/ipm2l_mult/UG041003_APM_IP.pdf) | V1.7 / 2025-12-31 |

未找到 **PDS_2025.2-ads 官方 Release Notes** 或 LOGOS2完整器件/原语/时序约束专册；`pds.exe` PE版本2025.2及IP修订记录不能代替Release Notes。已找到原语声明与加密功能模型，但不是完整原语技术手册。[TCL] §4.39/§4.127–4.135援引PDS手册旧章节，详细约束语法仍须官方约束资料/独立测试工程帮助核实。QCH含旧版示例，不能当当前发布说明；待取得官方发布包/说明后补核，现阶段不宣称完成发布兼容性验证。

## 待核实/实测及入口

BOM/板卡手册、完整料号/速度组合与许可、RAM实际配置/功能库、PLL启动/失锁、CDC、资源、双板PPA及Release Notes仍待核实/实测。上面的库标识与IP语义是静态依据，不是工程资格。PDS 2025.2 工具存在不证明 device/工程兼容。本轮不运行 PDS/ModelSim、不访问设备。

任务开始前落实 **每板真实工程路径、命令、版本、许可、输入 SHA256、报告路径和判定条件**；当前 V2 无 PDS/RAM runner，BLOCKED。未经授权不得调用旧 V1/远程工程。功能与性能门见 [verification.md](verification.md)。
