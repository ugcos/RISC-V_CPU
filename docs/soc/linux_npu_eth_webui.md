# 演示用浏览器界面与串口 FIFO（2026-10-30）

## 1. 串口：扩大 FIFO，不加中断

| 方案 | 改动面 | 资源 | 结论 |
|---|---|---|---|
| **扩 FIFO**（已实现） | `uart16550_lite` 参数 `TxDepth/RxDepth`；集成顶层 `UART_TX_DEPTH=128`、`UART_RX_DEPTH=256`；NPU DTB 的串口 compatible 加 `"altr,16550-FIFO128"` | LUT-RAM 两块；`npu-full3-uart` 布局 LUT 层 +0.32 点（91.23% → 91.55%），CPU WNS +0.110（门槛 +0.10） | 采用 |
| 加中断 | 需要 PLIC（RTL）＋ CPU 的 S 态外部中断硬件输入（改 `csr_file`，属于中断/异常路径）＋ 内核开 PLIC 驱动并重编 Image ＋ DTB | 估计数百 LUT，LUT 层占用 91.2% 离 92% 门槛很近 | 不采用：人眼感觉不到 10 ms 的轮询延迟，问题只在粘贴溢出和输出速度，扩 FIFO 已解决 |

依据（内核 6.18.7 源码，〔源码核对〕）：HZ=100 时 8250 轮询周期是 1 个 jiffy（`uart_poll_timeout`），即 10 ms；115200 波特每 10 ms 到达约 115 字节，
旧 RX FIFO 只有 16 项，所以粘贴会丢字符。每次轮询 `serial8250_rx_chars` 最多读 256 字节，因此 RX 取 256 项。
TX 每次轮询写 `tx_loadsz` 字节：`ns16550a` 为 16 字节，即 1.6 KB/s，低于线速 11.5 KB/s；`altr,16550-FIFO128` 为 128 字节，即 12.8 KB/s，高于线速。
DTB 里保留 `"ns16550a"` 作为第二个 compatible，供 earlycon 匹配。不加 `NPU_SOC=1` 时 DTB 仍与板上的 837db135 逐字节相同。

验证〔仿真〕：`tb_uart16550`（16/16，2923 项检查）和 `tb_uart16550_big`（128/256，46417 项检查）都 PASS，后者含 RX 256 项满后溢出、TX 写满后丢弃、顺序检查；
集成 `npu_m2`（`--btblr --imeta --npu`）PASS。新 DTB：`build/runs/soc_npu/sw/riscvcpu-mmu-256m-npu-fifo128.dtb`（9c45463f）。
**注意**：这个 DTB 只能配合 `UART_TX_DEPTH ≥ 128` 的位流使用（`npu-full3-uart` 及以后）。用在 `npu-full2` 上会丢 TX 字符，`npu-full2` 继续用 `riscvcpu-mmu-256m-npu.dtb`。

## 2. 浏览器界面 `linux/npu/webui/`

```
python npu_webui.py --pack-dir <board_pack_eth_v2_fast> --port udpraw:192.168.1.11:5005 --tty COM3
浏览器打开 http://127.0.0.1:8080
```

- 复制或指向板包目录即可，复用板包中未改动的 `yolo_host.py`、`v5proto.py` 和 `sw/host_api.py`，协议与前后处理和 `yolo_host.py frame/demo` 相同。不会烧录 FPGA，默认只监听 127.0.0.1。
- 页面内容：
  - 状态栏：PING 往返时间、INTEG_ID 是否为 LNE1、OWNER（HOST/CPU）、模型是否已在板上（对描述符做 DDRCRC 比对）。
  - 模型上传：netload 进度，每段上传后用 DDRCRC 校验。
  - 推理：可选示例图或上传本地图片；在浏览器里画检测框；显示 NPU 周期和时间（周期 / 93.75 MHz）、上传/读回耗时、检测表；对有参考结果的输入与 PC 整数参考逐字节比对。
  - Linux 终端：xterm.js（jsDelivr CDN）。PC 离线时退回简易终端；提供 `ls /`、`uname -a` 等快捷按钮；粘贴按 128 字节分段发送。
- 依赖：numpy；上传本地图片需要 opencv-python（示例图片不需要，没有 opencv 时直接用板包里的 `input_q.bin`）；`--tty COMx` 需要 pyserial。
- Linux 持有 NPU（OWNER = CPU）时，推理会提示先 `release`，不会发 DMA 命令。

测试〔本机，假板卡〕：`mock_board.py` 只用于测试。它在本机实现同一 UDP 协议，NPU 启动时把参考结果写进输出区，并带一个 TCP 假 Shell。
用内置浏览器走通了以下流程：状态、netload（1 129 536 B，DDRCRC 通过）、示例图推理与画框、比对显示一致、终端输入/退格/快捷按钮、OWNER = CPU 时的拦截提示。
**未测**：真实板卡、opencv 路径（本机没有 opencv）、pyserial 串口路径。假板卡回填的是参考结果，因此"比对一致"只说明 UI 管线正确，不代表 NPU 的结果。
