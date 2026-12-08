# FPGA 工程复现与文件清单

本文档说明如何在 Pango Design Suite (PDS 2025.2) 中从零搭建并综合、布局布线生成本项目的完整 SoC 位流，以及配套软件的构建与上板运行方式。

---

## 1. 工程顶层与构建配置

- **目标器件**：紫光同创 Logos2 `PG2L100H-6 FBG676`（盘古 100Pro 开发板）
- **综合工具**：ADS（语言标准设为 `SystemVerilog`）
- **顶层模块**：`soc_linux_npu_top`（位于 [`rtl/linux/soc_linux_npu_top.sv`](../rtl/linux/soc_linux_npu_top.sv)）
- **关键顶层参数（`full4` 配置）**：

| 参数名 | 值 | 说明 |
|---|---|---|
| `CPU_INIT_LOW` / `CPU_INIT_HIGH` | `ram-low.hex` / `ram-high.hex` | 片上 Boot Exec RAM 初始镜像（位于 `firmware/boot_init/`） |
| `MMU` | `1` | 启用 M/S/U 特权级与 Sv32 MMU |
| `DDR_LINEBUF` | `1` | 启用 DDR 桥单行读缓冲 |
| `DDR_BURST` | `1` | 启用 AXI `INCR` 突发缓存行填充 |
| `DCACHE_BYTES` | `4096` | 4 KB 两路组相联 LUT-RAM D-Cache |
| `ICACHE_BYTES` | `32768` | 32 KB 流水化 I-Cache |
| `ETH_DIAG` | `0` | 关闭以太网调试统计以收敛逻辑资源 |
| `BTB_LUTRAM` | `1` | 分支预测 BTB 表映射为 LUT-RAM |
| `ICACHE_META_LUTRAM` | `1` | I-Cache 元数据映射为 LUT-RAM |

---

## 2. 所需输入文件清单

在 PDS 工程中按以下分组添加设计源码、约束与初始化文件：

### 2.1 处理器与 SoC RTL（全部纳入）
- **处理器核**：`rtl/core/` 下全部 17 个 `.sv` 文件（`cpu_types_pkg.sv` 需最先编译）
- **缓存子系统**：`rtl/cache/` 下全部 5 个 `.sv` 文件（`native_cache.sv`、`pipelined_icache.sv`、`cache_frontend_native.sv`、`store_buffer.sv`、`cache_frontend.sv`）
- **板级平台**：`rtl/platform/pango_exec_ram.sv`、`rtl/platform/pango_clock100.sv`
- **SoC 互联与桥接**：`rtl/soc/soc_cpu_axi_master.sv`、`cpu_mem_router.sv`、`cpu_subsys.sv`、`soc_axi_fabric.sv`、`soc_axil_native.sv`、`soc_ctrl.sv`、`soc_ddr_bridge.sv`、`soc_ddr_arbiter.sv`
- **Linux 与顶层**：`rtl/linux/clint.sv`、`uart16550_lite.sv`、`linux_trace.sv`、`soc_linux_domain.sv`、`soc_linux_top.sv`、`soc_linux_npu_top.sv`

### 2.2 NPU V5 与千兆网 RTL
- `npu/rtl/` 下的基础与调度模块：`v21_board_reset.v`、`axi_dma.v`、`npu_v32_scheduler.v`、`v32_gemm_core.v`、`v32_im2col_addr.v`、`v32_local_dma.v`、`v32_output_pipe.v`、`v32_requant.v`、`v33_operand_bank.v`
- `npu/rtl/v1/`：`npu_bank_ram.v`、`pe_int8.v`、`systolic_array.v`
- `npu/rtl/v5/`：`v5_fifo.v`、`v5_host_link.v`、`v5_layer_engine.v`、`v5_local_mem.v`、`v5_npu.v`、`v5_vec.v`、`v5_wdma.v`、`v5_soc_bridge.v`
- `npu/rtl/v5/eth/`：`ref_clock.v`、`v5_async_fifo.v`、`v5_eth_front.v`、`v5_eth_rx.v`、`v5_eth_tx.v`、`v5_rgmii_io.v`
- 宏定义要求：编译 `npu_v32_scheduler.v`、`v5_local_mem.v` 与 `v5_npu.v` 时需启用 `` `define V5_LEAN ``。

### 2.3 DDR3 控制器 IP（需在 PDS IP Compiler 生成）
因厂商 IP 版权限制，仓库不包含 DDR3 PHY 文件。请在 PDS IP Compiler 中按以下规格生成模块名为 `ddr3_100pro_v115` 的 IP 并加入工程：
- **模式**：`Controller + PHY`，标准 256-bit AXI4 接口
- **存储参数**：Row Width = `15`，Column Width = `10`，Bank Width = `3`，DQ Width = `32`
- **参考时钟**：`50 MHz`（`free_clk`）

### 2.4 约束与初始化文件
- **时序与引脚约束**：
  - [`fpga/constraints/linux/soc_linux.fdc`](../fpga/constraints/linux/soc_linux.fdc)
  - [`npu/constraints/ddr3_100pro_v115.rcf`](../npu/constraints/ddr3_100pro_v115.rcf)
  - [`npu/constraints/pins_eth_rgmii.fdc`](../npu/constraints/pins_eth_rgmii.fdc)
- **Boot RAM 初始化**：`firmware/boot_init/ram-low.hex`、`firmware/boot_init/ram-high.hex`

### 2.5 PDS 生成流程
1. 新建工程并选择器件 `PG2L100H-6 FBG676`，添加上述全部设计与约束文件。
2. 确认顶层模块为 `soc_linux_npu_top` 并配置第 1 节参数。
3. 在 `Generate Bitstream` 选项中将配置电压设为 `High Voltage`，依次执行综合（Compile / Synthesize）、映射（Device Map）、布局布线（Place & Route）、静态时序分析（Report Timing）与生成位流（Generate Bitstream）。

---

## 3. 软件镜像与上板运行

1. **Linux 与固件编译**：基于 `software/linux/br2-external` 与 `software/linux/scripts/` 编译 OpenSBI（`fw_jump.bin`）、Linux 6.18.7 内核（`Image`）、设备树（`software/linux/dts/`）及用户态 `npuctl`；裸机测分固件源码位于 `firmware/linux/cmrun/`。
2. **硬件连接**：烧录位流后，连接开发板 UART 串口（`115200 8N1`）与千兆以太网口（主机网卡配置为 `192.168.1.100/24`，板卡硬件地址为 `192.168.1.11`）。
3. **启动 WebUI**：
   ```bash
   pip install -r software/webui/requirements.txt
   python software/webui/npu_webui.py --pack-dir <model_pack_dir> --tty <serial_port>
   ```
   浏览器访问 `http://127.0.0.1:8080` 即可运行 CoreMark 跑分、进入 Linux Web 终端或执行 YOLOX 图像与视频流检测。详细验收步骤参见 [`docs/BOARD_ACCEPTANCE.md`](BOARD_ACCEPTANCE.md)。
