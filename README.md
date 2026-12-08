# Dual-Issue RV32IMASU Linux + INT8 NPU SoC

[![ISA](https://img.shields.io/badge/ISA-RV32IMASU%20%2B%20Sv32-blue)](docs/linux/MMU_DESIGN.md)
[![FPGA](https://img.shields.io/badge/FPGA-Pango%20Logos2%20PG2L100H-orange)](fpga/constraints/linux/soc_linux.fdc)
[![CoreMark](https://img.shields.io/badge/CoreMark-4.2352%20%2F%20MHz-brightgreen)](docs/board_validation/board_test_log.md)
[![Linux](https://img.shields.io/badge/Linux-6.18.7-success)](docs/board_validation/board_test_log.md)
[![License](https://img.shields.io/badge/License-Apache--2.0-lightgrey)](LICENSE)

面向紫光同创盘古 100Pro（Logos2 `PG2L100H-6 FBG676`）的 100 MHz 顺序双发射 RISC-V 处理器与 INT8 NPU 异构 SoC，支持 Sv32 虚拟内存 Linux 6.18.7、千兆以太网硬件 UDP 数据传输及 WebUI 控制界面。

![WebUI Overview](docs/figures/webui_overview.png)

---

## 1. 系统与处理器架构

### 1.1 异构 SoC 系统架构
![SoC System Architecture](docs/figures/soc_architecture.png)

### 1.2 双发射 RISC-V CPU 微架构
![Dual-Issue RISC-V CPU Microarchitecture](docs/figures/cpu_architecture.png)

可编辑 Visio 框图源文件位于 [`docs/figures/block_diagrams/`](docs/figures/block_diagrams/)。

- **处理器核（`RV32IMASU`）**：100 MHz 五级流水非对称顺序双发射结构。`L0` 槽支持算术、分支、访存、乘除、CSR 与原子指令，`L1` 槽执行算术指令；包含 4R2W 寄存器堆、8 项 `Owner Pool` 在途依赖追踪、12-bit 部分标签 BTB（映射为 LUT-RAM）、Load 相关条件分支 MEM 级解析，以及硬件页表遍历 Sv32 MMU 与 TLB。
- **存储子系统**：32 KB 流水化 I-Cache（元数据映射为 LUT-RAM）+ 4 KB 两路组相联 LUT-RAM D-Cache + Store Buffer；跨时钟域 DDR 桥支持单行读缓冲（`DDR_LINEBUF`）与 AXI `INCR` 突发缓存行填充（`DDR_BURST`）。
- **NPU 与外设**：INT8 脉动阵列加速器（支持标准卷积、深度可分离卷积、逐点卷积及硬件重量化）、RGMII 千兆以太网硬件 UDP 收发引擎、AXI DMA、CLINT、带 128/256 字节 FIFO 的 16550 UART，以及 `KEY1` 子系统独立软复位逻辑。

---

## 2. 测试与实现结果

### 2.1 实板测试结果
原始串口日志与测试记录位于 [`docs/board_validation/`](docs/board_validation/board_test_log.md)：

| 项目 | 测试配置 | 结果 | 记录文件 |
|---|---|---|---|
| **CoreMark** | 100 MHz，GCC 15.2.0 `-O2`，6000 次迭代 | **4.235209 CoreMark/MHz**（IPC `1.048519`，CRC `0xa14c`） | [`cmrun_log_run1.txt`](docs/board_validation/cmrun_log_run1.txt) |
| **Linux 6.18.7 启动** | OpenSBI v1.8 + Sv32 S 模式内核 + musl 动态链接用户态 | **`8.02 s` 启动至 `Run /init`**；`mmutest`（`fork`/COW、`mmap`、`mprotect`、`execve`）通过 | [`uart.raw`](docs/board_validation/uart.raw)、[`MMU_S2_RECORD.md`](docs/linux/MMU_S2_RECORD.md) |
| **YOLOX-320 视频检测** | 千兆网 UDP 帧传输 + NPU 推理 + 结果回传（98 帧） | 平均 **5.73 fps**（NPU 单帧计算 `80.77 ms`，`err=0`） | [`board_test_log.md`](docs/board_validation/board_test_log.md) |

#### Linux 下 CPU 软件执行与 NPU 硬件执行同层对比（`npuctl bench`）
| 网络层 | 类型 | 乘加次数 (MACs) | CPU 耗时 (100 MHz) | NPU 耗时 | 加速比 | 输出逐字节比对 |
|---|---|---:|---:|---:|---:|---|
| `stem.conv` | 标准卷积 | 44,236,800 | 11,727.56 ms | 7.899 ms | 1,484.7× | 409,600 B，0 差异 |
| `dark2.0.dconv` | 深度卷积 | 921,600 | 1,584.80 ms | 1.529 ms | 1,036.8× | 102,400 B，0 差异 |
| `dark2.0.pconv` | 逐点卷积 | 3,276,800 | 2,154.43 ms | 0.764 ms | 2,818.4× | 204,800 B，0 差异 |

#### 存储子系统改进对 Linux 启动时间的影响
| 配置阶段 | 改动内容 | 缓存行填充周期 | `Run /init` 时间 |
|---|---|---:|---:|
| `linux-mmu` 基线 | Sv32 MMU + 16 KB I-Cache + 2 KB D-Cache | 453 cycles | 59.90 s |
| `+ DDR_LINEBUF` | DDR 桥单行读缓冲 | 103 cycles | 15.67 s |
| `+ DDR_BURST` | AXI `INCR` 突发行填充 | 73 cycles | 9.62 s |
| `+ D-Cache 4 KB` | 4 KB 两路 LUT-RAM D-Cache | 73 cycles | 8.95 s |
| `+ I-Cache 32 KB` | 32 KB 流水化 I-Cache + BTB/IMeta LUT-RAM 映射 | 73 cycles | 8.02 s |

---

### 2.2 FPGA 资源与静态时序（Pango PDS 2025.2）
目标器件 `PG2L100H-6 FBG676`，顶层模块 `soc_linux_npu_top`，详细记录见 [`pnr_optimization_report.md`](docs/soc/pnr_optimization_report.md)：

- **静态时序**：`All Constraints Met`。`cpu_clk` (100 MHz) 慢角 Setup WNS `+0.171 ns`，慢/快角 Hold WHS `+0.060 ns / +0.044 ns`；`rgmii_clk` (125 MHz) Setup WNS `+0.915 ns`；`ddrphy_sysclk` Setup WNS `+0.393 ns`。
- **资源占用**：综合 LUT 约 `51.1k`（布局层占用 `91.59%`），FF `33.4%`，DRM `83.5%`，APM `71` 个。

---

### 2.3 仿真验证与波形
通过 `riscv-tests`（`rv32si/mi` 20/20、`env/v` Sv32 虚存测试 59/59、参数关闭等价测试 19/19）、Spike 指令级比对及 SoC+NPU 联调测试。全部波形图位于 [`docs/figures/waveforms/`](docs/figures/waveforms/)：

| 双发射配对流水 | AXI 突发缓存行填充 |
|---|---|
| ![Dual Issue Waveform](docs/figures/waveforms/dual_issue_pairing.png) | ![Cache Line Fill Waveform](docs/figures/waveforms/cache_line_fill_burst.png) |
| **Sv32 MMU 页表遍历** | **NPU 脉动阵列运算** |
| ![Sv32 MMU Waveform](docs/figures/waveforms/mmu.png) | ![NPU Systolic Waveform](docs/figures/waveforms/8x16.png) |

---

## 3. 目录结构

```text
.
├─ rtl/                # 双发射 CPU、Cache、AXI 互联与 Linux SoC 顶层 RTL
├─ npu/                # INT8 NPU V5、千兆以太网 RGMII 通路 RTL 与引脚约束
├─ firmware/           # 片上启动监控固件 (rvmon)、CoreMark 与 cmrun 源码
├─ software/
│  ├─ host/            # 上位机图像/视频推理客户端与量化参考模型
│  ├─ linux/           # Buildroot 配置、设备树 (.dts)、mmutest 与 npuctl 源码
│  └─ webui/           # Web 控制台服务 (CoreMark / Linux 终端 / NPU 推理)
├─ fpga/
│  ├─ constraints/     # 盘古 100Pro 时序与引脚约束 (.fdc / .pcf)
│  └─ scripts/         # Pango PDS 命令行构建与时序检查脚本
├─ sim/                # SystemVerilog Testbench 与 DDR/外设仿真模型
└─ docs/               # 架构说明、复现指南 (REPRODUCE.md)、Linux 移植记录、时序报告与框图
```

---

## 4. 复现与发布资源

- **工程复现指南**：构建 FPGA 工程所需的文件清单、顶层模块 `soc_linux_npu_top` 参数配置、DDR3 IP 规格以及软件上板步骤，详见 [**`docs/REPRODUCE.md`**](docs/REPRODUCE.md)。
- **预编译软件与技术报告**：Linux 内核镜像、OpenSBI、设备树、`cmrun.bin`、`npuctl` 与完整技术报告 PDF 发布于 [**GitHub Releases `v1.0.0`**](https://github.com/ugcos/RISC-V_CPU/releases/tag/v1.0.0)。

---

## 5. 许可证

本仓库自研硬件 RTL、固件、软件与文档采用 [Apache-2.0](LICENSE) 许可证发布；`firmware/vendor/coremark/` 与 `software/webui/xterm.*` 分别遵循其目录内附带的原始许可证。
