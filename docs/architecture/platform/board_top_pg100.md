# board_top_pg100 — 100H本地CPU、共享RAM、UART和复位集成

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/platform/board_top_pg100.sv](../../../rtl/platform/board_top_pg100.sv)。
- 正式需求：FR-016 FR-017 FR-018；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C7，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#platform)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 系统边界与参数

仅clk27_i/key_n_i输入、uart_tx_o/led_o输出，无HDMI/DDR/AXI/RX。参数InitLow/InitHigh为交织镜像文件、Baud=115200、BtbEntries=16/RasDepth=0；T048 board_build wrapper选择32/8，不能把包参数当源默认。

## 实例/连线

| 实例 | 关键连接 | 责任 |
|---|---|---|
| u_clock pango_clock100 | clk27→clk、locked；rst=0 | 100MHz名义时钟 |
| u_control board_reset_ctrl | locked/key→rst/cold_rst/quiesce；quiet/UARTready反馈 | 先排空再warm reset |
| u_cpu cpu | BootPc0x80000000、TrapEntry0x80000100 | native I64/D32、time_i=clocks_q；IRQ三路绑0 |
| u_ram pango_exec_ram | Bytes32768/Base0x80000000、InitLow/High | 统一可执行RAM、错误、sync |
| u_uart uart_tx | ClockHz100000000、cold_rst | 单帧8N1，反压console写 |

iv/ir/iid/ia/ov/orr/oid/idata/ie构成I通道；dv/dr/dw/da/wd/mask/size/owner、dov/dorr/rd/de/ro构成D通道。size由CPU产生但RAM无size输入，只用地址和mask；对齐责任在LSU。

~~~mermaid
flowchart LR
    CPU[CPU native D] --> SEL[console_select]
    SEL --> ACCEPT[RAM ready 且 UART ready]
    ACCEPT --> RAM[同一次接受写共享RAM]
    ACCEPT --> UART[同一次接受锁存低byte]
    RAM --> RSP[唯一D response/Owner]
~~~

## Console与signature精确接受

console_select=dw && da==0x80007fe0 && mask[0]；dr=ram_d_ready && (!console_select || uart_ready)。RAM d_valid=dv&&(!console_select||uart_ready)；UART valid=dv&&console_select&&ram_d_ready，UART自身还要求ready才锁帧。因此console在两方都ready才同一次accept，不能把uart_valid电平计为已发字节。未命中console的D不受UART忙阻塞，console仍在实际RAM范围，不是独立总线桥。

success_q在真正dv&&dr&&dw且da==0x80007ff0且mask=f时更新为wd==1，其他写不改它。led_o=success_q；LED不证明CRC/计时/指令正确性。clocks_q为64-bit每运行周期加1，rst清0，作为time_i；没有mtimecmp/机器timer中断，外部IRQ均0。

## 复位与配置身份

cold_rst给UART，rst给CPU/RAM/clocks/success；quiesce由control停CPU新任务，CPU quiet与UART idle完成后才warm reset。共享RAM内容不被reset清掉，软件重Boot会读原初始化/运行内容。镜像low/high、ELF、参考时钟、PDS约束必须同包一致，不能只替换一个HEX宣称同硬件资格。

当前pinout资料结论是DOCUMENTARY_MATCH_PHYSICAL_IDENTITY_PENDING；[人工板验](../../BOARD_ACCEPTANCE.md)原文保持，本轮不确认实物芯片/PCB、不Program。只对PG2L100H-6IFBG676维护实现，200H和未来外设不进入本模块资格。

tb_board_top用真实CPU/RAM/PLL和独立串口采样两轮Boot；tb_board_io核帧时序/排空；tb_board_trap_uart核Trap诊断；T048包仅提供原构建/交付身份。完整6000次板UART、CRC、>=10秒和3.9成绩仍NOT RUN。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module board_top_pg100 #(
  parameter InitLow="ram-low.hex",InitHigh="ram-high.hex",
  parameter integer Baud=115200,BtbEntries=16,RasDepth=0
)(
  input wire clk27_i,key_n_i,
  output wire uart_tx_o,led_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/platform/tb_board_top.sv](../../../tb/platform/tb_board_top.sv)。
- 测试/入口：[tb/platform/tb_board_io.sv](../../../tb/platform/tb_board_io.sv)。
- 测试/入口：[tb/platform/tb_board_trap_uart.sv](../../../tb/platform/tb_board_trap_uart.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/pds/T048/lsu6000-candidate-20261016-03/result.json)。仅既有T048构建/打包身份；不能代替单模块功能或实板引脚资格。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。
