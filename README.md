# 100 MHz Dual-Issue RV32IMASU Linux + INT8 NPU Heterogeneous SoC

[![ISA](https://img.shields.io/badge/ISA-RV32IMASU%20%2B%20Sv32-blue)](docs/CPU_ARCHITECTURE.md)
[![Target FPGA](https://img.shields.io/badge/FPGA-Pango%20Logos2%20PG2L100H-orange)](fpga/constraints/linux/soc_linux.fdc)
[![CoreMark](https://img.shields.io/badge/CoreMark-4.2352%20%2F%20MHz%20(Board)-brightgreen)](docs/board_validation/board_test_log.md)
[![Linux](https://img.shields.io/badge/Linux-6.18.7%20(8.02s%20Boot)-success)](docs/linux/MMU_DESIGN.md)
[![Release](https://img.shields.io/badge/Release-v1.0.0%20(full4)-purple)](https://github.com/ugcos/RISC-V_CPU/releases/tag/v1.0.0)
[![License](https://img.shields.io/badge/License-Apache--2.0-lightgrey)](LICENSE)

基于国产紫光同创盘古 100Pro（Logos2 `PG2L100H-6 FBG676`）从零设计实现的 **100 MHz 顺序双发射超标量 RISC-V 处理器与 INT8 NPU 异构计算 SoC**。系统完整支持 **Sv32 虚拟内存 Linux 6.18.7** 交互运行、**AXI 真突发存储子系统**、**千兆以太网高吞吐硬件 UDP 数据链路**以及**三页一体化 WebUI 控制台**。

![WebUI Overview](docs/figures/webui_overview.png)

---

## 1. 系统架构总览

```mermaid
flowchart LR
    subgraph HOST["PC 上位机"]
        WEB["三页 WebUI 控制台 / YOLOX Host"]
    end

    subgraph FPGA["Pango Logos2 PG2L100H SoC (soc_linux_npu_top)"]
        subgraph CPU_SUB["100 MHz 双发射 CPU 子系统"]
            IF["取指单元 + 12-bit BTB (LUT-RAM)"]
            ISS["双路译码配对 + 4R2W RF + 8-Owner 池"]
            EX["L0 全功能流水槽 + L1 ALU 槽 + MulDiv"]
            MMU["Sv32 MMU (硬件 PTW + TLB) + M/S/U CSR"]
            IC["32 KB 流水化 I-Cache"]
            DC["4 KB 两路 LUT-RAM D-Cache + Store Buffer"]
            IF --> ISS --> EX
            EX <--> MMU
            IF <--> IC
            EX <--> DC
        end

        subgraph PERIPH["片上外设与监控"]
            BOOT["32 KB Boot Exec RAM (rvmon)"]
            CLINT["CLINT 定时器/软中断"]
            UART["16550 UART (128T/256R FIFO)"]
            RST["KEY1 2s 独立软复位控制器"]
        end

        subgraph NPU_SUB["INT8 NPU V5 + 千兆网子系统"]
            ETH["RGMII 千兆以太网硬件 UDP 引擎"]
            NPU["INT8 脉动阵列 + 层引擎 + Im2col + 重量化"]
            DMA["NPU 本地 Bank RAM + AXI DMA"]
            ETH <--> DMA
            NPU <--> DMA
        end

        FAB["AXI 互联 / 4 相跨时钟域突发桥 (LineBuf + INCR Burst) / DDR 仲裁器"]
        DDR_IP["Pango DDR3 PHY Controller (ddr3_100pro_v115)"]

        IC --> FAB
        DC --> FAB
        CPU_SUB <--> PERIPH
        CPU_SUB -- "AXI-Lite 控制" --> NPU_SUB
        DMA <--> FAB
        RST -. "仅复位 PHY/PLL/NPU/DMA (不断 Linux)" .-> NPU_SUB
        FAB <--> DDR_IP
    end

    EXT_DDR[("板载 1 GiB DDR3")]
    WEB <== "1 Gbps RGMII UDP / 115200~1.56M UART" ==> FPGA
    DDR_IP <==> EXT_DDR
```

### 核心微架构亮点
- **非对称顺序双发射处理器核（`RV32IMASU`）**：`L0` 全功能槽（算术/分支/访存/乘除/CSR/原子指令）+ `L1` 算术槽；配备 8 项 3-bit `Owner Pool` 追踪在途生产者、Load 相关条件分支 MEM 级提前解析、分类写回旁路，以及 BTB/I-Cache 元数据 LUT-RAM 周期等价映射（节省 >2.5k LUT 与 >4.4k FF）。
- **高带宽两级存储通路**：32 KB 流水化 I-Cache + 4 KB 两路组相联 LUT-RAM D-Cache（消除 DRM 输出寄存器长 `Tco` 瓶颈）+ Store Buffer；跨时钟域 DDR 桥同时启用单行读缓冲（`DDR_LINEBUF`）与 AXI `INCR` 缓存行突发填充（`DDR_BURST`），将 Linux 启动耗时从 **59.9 s 压缩至 8.02 s（提速 7.47×）**。
- **Linux 协同异构 NPU 与无损热恢复**：INT8 脉动阵列加速器支持卷积 / 深度可分离卷积 / 逐点卷积硬件流水与在线重量化；千兆网口采用硬件 UDP 直通 DDR，避免内核协议栈瓶颈；支持长按 `KEY1` 2 秒对 PHY/RX PLL/NPU/DMA 执行热复位，CPU 与 Linux 会话全程不断线。

---

## 2. 性能、资源与验证结果（严格分层记录）

### 2.1 实板实测指标〔实板〕
原始捕获记录位于 [`docs/board_validation/`](docs/board_validation/board_test_log.md)（位流 `soc_linux_npu_top_full4.sbit`，SHA256 `548d602a…`）：

| 测试项目 | 测试条件与配置 | 实板实测结果 | 原始记录文件 |
|---|---|---|---|
| **CoreMark 基准性能** | 100 MHz，GCC 15.2.0 `-O2`，6000 次迭代，无偏移固件 `cmrun.bin` (`73d067bf`) | **4.235209 CoreMark/MHz**（总分 `423.52`，IPC `1.048519`，CRC `0xa14c` 通过） | [`cmrun_log_run1.txt`](docs/board_validation/cmrun_log_run1.txt) |
| **Sv32 Linux 6.18.7 启动** | OpenSBI v1.8 + S 模式内核 + musl 动态链接用户态，256 MiB 内存窗口 | **`8.02 s` 进入 `Run /init`**并登录交互 Shell；`mmutest`（`fork`/COW、`mmap`、`mprotect`、`execve`）全通过 | [`uart.raw`](docs/board_validation/uart.raw)、[`MMU_S2_RECORD.md`](docs/linux/MMU_S2_RECORD.md) |
| **YOLOX-320 视频流推理** | PC 解码 → 千兆网 UDP 上传 → NPU 推理 → 读回后处理，连续 98 帧 | 平均 **5.73 fps**（稳态 `5.75 fps`，NPU 单帧内部耗时 `80.77 ms`，全程 `err=0`、0 丢包） | [`board_test_log.md`](docs/board_validation/board_test_log.md) |

#### Linux 下 CPU 软件实现 vs. NPU 硬件同层逐字节实测对比（`npuctl bench`）〔实板〕
| 网络层 | 算子类型 | 乘加次数 (MACs) | 100 MHz CPU 耗时 | NPU V5 硬件耗时 | 实测加速比 | 输出逐字节比对 |
|---|---|---:|---:|---:|---:|---|
| `stem.conv` | 标准卷积 | 44,236,800 | 11,727.56 ms | **7.899 ms** | **1,484.7×** | 409,600 B **0 差异** |
| `dark2.0.dconv` | 深度可分离卷积 | 921,600 | 1,584.80 ms | **1.529 ms** | **1,036.8×** | 102,400 B **0 差异** |
| `dark2.0.pconv` | 逐点卷积 | 3,276,800 | 2,154.43 ms | **0.764 ms** | **2,818.4×** | 204,800 B **0 差异** |

#### 存储子系统优化演进链路〔实板〕
| 演进节点 | 关键架构改进 | 缓存行填充周期 | Linux `Run /init` 启动时间 |
|---|---|---:|---:|
| `linux-mmu` 基线 | Sv32 MMU + 16 KB I-Cache + 2 KB D-Cache（单字跨钟访问） | 453 cycles | 59.90 s |
| `+ DDR_LINEBUF` | DDR 桥增加整行读缓冲，消除同行重复跨钟握手 | 103 cycles | 15.67 s |
| `+ DDR_BURST` | AXI `INCR` 真突发缓存行填充 | 73 cycles | 9.62 s |
| `+ D-Cache 4 KB` | 扩容至 4 KB 两路组相联 LUT-RAM D-Cache | 73 cycles | 8.95 s |
| **`+ I-Cache 32 KB` (`full4`)** | **扩容至 32 KB 流水化 I-Cache + BTB/IMeta LUT-RAM 映射** | **73 cycles** | **8.02 s** |

---

### 2.2 FPGA 资源占用与静态时序收敛〔PDS〕
构建目标：`PG2L100H-6 FBG676`，Pango PDS 2025.2，顶层 `soc_linux_npu_top` (`full4`)，详见 [`pnr_optimization_report.md`](docs/soc/pnr_optimization_report.md)：

- **时序收敛（`Design Summary: All Constraints Met`）**：
  - `cpu_clk` (100.0 MHz)：慢角 Setup WNS **`+0.171 ns`**，慢/快角 Hold WHS **`+0.060 ns / +0.044 ns`**（TNS/THS = `0.000 ns`）
  - `rgmii_clk` (125.0 MHz)：慢角 Setup WNS **`+0.915 ns`**
  - `ddrphy_sysclk`：慢角 Setup WNS **`+0.393 ns`**
- **资源利用**：综合 LUT 约 `51.1k`（布局层占用 `91.59%`），触发器 FF `33.4%`，片上块存储 DRM `83.5%`，DSP (APM) `71` 个，第 94 轮布线 `unrouted = 0`。

---

### 2.3 仿真验证与关键波形〔仿真〕
通过官方 `riscv-tests`（`rv32si/mi` 20/20、`env/v` Sv32 虚存测试 59/59、参数关闭等价回归 19/19）、Spike 指令级锁步比对以及 SoC+NPU 联调用例（`npu_m2`、`soft_reset_key`）。更多波形见 [`docs/figures/waveforms/`](docs/figures/waveforms/)：

| 双发射配对流水波形 | AXI 突发缓存行填充波形 |
|---|---|
| ![Dual Issue Waveform](docs/figures/waveforms/dual_issue_pairing.png) | ![Cache Line Fill Waveform](docs/figures/waveforms/cache_line_fill_burst.png) |
| **Sv32 MMU 硬件页表遍历波形** | **NPU 脉动阵列计算波形** |
| ![Sv32 MMU Waveform](docs/figures/waveforms/mmu.png) | ![NPU Systolic Waveform](docs/figures/waveforms/8x16.png) |

---

## 3. 预编译发布包下载（GitHub Releases `v1.0.0`）

为保持源码仓库轻量（整仓仅 ~6 MB），预编译上板位流、Linux 内核镜像与完整技术报告统一发布于 [**GitHub Releases `v1.0.0`**](https://github.com/ugcos/RISC-V_CPU/releases/tag/v1.0.0)：

| 发布资产文件 | 用途说明 | SHA-256 前缀 | 直链下载 |
|---|---|---|---|
| `soc_linux_npu_top_full4.sbit` | 盘古 100Pro 最终上板位流 (`full4`) | `548d602a…` | [下载](https://github.com/ugcos/RISC-V_CPU/releases/download/v1.0.0/soc_linux_npu_top_full4.sbit) |
| `Image-hz100` | Sv32 RV32IMA Linux 6.18.7 内核镜像 (`HZ=100`) | `31b73c56…` | [下载](https://github.com/ugcos/RISC-V_CPU/releases/download/v1.0.0/Image-hz100) |
| `fw_jump.bin` | OpenSBI v1.8 引导固件 | `eef5cfdf…` | [下载](https://github.com/ugcos/RISC-V_CPU/releases/download/v1.0.0/fw_jump.bin) |
| `riscvcpu-mmu-256m-npu-fifo128.dtb` | Linux + NPU + 128/256 FIFO UART 设备树 | `9c45463f…` | [下载](https://github.com/ugcos/RISC-V_CPU/releases/download/v1.0.0/riscvcpu-mmu-256m-npu-fifo128.dtb) |
| `cmrun.bin` | 无偏移版裸机 CoreMark 实板测分镜像 | `73d067bf…` | [下载](https://github.com/ugcos/RISC-V_CPU/releases/download/v1.0.0/cmrun.bin) |
| `riscvcpu-mmu-256m-hz100.dtb` | `cmrun` 启动配套设备树 | `837db135…` | [下载](https://github.com/ugcos/RISC-V_CPU/releases/download/v1.0.0/riscvcpu-mmu-256m-hz100.dtb) |
| `npuctl` | Linux 用户态 NPU 推理与同层基准测试工具 | `bd78f850…` | [下载](https://github.com/ugcos/RISC-V_CPU/releases/download/v1.0.0/npuctl) |
| `technical_report.pdf` | 完整技术报告（架构设计、时序优化与实验评估） | `8dce0c2b…` | [下载](https://github.com/ugcos/RISC-V_CPU/releases/download/v1.0.0/technical_report.pdf) |
| `SHA256SUMS` | 全部发布资产的完整 SHA-256 校验清单 | — | [下载](https://github.com/ugcos/RISC-V_CPU/releases/download/v1.0.0/SHA256SUMS) |

---

## 4. 目录导航

```text
.
├─ rtl/
│  ├─ core/            # 100 MHz 双发射 RV32IMASU 处理器核（取指、译码配对、ALU、MulDiv、LSU、CSR、Sv32 MMU）
│  ├─ cache/           # 32 KB 流水化 I-Cache、4 KB LUT-RAM D-Cache、Store Buffer
│  ├─ soc/             # AXI 互联、4 相跨时钟域突发桥 (soc_ddr_bridge)、仲裁器、地址路由
│  ├─ linux/           # Linux+NPU SoC 顶层 (soc_linux_npu_top)、CLINT、16550 FIFO UART
│  ├─ platform/        # 100 MHz PLL、Boot Exec RAM 封装
│  └─ interactive/     # HDMI / 按键 / LED 交互演示顶层
├─ npu/
│  ├─ rtl/             # INT8 NPU V5 RTL（脉动阵列、层引擎、DMA、千兆以太网 RGMII 硬件 UDP）
│  ├─ ddr_ip/          # Pango IP Compiler 生成的 DDR3 PHY 加密封装 (ddr3_100pro_v115)
│  └─ constraints/     # DDR3 布线优先级 (.rcf) 与 RGMII 千兆以太网引脚约束 (.fdc)
├─ firmware/           # boot_init 监控固件 (rvmon)、裸机 CoreMark 与 cmrun 源码
├─ software/
│  ├─ host/            # PC 上位机推理/视频流客户端 (yolo_host / video_host) 与 YOLOX 量化参考模型
│  ├─ linux/           # Buildroot 外部树配置、设备树源码 (.dts)、mmutest 与 npuctl 源码
│  └─ webui/           # 三页交互式 WebUI 控制台 (CoreMark 测分 / Linux Web 终端 / NPU 实时检测)
├─ fpga/
│  ├─ constraints/     # 盘古 100Pro 时序与引脚约束 (.fdc / .pcf)
│  └─ scripts/         # Pango PDS 自动化综合、布局布线、多布局种子扫描与时序检查脚本
├─ sim/                # 模块级、ISA 级、Linux 启动级与 SoC 级 SystemVerilog Testbench 及行为模型
└─ docs/               # 模块级微架构文档、Sv32 Linux 移植记录、时序收敛报告、实板原始日志与框图 (.vsdx)
```

---

## 5. 快速复现指南

### 5.1 一键重建 `full4` FPGA 位流（Pango PDS 2025.2）

仓库已完整包含 `full4` 定稿所需的全部 162 项 RTL、约束、初始固件及 `npu/ddr_ip/` 封装，克隆后无需手工重新配置 IP，直接执行一条命令即可在 `build/pds/` 下生成完整工程与位流（绝不污染源码目录）：

```bash
# 如 pds_shell 不在系统 PATH 中，可指定路径（默认自动检测 C:/app/pango/PDS_2025.2-ads/bin/pds_shell.exe）
export PDS_SHELL="C:/app/pango/PDS_2025.2-ads/bin/pds_shell.exe"

# 使用内置 full4 定稿预设一键完成综合、布局布线、静态时序分析与位流生成
python fpga/scripts/run_pds_linux.py npu-full4-rstkey --preset full4
```

<details>
<summary>查看 <code>--preset full4</code> 等价的完整展开命令行参数</summary>

```bash
python fpga/scripts/run_pds_linux.py npu-full4-rstkey \
  --fw firmware/boot_init \
  --mmu --linebuf --burst \
  --dcache-bytes 4096 --icache-bytes 32768 \
  --npu \
  --top-param ETH_DIAG=0 \
  --top-param BTB_LUTRAM=1 \
  --top-param ICACHE_META_LUTRAM=1
```
</details>

### 5.2 上板运行与启动 WebUI 控制台

1. **烧录位流**：将盘古 100Pro 开发板上电，使用 Pango Programmer 烧录 `soc_linux_npu_top_full4.sbit`。
2. **物理连接**：连接板卡 UART 串口（`115200 8N1`）与千兆以太网口（PC 网卡 IP 设为 `192.168.1.100/24`，板卡硬件 IP 为 `192.168.1.11`）。
3. **启动 WebUI**：将 Release 下载的 `cmrun.bin`、`riscvcpu-mmu-256m-hz100.dtb`、`npuctl` 放入 `software/webui/`，`Image-hz100`、`fw_jump.bin`、`riscvcpu-mmu-256m-npu-fifo128.dtb` 放入 `software/webui/linux/`（或保持与本地 `release-assets-v1.0/` 同级自动发现），运行：

```bash
pip install -r software/webui/requirements.txt
python software/webui/npu_webui.py --pack-dir <path-to-yolox-model-pack> --tty COM3
```

浏览器打开 `http://127.0.0.1:8080` 即可一键完成 **实板 CoreMark 跑分**、**启动 Sv32 Linux Web 终端** 与 **YOLOX 图像/视频流实时目标检测**。详细板级验收流程参见 [`docs/BOARD_ACCEPTANCE.md`](docs/BOARD_ACCEPTANCE.md)。

---

## 6. 开源协议与第三方声明

- 本仓库自研处理器 RTL、SoC 互联、NPU RTL、固件、上位机与文档采用 [**Apache-2.0**](LICENSE) 协议开源。
- 第三方开源组件遵循其原始协议：`firmware/vendor/coremark/` 遵循 CoreMark 许可协议（[`LICENSE.md`](firmware/vendor/coremark/LICENSE.md)），`software/webui/xterm.*` 遵循 MIT 协议（[`xterm-LICENSE.txt`](software/webui/xterm-LICENSE.txt)）。
- `npu/ddr_ip/` 为紫光同创 Pango IP Compiler 生成的加密 IP 封装文件，版权归 Pango Microsystems 所有，仅用于盘古 Logos2 FPGA 综合与位流复现。
