# pango_clock100 — 27MHz到100MHz原生GPLL薄封装

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/platform/pango_clock100.sv](../../../rtl/platform/pango_clock100.sv)。
- 正式需求：FR-016 FR-017；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C7，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#platform)；[board_top_pg100调用关系](board_top_pg100.md#design)。

<a id="design"></a>

## 接口与原语边界

board_top_pg100.u_clock实例化本模块，输入clk_i/rst_i各1位，输出clk_o/locked_o各1位；内含一个GTP_GPLL u_pll。板顶rst_i绑0，按钮走board_reset_ctrl，不直接重配PLL。本模块没有自己的always/state/ready/stall/flush。

## 固定配置

CLKIN_FREQ=27.0，STATIC_RATIOI=1、RATIOM=1、RATIOF=37.5、RATIO0=10.125、DUTY0=10、DUTYF=37；反馈INTERNAL_FB=CLKOUTF、EXTERNAL_FB=DISABLE。源码注释按官方分频算法得VCO=1012.5MHz、OUT0名义100MHz。只连接CLKIN1/CLKOUT0/LOCK/RST；其余时钟选择、DPS/APB、power-down按实际声明绑0，未实现运行时频率切换。

## 时序、复位和限制

输入参考需持续稳定，locked_o只表示厂商锁定状态，不证明相位噪声、输出抖动或实物参考正确。clock/reset关系是：PLL locked→board_release链→CPU/RAM reset，不能把locked当普通逻辑单拍ready。丢锁时board_reset_ctrl异步请求冷态；本wrapper不保存事务或等待UART。

| 事件 | wrapper行为 | 需独立确认 |
|---|---|---|
| rst_i有效 | 送GTP_GPLL.RST | 模型/器件锁定撤销时序 |
| 正常27MHz | 原生PLL生成clk_o和LOCK | 瞬时fractional周期及平均100MHz |
| 板按钮 | 本wrapper不响应（板rst绑0） | board_reset_ctrl完成排空热复位 |

本wrapper不是可泛化频率IP生成器，无参数容许任意输入频率。tb_clock100检查锁定、平均周期及允许fractional瞬时差、reset失锁再锁；最终频率/约束/布局/恢复关系以100H报告为准。200H不在本轮构建门，不能凭原语通用名复制资格。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module pango_clock100 (
  input wire clk_i, rst_i,
  output wire clk_o, locked_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/platform/tb_clock100.sv](../../../tb/platform/tb_clock100.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/pds/T048/lsu6000-candidate-20261016-03/result.json)。仅既有T048构建/打包身份；不能代替单模块功能或实板引脚资格。
- 原T048专项：[ModelSim result](../../../docs/evidence/rtl/T048/20261016T084356272648Z-8abdfdfc/result.json)，1623项检查PASS；仅该TB/参数的功能结果，未授板上身份/完整CPU/PDS资格，本轮未重跑。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。
