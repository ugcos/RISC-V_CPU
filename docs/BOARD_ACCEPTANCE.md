# 本地 CPU V2 T048/6000 次正式验收

<!-- acceptance iterations=6000 clock_hz=100000000 -->

仅 MES2L676-100HP（100Pro+，PG2L100H-6IFBG676）；本流程由用户操作硬件。当前包是**未烧录候选**，100MHz PDS/短程CRC通过不等于实板或3.9资格。

## 本轮镜像

使用 `docs/evidence/pds/T048/lsu6000-candidate-20261016-03/board_build.sbit`。先在包目录执行 `Get-FileHash .\board_build.sbit -Algorithm SHA256`，与同包result.json的outputs值核对。该包6000次、BTB32/RAS8、100MHz、32KiB RAM。原T043/T047包完整保留；本包为T047 LSU交接整合后的新候选，不能用旧位流/旧报告替代。

## 连接、下载、采集

1. 核对实物为上述板卡。板断电时，将兼容Pango的下载器连到底板10针2×5 JTAG（手册原理图J12）；按下载器说明与板上pin1/VREF/GND对齐，14针线必须使用匹配10针转接，不能强插。下载器USB连电脑。避免带电插拔JTAG。串口另用底板**USB-UART Type-C/CP2102**连电脑，不是把UART线插下载器；使用开发板规定电源上电。
2. 设备管理器确认CP210x的实际COM号。关闭占用该COM的其他终端。本工程UART只有TX，配置 **115200、8数据位、无校验、1停止位、无流控**；不发送任何命令，不启用DTR/RTS控制。
3. 从项目根目录先启动采集（将COM5替换为实际COM号，输出目录每次取新名称）：

   ```powershell
   powershell -NoProfile -File .\scripts\capture_board_uart.ps1 -Port COM5 -OutputDirectory .\docs\evidence\board\run-01 -Seconds 90
   ```

   采集器只开串口，保存uart.raw、逐块时间戳与capture.json，不操作JTAG。看到“Capture open”后再下载。也可用串口助手按相同参数，开启原始ASCII文件保存后再Program。
4. 启动本机PDS2025.2的 **Fabric Configuration**（安装bin下cdt_cfg.exe），使用同版本本地Jtag Server。Boundary Scan空白区域右键 **Scan Device**，核对链上PG2L100H。选择上述完整路径.sbit；必要时器件右键 **Assign New Configuration File**。选器件右键 **Program**，确认成功并保存工具日志/截图。扫描未知器件、型号不符或Program失败时停止，不绕过检查。
5. **Program完成即新镜像冷启动，串口采集必须已打开。** 这里直接写FPGA易失配置；下载后断电会丢失，可能加载旧Flash。要重测，应在采集已打开时重新Program同一.sbit，不用KEY0温复位代替冷态验收，不擦写Flash。
6. 预期先收到 `V2_BOOT iterations=6000 clock_hz=100000000 diag=1`，随后计算期间静默，结束才打印完整CoreMark报告和 `V2 calibration cycles=... iterations=6000 clock_hz=100000000`。按254696周期/次短程参考推估6000次约15.3秒（计时区间），加启动和串口报告预计约15–20秒，非实测承诺；90秒收集窗口内不要反复复位。Program确认成功后30秒仍无Boot，或Boot后60秒仍无完整报告，保留全部文件并报告失败/未完成，不把LED当成绩。
7. 解析（目录和包路径均相对项目根）：

   ```powershell
   .\.tools\rtl-python\Scripts\python.exe -B .\scripts\parse_board_uart.py .\docs\evidence\board\run-01\uart.raw --package .\docs\evidence\pds\T048\lsu6000-candidate-20261016-03 --output .\docs\evidence\board\run-01\parsed.json
   ```

   同时记录实际板型、Program成功、所用.sbit SHA及板上27MHz→PLL100MHz时钟依据。解析不会从文字推断已经烧录正确镜像或实际时钟。

## 验收与失败解释

- CRC应为 seed=e9f5、list=e714、matrix=1fd7、state=8e3a，必须有完整 `Correct operation validated.` 与最终尾行；迭代6000、时钟100000000一致，不能混入两次启动或截断输出。
- 有效时长ticks≥1,000,000,000；CM/MHz=6000×1,000,000/ticks，≥3.9要求ticks≤1,538,461,538，即平均≤256,410.256周期/次。**涨频不直接提高CM/MHz。** 32位计时约42.95秒回绕，若观察运行接近/超过该时长则本轮计时身份有风险，停止资格判定并定位，不能接受回绕低数。
- `V2_TRAP`直接给出mcause/mepc/mtval；保留原文，不继续认成绩。Boot后无尾行=未完成/采集截断；CRC不符=功能错误；时长不足=计时不合格；CRC/时长齐全但CM/MHz<3.9=真实性能不足。
- 完全无字节只能归为“启动/采集未确认”，无法凭沉默区分未配置、COM/连线、时钟、旧固件或早期硬件故障。解析`DATA_PASS_IDENTITY_REVIEW_REQUIRED`仍需人工核对Program/镜像/实际时钟证据，不代表自动授予实板资格。

## 操作依据

- 本地《教程1 硬件实验指导手册 盘古676系列100Pro+》PDF页14–18：MES2L676-100HP/器件、CP2102 Type-C/10针JTAG；页23：27MHz D18；页43–44（印刷39–40页）§2.1.3.2.5–6：UART C24/J12与带电插拔边界。
- PDS2025.2随附《UG990401 Fabric Configuration User Guide》PDF页11–17、26–33（印刷9–15、24–31页）：Jtag Server、Boundary Scan/Scan Device、Assign New Configuration File、Program、成功done状态。该手册示例器件不是本板，不照搬示例型号/14针连接。
- 本机板厂《05_FPGA&CPLD的下载与固化_v1.1》页1–2图示复核Scan Device→加载.sbit→Program。原文/版本/SHA/节选见本轮T043证据。此流程只直接Program FPGA，不含外部Flash固化。
