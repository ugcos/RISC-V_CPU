# board_reset_ctrl — 按钮请求驱动的排空热复位和失锁冷态

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/platform/board_reset_ctrl.sv](../../../rtl/platform/board_reset_ctrl.sv)。
- 正式需求：FR-010 FR-014 FR-016；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C0 C7，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#reset)；[board_top_pg100调用关系](board_top_pg100.md#design)。

<a id="design"></a>

## 独立职责和接口

clk_i来自PLL CPU时钟；locked_i既作状态触发器异步低有效控制，也参与输出reset。key_n_i为低有效异步按钮，仅进key_meta_q，下一拍key_q。quiescent_i由CPU确认老工作/I/D/M已排空，uart_idle_i确认已接受帧结束。rst_o给CPU/RAM（这些消费者自身为同步复位）；cold_rst_o给UART，quiesce_o停核新Issue。不能把输出异步assert等价为所有CPU FF异步复位。

## 状态与更新

state_q为2-bit Cold/Run/Drain/Held；release_q[3:0]为锁定后4级移位释放；key_meta_q/key_q各1。always_ff敏感posedge clk或negedge locked：失锁立即清release、把按钮同步状态置1、state=Cold；锁定后每沿shift1并同步按钮，然后按沿前state/release/key推进。

~~~mermaid
stateDiagram-v2
    [*] --> Cold
    Cold --> Run: release_q[3]且key_q=1
    Cold --> Held: release_q[3]且key_q=0
    Run --> Drain: key_q=0
    Drain --> Held: quiescent_i且uart_idle_i
    Held --> Run: key_q=1
    Run --> Cold: locked_i下降
    Drain --> Cold: locked_i下降
    Held --> Cold: locked_i下降
~~~

rst_o=!locked || !release_q[3] || Cold || Held；cold_rst_o=!locked || !release_q[3]；quiesce_o=state!=Run。

## 周期例与优先级

| 锁定后采样沿 | 沿后release_q/state | 输出与消费者 |
|---|---|---|
| C1..C3 | 0001/0011/0111，Cold | cold/reset/quiesce有效 |
| C4 | 1111，仍Cold（条件读旧bit3） | cold_rst可撤销，但rst仍有效 |
| C5 | 若key已释放则Run | rst/quiesce撤销；CPU此沿仍采样到沿前Cold reset |
| C6 | Run | CPU可开始非reset动作 |

warm场景：Run看到同步key=0转Drain，rst仍0、quiesce=1；无论key是否提前释放，都等CPU quiet与UART idle同时满足才Held；Held给rst=1，下一沿若key已释放再Run。没有按键消抖计时器；两FF只同步，不保证滤除长抖动。按钮脉冲未被采到可丢，不应写成保证捕获任意短脉冲。

## 边界与验证

Drain无超时强制reset，若外部响应永不返回可持续等待，这是保护accepted Store/UART的代价。冷失锁不保证丢失时钟前事务可恢复。tb_board_io构造nonquiescent/未发完UART、提前释放按钮，再确认Drain→Held→Run；tb_board_top核两次Boot串口字节，不只读内部state。CDC/FF保留和引脚身份仍需实际PDS/板证据，功能状态图不证明metastability MTBF。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module board_reset_ctrl (
  input wire clk_i,locked_i,key_n_i,quiescent_i,uart_idle_i,
  output wire rst_o,quiesce_o,cold_rst_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/platform/tb_board_io.sv](../../../tb/platform/tb_board_io.sv)。
- 测试/入口：[tb/platform/tb_board_top.sv](../../../tb/platform/tb_board_top.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/pds/T048/lsu6000-candidate-20261016-03/result.json)。仅既有T048构建/打包身份；不能代替单模块功能或实板引脚资格。
- 原T048专项：[ModelSim result](../../../docs/evidence/rtl/T048/20261016T084509337901Z-e5e2e794/result.json)，71项检查PASS；仅该TB/参数的功能结果，未授板上身份/完整CPU/PDS资格，本轮未重跑。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。
