# Linux CPU + NPU + Ethernet 集成：架构方案、接口契约与阶段计划（2026-10-29）

依据：`linux_npu_eth_audit.md`。原则：Linux I32K 的 CPU 域 RTL、NPU 核、host link、以太网前端、UDP 协议、PC 工具、模型包都不改；
只在集成顶层和 fabric 增加必要的连接与保护。

## 1. 推荐架构

```
              free_clk 27M ──► pango_clock100 ──► cpu_clk 100 MHz
 ┌──────────── soc_linux_domain (Npu=1) ──────────────────────────────┐
 │ cpu_subsys(I32K, MMU) → soc_axi_fabric(LinuxMap, NpuPort=1)        │
 │   L0 CLINT 0x4001_0000   L1 UART 0x4000_2000   L2 soc_ctrl 0x4000_B000 │
 │   L3 NPU   0x4002_0000 → soc_axil_native → v5_soc_bridge ══CDC══╗   │
 │   DDR 0xC000_0000.. → soc_ddr_bridge ════════CDC═════════════╗  ║   │
 └──────────────────────────────────────────────────────────────╫──╫──┘
 core_clk 93.75 MHz（DDR IP ui 时钟）                            ║  ║
   UDP ← v5_eth_front(RGMII 125 MHz 域, 异步 FIFO) → v5_host_link ◄──╫──╝ 寄存器总线（link_idle 时授权 CPU）
   v5_host_link / v5_npu ─► v5_wdma ─► npu_win(0x1000_0000|a[27:0]) ─► S0 ┐
                                                   CPU 桥 ───────────────► S1 ┴ soc_ddr_arbiter ─► I_ips_ddr_top（唯一）
```

## 2. 接口契约（冻结版本 C1）

### 2.1 DDR（唯一控制器 `I_ips_ddr_top`，HMIC AXI 256 bit）

| 区间（HMIC 物理） | CPU 视图 | 所有者 | 缓存 |
|---|---|---|---|
| `0x0000_0000–0x0FFF_FFFF` | `0xC000_0000–0xCFFF_FFFF` | Linux（内核、页表、OpenSBI `0xCFC0_0000`、DTB） | D-Cache 写穿透 + 行缓冲 |
| `0x1000_0000–0x1FFF_FFFF` | `0xD000_0000–0xDFFF_FFFF` | NPU 窗口（NPU 侧地址 `0x0000_0000–0x0FFF_FFFF`） | 硬件不缓存 |
| `0x2000_0000–0x3FFF_FFFF` | `0xE000_0000–0xFFFF_FFFF` | 未分配 | 不缓存 |

- NPU 侧所有 DMA（host link、NPU 层引擎、bench）经 `npu_win`：`HMIC = 0x1000_0000 | npu_addr[27:0]`。`npu_addr[31:28]≠0` 时置粘滞 `win_err`（MMIO 可读，KEY1/CLEAR 清除），地址仍被约束在窗口内。
  结论：NPU 不可能写到 Linux 区；PC 工具、`desc.bin` 中的地址保持不变（全部 < 256 MiB）。
- NPU 窗口内布局沿用模型包：描述符 `0x0010_0000`，参数到约 `0x0031_0000`，特征图 `0x0040_0000–0x00F0_0000`，bench `0x0100_0000–0x05FF_FFFF`。
  Linux 侧另用 `0x0F00_0000–0x0FFF_FFFF`（CPU `0xDF00_0000`）作为 Linux→NPU 输入/输出暂存区（16 MiB，契约保留，PC 工具不使用）。
- 仲裁：`soc_ddr_arbiter` 原样（AR/AW 轮询，ID=0，授权顺序 FIFO 深 8）。

### 2.2 Cache 与可见性协议

- CPU→NPU：CPU 写 `0xDxxx_xxxx` 是不缓存单字写，桥收到 HMIC B 后才完成；随后 `fence` + MMIO 写 START。无需维护。
- NPU→CPU：NPU 在 DONE 前已收到全部 B（B1 ICD §6）；CPU 读 `0xDxxx_xxxx` 不经 D-Cache。无需失效。
- 禁止把 NPU 缓冲放进 `0xC000_0000–0xCFFF_FFFF`；DTB 不写 `dma-coherent`。

### 2.3 NPU MMIO

- 基址 `0x4002_0000`，长度 `0x1_0000`；CPU 地址 `0x4002_0000 + r` ↔ NPU 寄存器 `r`（与 v5proto REGRD/REGWR 的寄存器号相同）。
- 32 位、字对齐访问；读：全部寄存器（含 perf 表 0x1000–0x8FFC、以太网诊断）；写白名单：`0x084 CLEAR`、`0x100 CTRL`、`0x104 DESC`、`0x108 FIRST`、`0x10C STOP`、`0x120/0x124 MBOX`、`0x1C0 OWNER`；其它写、非字对齐、非全字写 → SLVERR（Linux 收到总线错误）。
- 读延迟：两次 CDC 握手 + 等 `link_idle`；UDP 请求处理期间 CPU 访问被推迟到该请求结束（最长一次 4 KiB READ，约数十 µs）。用户态工具对所有轮询设超时。
- 新寄存器（集成顶层实现）：
  - `0x1C0 OWNER`：bit0 = 1 表示 CPU 持有。写 1 只在 `!npu_busy && !h_own` 时生效；写 0 总是生效。CPU 复位自动清 0。读：`{win_err[31], 29'd0, cpu_rst[1], owner[0]}`。
  - `0x1C4 INTEG_ID` = `0x4C4E4531`（"LNE1"，集成版本标识，PC 工具可据此区分）。
- CPU 持有时：host link 的 WRITE/READ/DDRCRC 回 status 5（busy），host link 对 `0x084/0x100–0x10C` 的写被丢弃；PING/REGRD 仍可用（PC 可监测）。HOST 持有（默认）时：CPU 写 `0x100–0x10C` 被丢弃（总线不报错，读回可见未生效）。
- 无中断（无 PLIC），完成检测 = 轮询 `0x110` bit1 DONE / bit0 BUSY，错误 = `0x110[15:8]` 与 `0x008` rd/wr_err。

### 2.4 时钟、复位、DDR ready

- 时钟：cpu_clk 100 MHz（GPLL）、core_clk 93.75 MHz（DDR IP）、rgmii 125 MHz（GPLL），三域互为异步，约束沿用两侧 fdc。
- 复位：POR（`v21_board_reset`）→ DDR IP → `init_done` 同步 → core 域 `rst_n` → NPU/link/wdma/eth 释放；CPU 在 `mem_ready` 后释放。KEY0 只复位 CPU（NPU 与 DDR 参数保留，OWNER 清 0）。KEY1 清 NPU/DMA 错误与 `win_err`。PHY 复位：free_clk POR 后 20 ms（与 phyrst-v2 相同）。
- DDR ready：CPU 侧 `soc_ctrl` 原有 DDR ready 位；NPU 侧 `0x008` bit0。

### 2.5 控制权与事务

| 动作 | PC/UDP（默认 HOST） | Linux（OWNER=CPU） |
|---|---|---|
| 接收图像/模型 | host link WRITE 到 NPU 窗口 | CPU 写 `0xD000_0000+` |
| 启动推理 | REGWR 0x104/0x108/0x10C/0x100 | MMIO 同一组寄存器 |
| 完成报告 | REGRD 0x110 轮询 | MMIO 轮询 0x110 |
| 读取结果 | host link READ | CPU 读 `0xD000_0000+` |
| 监测 | 始终可 | 始终可（含 perf、以太网计数） |

### 2.6 引脚与资源归属

UART B24/… → Linux 控制台；RGMII 13 脚 + `phy_rstn` → 以太网前端；DDR、KEY0/1、LED、free_clk、ref_clk 与两侧相同。LED 沿用 Linux 定义，LED7 改为 `ddr_diag | npu/dma 错误 | win_err`。

## 3. 阶段计划与验收

| 里程碑 | 内容 | 验收（层级） |
|---|---|---|
| M1 | 集成顶层 `soc_linux_npu_top`（参数 `ENABLE_NPU`、`ENABLE_ETH`）、fabric L3、npu_win、OWNER；PDS 脚本加入 NPU/eth 文件与约束 | ModelSim 编译 0 错；ENABLE_NPU=0 时 rvmon D2 自检仿真与基线相同；NPU 闲置时 DDR 单元测试 PASS〔仿真〕 |
| M2 | MMIO 闭环 | rvmon/裸机读 ID 0x56354841、INTEG_ID、写 DESC 读回、白名单外写 SLVERR、OWNER 互斥〔仿真〕 |
| M3 | 共享 DDR/DMA | host link 帧注入（v5proto）WRITE/READ/DDRCRC 落在 HMIC `0x1000_0000+`；越界地址被约束；CPU 并发访问 DDR 时数据一致；guard 字节不变〔仿真〕 |
| M4 | 以太网通路 | 综合检查点：资源、RAM 映射；UDP 帧级仿真（复用 eth tests）〔仿真/综合〕 |
| M5 | Linux 软件 | DTB 加 NPU 节点；用户态 `npuctl`（/dev/mem）：probe/owner/start/poll/超时/错误/perf；QEMU 不可模拟 NPU，只做编译与参数检查 |
| M6 | 联合验证 | 仿真全套回归一次 |
| M7 | PDS + 上板包 | CPU 慢角 WNS ≥ +0.10、其余时序角 0 违例、RAM 检查 PASS；单一位流 + SHA256 + 清单；人工上板清单；**license 2026-11-03 到期前完成** |

实板验收（用户操作）：D2 自检 → DDR 自检 → Linux 启动 + mmutest → `npuctl probe` → PC `run_eth_stages.py --raw --from 1`（含 netload、netvec 416/320、视频）→ Linux 持有 OWNER 时 PC 得到 busy → Linux 跑一次推理并与 PC 结果一致。

## 4. 已决定的选择（可逆，若不同意请指出）

1. NPU MMIO 基址 `0x4002_0000`（64 KiB）。
2. NPU DMA 窗口 = HMIC `0x1000_0000–0x1FFF_FFFF`，OR 约束，不做错误响应（避免改 wdma）。
3. 默认 HOST 持有，Linux 显式申请；CPU 复位自动释放。
4. Linux 侧先用用户态 `/dev/mem` 工具，不改内核配置；正式内核驱动不在本轮必需范围。
5. host link 的 UART 通道在集成版关闭（引脚归 Linux）。

## 5. 实施记录（M1–M3，〔仿真〕2026-10-29）

| 改动 | 文件 | 默认参数下是否改变原设计 |
|---|---|---|
| NPU 寄存器窗口走 AXI：LinuxMap 下 `0x4002_xxxx` 也送 AXI（`NpuWin`） | `rtl/soc/cpu_subsys.sv` | 否（`NpuWin=0`） |
| fabric 把 `0x4002_xxxx` 译到 Lite 口 1；`soc_linux_domain` 按地址位 17 在 UART 与 NPU 桥之间分路 | `rtl/soc/soc_axi_fabric.sv`、`rtl/linux/soc_linux_domain.sv` | 否（`Npu=0`，纯连线） |
| `v5_soc_bridge` 写白名单加 CLEAR/OWNER（`WR_EXT`） | `npu/rtl/v5/v5_soc_bridge.v` | 否（`WR_EXT=0`） |
| 集成顶层 | `rtl/linux/soc_linux_npu_top.sv` | 新文件 |
| 以太网 RTL、引脚约束原样导入 | `npu/rtl/v5/eth/`、`npu/constraints/pins_eth_rgmii.fdc`（`npu/IMPORT_ETH_SHA256.txt`） | — |

仿真结果（ModelSim RTL，DDR 为稀疏行为模型，非实测带宽）：

| 用例 | 结果 |
|---|---|
| `npu_m2`（`run_soc_linux.py tb/linux/npu_m2.c --m4 --mmu --burst --linebuf --d4k --i32k --npu` + `npu_m2.script`） | PASS：ID/INTEG_ID；OWNER 互斥（双向丢弃写、claim/release、主机释放、KEY0 自动释放）；SLVERR→store fault(7)，DECERR→load fault(5)；主机 WRITE/READ/DDRCRC 64 B 与 3×4 KiB 落到 HMIC `0x1000_0000+`，CPU 从 `0xD010_0000` 读回一致；越界 WRITE 回 status 3；CPU 持有时主机 DMA 回 status 5；4 KiB 传输期间 CPU 并发读写 Linux 区与 NPU 窗口无错；Linux 区 guard 不变；24 个应答数据报逐字节相同 |
| rvmon D2，`soc_linux_top`（Npu=0） | PASS fill 58 / store 35 / uload 45（与 I32K 记录相同） |
| rvmon D2，`soc_linux_npu_top` | PASS fill 58 / store 35 / uload 45 |

未覆盖（仿真）：NPU 真实推理（NPU 核与 phyrst-v2 逐字相同，实板已验证）；RGMII 前端（仿真用桩模块，前端由 eth-phyrst 测试和实板覆盖）；`win_err` 置位路径（host link 已拒绝越界地址，只有描述符错误才会触发）。

Linux 软件：内核 `Image-hz100`（31b73c56）不变；DTB 加 NPU 节点（`NPU_SOC=1 build_mmu_dtb.sh`，不加时与板上 DTB 837db135 逐字节相同）；用户态 `linux/npu/npuctl.c`（Buildroot GCC 15.3 静态链接）。
