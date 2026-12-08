# RISC-V Dual-Issue Sv32 Linux + NPU Heterogeneous SoC

基于国产紫光同创盘古 100Pro（Logos2 `PG2L100H-6 FBG676`）实现的 **100 MHz 双发射超标量 RV32IMASU 处理器与 INT8 NPU 异构计算 SoC**，支持完整 Sv32 虚拟内存 Linux 6.18.7 启动、千兆以太网高吞吐数据传输与 WebUI 可视化交互控制。

---

## 1. 核心特性与指标

### 处理器与存储子系统
- **ISA 与特权级**：`RV32IMASU`（含 `Zicsr`、`Zifencei`、`A` 原子指令扩展，M/S/U 三特权级与 **Sv32 MMU** 硬件页表遍历 + TLB）。
- **微架构**：100 MHz 顺序双发射流水线，具备分支预测（12-bit 部分标签 BTB）、双路配对发射、Load 相关条件分支 MEM 级提前解析、分类写回旁路。
- **Cache 与突发总线**：32 KB 流水化 I-Cache + 4 KB 两路组相联 LUT-RAM D-Cache + Store Buffer，DDR 桥支持单行读缓冲（`DDR_LINEBUF`）与 AXI `INCR` 真突发缓存行填充（`DDR_BURST`）。
- **异构加速与外设**：INT8 脉动阵列 NPU V5（支持 YOLOX 目标检测硬件加速）、RGMII 千兆以太网数据链路、CLINT、16550 兼容带 FIFO 串口及 `KEY1` 独立软复位（不打断 CPU/Linux 运行）。

### 验证与实测指标（分层记录）
| 验证层级 | 指标项 | 结果 | 证据与记录位置 |
|---|---|---|---|
| **实板实测** | 裸机 CoreMark（100 MHz，6000 次迭代，无偏移固件 `73d067bf`） | **4.235209 CoreMark/MHz**（IPC `1.048519`，CRC 校验通过） | `docs/board_validation/board_test_log.md`、`cmrun_log_run1.txt` |
| **实板实测** | Sv32 MMU Linux 6.18.7 启动耗时（至 `Run /init`） | **8.02 s**（`mmutest` 含 `fork`/COW、`mmap`、`mprotect`、`execve`、musl 动态链接全部通过） | `docs/board_validation/board_test_log.md`、`uart.raw` |
| **实板实测** | YOLOX-320 视频流端到端推理帧率 | **5.73 fps**（Linux `npuctl` 协同控制与主机校验一致） | `docs/board_validation/board_test_log.md` |
| **PDS 静态时序** | `soc_linux_npu_top` (`full4`) 100 MHz CPU 主时钟 | 慢角 Setup WNS **+0.171 ns**，全时序角 0 违例 | `docs/soc/pnr_optimization_report.md` |

---

## 2. 目录结构

```text
riscv-dual-issue-soc/
├─ rtl/
│  ├─ core/            # 双发射 RV32IMASU 处理器核（取指、译码配对、ALU、MulDiv、LSU、CSR、Sv32 MMU）
│  ├─ cache/           # 流水化 I-Cache、两路 LUT-RAM D-Cache、Store Buffer
│  ├─ soc/             # AXI 互联矩阵、DDR 跨时钟域突发桥、仲裁器、地址路由
│  ├─ linux/           # Linux+NPU SoC 顶层 (soc_linux_npu_top)、CLINT、16550 UART
│  ├─ platform/        # 板级时钟 PLL、执行 RAM 原语封装
│  └─ interactive/     # HDMI / 按键 / LED 交互演示顶层
├─ npu/                # INT8 NPU V5 RTL（脉动阵列、层引擎、DMA、千兆以太网 RGMII 通路与约束）
├─ firmware/           # boot_init 监控固件 (rvmon)、裸机 CoreMark 与 cmrun 移植源码
├─ software/
│  ├─ host/            # PC 上位机推理/视频流客户端与 YOLOX 量化参考模型
│  ├─ linux/           # Buildroot 外部树配置、设备树源码 (.dts)、mmutest 与 npuctl 源码
│  └─ webui/           # 三页交互式 WebUI 控制台（CoreMark 测分 / Linux Web 终端 / NPU 实时推理）
├─ fpga/
│  ├─ constraints/     # 盘古 100Pro 时序/引脚约束 (.fdc) 与 APM 位置锁定约束 (.pcf)
│  └─ scripts/         # Pango PDS 自动化综合、布局布线、多布局种子扫描与时序检查脚本
├─ sim/                # 核心模块级、ISA 级、Linux 启动级与 SoC 级 SystemVerilog Testbench 及行为模型
└─ docs/
   ├─ architecture/    # CPU 与缓存模块级微架构设计文档
   ├─ linux/           # Sv32 MMU、特权级、突发传输与存储性能优化全过程文档
   ├─ soc/             # 异构 SoC 集成、以太网联调与时序收敛分析报告
   ├─ board_validation/# 2026-11-02 实板原始串口捕获 (uart.raw)、CoreMark 日志与测试记录
   └─ figures/         # 架构框图 (.vsdx) 与关键微架构仿真波形 (.png)
```

> **预编译二进制与技术报告**：位流 `soc_linux_npu_top_full4.sbit`、Linux 内核镜像 `Image-hz100`、`fw_jump.bin`、`cmrun.bin`、`npuctl` 及最终版 PDF 技术报告已剥离至独立发布包（本地位于 `../release-assets-v1.0/`，线上发布于 **GitHub Releases**）。

---

## 3. 快速复现指南

### 3.1 一键重建 FPGA 位流（Pango PDS 2025.2）

仓库已完整内置 `full4` 最终版所需的全部 RTL、时序/引脚约束、`firmware/boot_init` 初始镜像以及 `npu/ddr_ip/`（Pango IP Compiler 生成的加密 DDR3 PHY 封装），克隆后无需手工重建 IP，可直接一键生成位流（所有构建产物统一输出在 `build/pds/` 下，不污染源码树）：

```bash
# 可通过环境变量指定本机 pds_shell 路径（未设置时自动查找 PATH 或默认安装路径）
export PDS_SHELL="C:/app/pango/PDS_2025.2-ads/bin/pds_shell.exe"

# 一键使用 full4 定稿参数构建
python fpga/scripts/run_pds_linux.py npu-full4-rstkey --preset full4

# 等价完整展开参数：
# python fpga/scripts/run_pds_linux.py npu-full4-rstkey \
#   --fw firmware/boot_init --mmu --linebuf --burst \
#   --dcache-bytes 4096 --icache-bytes 32768 --npu \
#   --top-param ETH_DIAG=0 --top-param BTB_LUTRAM=1 --top-param ICACHE_META_LUTRAM=1
```

### 3.2 启动 WebUI 与上板联调

烧录 `soc_linux_npu_top_full4.sbit` 后，连接板卡串口（115200 8N1）与千兆网口（板卡 IP `192.168.1.11`），启动 WebUI（脚本会自动发现同级 `../release-assets-v1.0/` 下的 `cmrun.bin`、Linux 镜像与 `npuctl`）：

```bash
pip install -r software/webui/requirements.txt
python software/webui/npu_webui.py --pack-dir <path-to-runtime-host-pack> --tty COM3
```

浏览器访问 `http://127.0.0.1:8080` 即可一键运行实板 CoreMark、启动 Sv32 Linux 交互终端并控制 NPU 进行目标检测。详见 [docs/BOARD_ACCEPTANCE.md](docs/BOARD_ACCEPTANCE.md)。

---

## 4. 开源协议与第三方声明

本仓库自研硬件 RTL、固件与软件代码采用 [Apache-2.0](LICENSE) 协议发布；第三方组件（CoreMark、`xterm.js`）遵循其各自目录内的原始许可协议；`npu/ddr_ip/` 为紫光同创 Pango IP Compiler 生成的加密 IP 封装文件，版权归 Pango Microsystems 所有，仅用于盘古 Logos2 FPGA 综合与位流复现。
