# D3 记录（soc_linux_top 物理实现）

## PDS 候选 cand1（2026-10-27）

| 项 | 值 |
|---|---|
| 源码 | 提交 `31438d37` 的 RTL（`bf0867a2` 之前只多了文档和脚本） |
| 运行目录 | `build/pds/linux-20261027T065057Z-cand1` |
| 器件 | PG2L100H-6 FBG676 |
| 固件 | rvmon（`firmware/linux/rvmon.c`，`-Os`，板上版本，divisor 54）；ram-low `67219526…`，ram-high `e2c553cc…` |
| 结果 | 全部阶段完成，0 个错误 |
| CPU 时钟 100 MHz，慢角 setup WNS | **+0.358 ns**（门限 +0.10） |
| CPU 时钟慢角 hold WNS | +0.060 ns |
| 快角 setup / hold | +3.005 / +0.045 ns |
| DDR ddrphy_sysclk 慢角 setup / hold | +3.131 / +0.057 ns |
| 其余时钟 setup/hold | 全部为正 |
| 资源 | LUT 22,711/66,600（35%），FF 18,864，DRM 13/155，APM 4/240，GPLL 3/6，PPLL 2/6，IO 86 |
| RAM 检查（`check_ram_linux.py`） | PASS：启动 RAM INIT 8192/8192 字一致；DCache data0/data1 是 LUT-RAM，没有被合并进 DRM |
| 位流 SHA256 | `1f8e7eec0b6a8bd8545aba7f87c74e266a6a2b5fb5be4b38b1c8b9af05fdad54` |

## 实板

未执行：本机没有检测到 JTAG 下载线和 USB 串口（`cdt_cfg_shell` 报 "No cable was found"，系统里没有 COM 口）。步骤见 `BOARD_BRINGUP.md`。

## PDS 候选 cand2（2026-10-27，含两处 CPU 修复 `fdeacc04`、`4babb725`）

| 项 | 值 |
|---|---|
| 源码 | 提交 `3eff6e21` |
| 运行目录 | `build/pds/linux-20261027T135841Z-cand2` |
| 固件 | 与 cand1 相同的 rvmon（ram-low `67219526…`） |
| CPU 慢角 setup / hold WNS | **+0.227 ns** / +0.064 ns |
| DDR ddrphy_sysclk 慢角 setup / hold | +3.160 / +0.060 ns |
| 其余时钟 setup/hold | 全部为正 |
| RAM 检查 | PASS（INIT 8192/8192 一致，DCache data0/data1 是 LUT-RAM） |
| 资源 | LUT 22,681（35%），FF 18,863，DRM 13 |
| 位流 SHA256 | `91c3067f18d4684ff849751310ec705b15d4ea33cf85349904c509fd9e1e9e04` |

cand1 含有 M4 中发现的两个 CPU 错误，只能用于 D3 自检，不能用于启动 Linux。

## PDS 候选 cand4（2026-10-27，FENCE 只排空写，不失效 I-cache）

| 项 | 值 |
|---|---|
| 源码 | `097b80e6` 加 FenceDrainOnly 修改（随本记录一起提交）；cpu.sv `5e9cd057…`，cpu_subsys.sv `60eb0a64…` |
| 运行目录 | `build/pds/linux-20261027T152531Z-cand4` |
| 固件 | rvmon 含 'S' 命令（`build/runs/rtl/T008/firmware-20261027T145040139352Z-36c310c7`，ram-low `bb0a09dd…`，ram-high `54de3a13…`） |
| CPU 慢角 setup / hold WNS | **+0.113 ns**（门限 +0.10，余量小）/ +0.064 ns |
| DDR ddrphy_sysclk 慢角 setup / hold | +2.379 / +0.061 ns |
| 其余时钟 setup/hold | 全部为正 |
| RAM 检查 | PASS（DCache data0/data1 是 LUT-RAM，没有进 DRM） |
| 位流 SHA256 | `ace30c58d5404920e84d547b5f6373dde25fdd45f343b96a35f8c4897cfc0b63` |

cand3（`build/pds/linux-20261027T145041Z-cand3`，WNS +0.227 ns）只加了 rvmon 'S'，FENCE 仍失效 I-cache，未单独上板，被 cand4 取代。

### cand4 实板（PG2L100H 本地板，2026-10-27）

| 项 | 结果 | 记录 |
|---|---|---|
| D2 自检 | PASS：DDR 窗口 1 GiB 无别名，line fill 453 周期，store 35，uncached load 62，CLINT 定时器/软件中断正常 | `build/runs/linux/board/d3-cand4-20261027T153953Z` |
| 加载 | 1562500 baud（USB 串口驱动最高 2187500，3125000 被主机拒绝后自动跳过），Image 5,384,512 字节 CRC `5f1720b3`，DTB 1400 字节 CRC `6aa8960c`，0 次重发 | `build/runs/linux/board/m6-cand4-20261027T154020Z` |
| M5 启动 | `Run /init` 在 91.9 s，出现 `riscvcpu login:` | 同上 |
| M6 shell | `uname -a`、`cat /proc/cpuinfo`、`free`（total 255332 KiB）、`ls /`、`dmesg`、`echo LINUX_SHELL_OK` 全部有正确输出 | `build/runs/linux/board/m6-shell-20261027T154925Z` |

已知问题：控制台 UART 是轮询（irq=0），内核忙时整串输入会溢出 RX FIFO（dmesg 出现 `input overrun`，丢字符）；rvload.ps1 改为逐字节输入（默认 20 ms/字节）。启动仍慢：dmesg 中 9.7 s→83.8 s 停在 8250 驱动注册之前，原因待查。
