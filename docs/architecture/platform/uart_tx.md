# uart_tx — 单帧Ready/Valid串行发送器

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/platform/uart_tx.sv](../../../rtl/platform/uart_tx.sv)。
- 正式需求：FR-011 FR-016 FR-018；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C4 C7，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#uart)；[board_top_pg100调用关系](board_top_pg100.md#design)。

<a id="design"></a>

## 协议与实际参数

board_top_pg100.u_uart输入clk_i/cold_rst、valid_i/data_i[7:0]，ready_o表示无活动帧，tx_o为输出。参数ClockHz=100000000、Baud=115200；Divisor=(ClockHz+Baud/2)/Baud，默认868。CounterBits为Divisor>1时$clog2(Divisor)，否则1；guard要求ClockHz/Baud正且Divisor>=2。不是可任意小分频或RX/FIFO控制器。

## 寄存器与周期

count_q[CounterBits-1:0]是每bit剩余计数，frame_q[9:0]保存{stop1,data8,start0}，remaining_q[3:0]从10递减。ready_o=!rst && remaining==0；tx_o在remaining0时1，否则frame[0]。无复杂FSM枚举，剩余bit数就是控制状态。

| 沿前情况 | E沿动作 | E后输出 |
|---|---|---|
| rst_i | count=0/frame=0x3ff/remaining=0 | idle高，reset时ready=0 |
| idle且valid | 装帧、remaining=10、count=Divisor-1 | start位0开始 |
| active且count>0 | count减1 | 当前bit保持 |
| active且count=0 | 右移并补1、remaining减1、重装count | 下一data/stop bit |
| 最后stop bit结束 | remaining到0 | ready下一周期1，可下沿收新byte |

一帧按start→data[0..7]→stop，10个Divisor周期；结束stop的那个沿前ready仍0，不能同沿接受下一帧。active时valid/data变化不改frame，生产者必须以valid&&ready计一次发送。无CTS/RTS、校验、额外缓冲、自动丢帧重试或IRQ。

## reset与板级反压

warm reset必须等uart_idle_i，且UART只接cold_rst，保证已经accept帧发完；冷reset可中止活动帧，不承诺断电续发。board将RAM和UART同时ready作为console写接受，详见[板顶](board_top_pg100.md#design)。UART没有store地址概念，不可直接在此放宽CPU年龄门。

tb_board_io独立逐bit采样，使用加速分频只验证逻辑，不给115200板上资格；tb_board_top检查V/2/newline两轮完整字节和无重复。真实串口/芯片/引脚仍处DOCUMENTARY_MATCH_PHYSICAL_IDENTITY_PENDING，不能由帧状态证明外部电气。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module uart_tx #(
  parameter integer ClockHz=100000000, Baud=115200
)(
  input wire clk_i,rst_i,valid_i,
  output wire ready_o,
  input wire [7:0] data_i,
  output wire tx_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/platform/tb_board_io.sv](../../../tb/platform/tb_board_io.sv)。
- 测试/入口：[tb/platform/tb_board_top.sv](../../../tb/platform/tb_board_top.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/pds/T048/lsu6000-candidate-20261016-03/result.json)。仅既有T048构建/打包身份；不能代替单模块功能或实板引脚资格。
- 原T048专项：[ModelSim result](../../../docs/evidence/rtl/T048/20261016T084509337901Z-e5e2e794/result.json)，71项检查PASS；仅该TB/参数的功能结果，未授板上身份/完整CPU/PDS资格，本轮未重跑。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。
