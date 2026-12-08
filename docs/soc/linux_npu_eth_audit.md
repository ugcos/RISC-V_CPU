# Linux CPU + NPU + Ethernet 集成：第一阶段只读审计（2026-10-29）

分支 `soc/linux-npu-eth`（工作树 `wt/linux-npu-eth`），从 `linux/mmu-i32k-timing@5557cb44` 分出（与 tag `board/i32k-seed3-20261029`→`6c1313c5` 只差 `docs/linux/PERF_I32K.md` 两行）。
审计期间未修改任何稳定工作树。证据层级：〔源码〕〔仿真〕〔PDS〕〔实板-原始〕〔实板-口述〕。

## 1. 当前版本表

| 项 | CPU / Linux（I32K 种子 3） | NPU / Ethernet（phyrst-v2，"v2_fast" 包） |
|---|---|---|
| 源码 | `wt/linux-mmu-i32k-timing`，tag `board/i32k-seed3-20261029`（注释 tag，指向 `6c1313c5`） | `wt/eth-phyrst`（独立 git），分支 `phyrst-v2`；RTL 提交 `793aa53`，PDS 记录 `928eec0`，HEAD `097bd88`（只改 tests） |
| 源码核对 | tag 注释：133 个 PDS 已入库输入与该提交一致 | `delivery/phyrst_v2/build_source_manifest.csv` 127 项中 126 项与当前树 SHA256 相同；唯一差异 `constraints/npu_v21_ddr_board_top.pcf` 是 PDS 构建时自身改写（`build_summary.json` 记录 before/after）〔源码 CONFIRMED〕 |
| 顶层 | `soc_linux_top`（`rtl/linux/soc_linux_top.sv`），参数 MMU=1、DDR_LINEBUF=1、DDR_BURST=1、DCACHE 4096、ICACHE 32768 | `npu_v5_eth_top`（`npu_rtl/v5/eth/npu_v5_eth_top.v`），`V5_LEAN`，P=8 |
| PDS | `build/pds/linux-20261029T113816Z-i32k-handoff-seeds`，种子 3；CPU 慢角 setup WNS +0.201，全部角 0 违例，RAM PASS | `wt/eth-phyrst/prj_tasks`，2026-10-26；`ddrphy_sysclk` WNS +0.221，全部满足 |
| 位流 SHA256 | `12146b7476f3682d6f350d8616960d5aefdfd11464707877b367946356fcbabc` | `42c0168219da5bc51966ea01b638ea5ecd4e63912203b831828ed23759b3597e`（桌面包与 delivery 一致） |
| 实板 | 2026-10-29 原始串口：D2 PASS fill 73、DDR D-Cache 自检 PASS、`Run /init` 8.00 s ×2、mmutest ALL PASS（`build/runs/linux/board-i32k-seed3/`） | 2026-10-27 原始：link/ARP/PING/memtest PASS，netvec 416 fixed16 16/16、netvec 320 16/16 逐字节匹配，video w1 300 帧 5.895 fps、NPU 12.44 fps（320）；w2 第 3 帧读回失败（主机侧，原因未定） |
| 软件 | OpenSBI 1.8.1 `fw_jump.bin` eef5cfdf；Linux 6.18.7 `Image-hz100` 31b73c56（Buildroot 2026.08.1，HZ=100）；DTB `riscvcpu-mmu-256m-hz100.dtb` 837db135；rvmon（-DTRACE 布局） | PC：`yolo_host.py` 84939380、`video_host.py`、`v5proto.py`；模型包 `net_pack`(416)、`net_pack_320` |
| DDR IP | `ddr3_100pro_v115`（HMIC，AXI 256 bit，30 位地址），实例 `I_ips_ddr_top` 在顶层 | 同一 IP、同一实例名、同一 RCF |

旧资料：`SoC_interface.md`、`board_pack_eth`、`npu_v5_eth_top.sbit`（无 phyrst）均早于上表版本；接口以本表源码为准，不引用旧文档的地址。

## 2. 关键结构事实

1. **NPU 核与 AXI-B1 完全相同**〔源码 CONFIRMED〕：`eth-phyrst/npu_rtl` 与 `soc-axi-b1/npu/rtl`、本树 `npu/rtl` 逐文件 SHA256 比较，只有 `v5_npu.v`、`v5_local_mem.v`、`npu_v32_scheduler.v` 三个文件多一行 `` `define V5_LEAN ``（B1 由 soc_top 的 `V5_LEAN` 宏保证）。
2. **eth 顶层 = `npu_v5_uart_top`（6636209）去掉 V5_SOC + Ethernet 前端**〔源码 CONFIRMED，diff〕：一个 UDP 数据报 = 一条 v5proto 请求，`sel_udp` 把数据报字节送进同一个 `v5_host_link`，响应作为一个数据报发回。**UDP 协议、寄存器表、DMA 路径与 UART 版完全相同**，前端不直接控制 NPU，只通过 host link。新增寄存器 0x130–0x1B8（以太网诊断）和 0x800–0xFFC（抓包 RAM）。
3. **Linux 顶层保留了 AXI-B1 的 DDR 仲裁结构**〔源码 CONFIRMED〕：`soc_linux_top` 中 `soc_ddr_arbiter` 的 S0（B1 中接 `v5_wdma`）恒为空闲，S1 = CPU DDR 桥。B1 已在同一 IP 上把 wdma + CPU 桥接到一个 HMIC 并通过 PDS 与门级仿真（B1 ICD `specs/006-axi-soc-b1/D2-icd.md` §8 死锁分析）。
4. **地址冲突已确认**〔源码 CONFIRMED〕：`soc_axi_fabric` LinuxMap 把 `0x4000_2000–0x4000_2FFF` 给 UART（L1），B1 的 NPU 窗口是 `0x4000_2000–0x4000_AFFF`（`v5_soc_bridge` 默认 WIN_BASE）。旧基址不可沿用。
5. **DMA 地址空间冲突**〔源码 CONFIRMED〕：NPU 侧地址 = HMIC 物理地址，host link 允许 `[0, 256 MiB)`（`v5_host_link.v` `DDR_LIMIT=0x1000_0000`），模型包上传 0x0010_0000 起、特征图 0x0040_0000–约 0x00F0_0000，bench 用到 0x0500_0000。CPU DDR 窗口 `0xC000_0000 + off` → HMIC `off`，Linux 内存（256 MiB）= HMIC `0x0000_0000–0x0FFF_FFFF`。**不做转换则 NPU 会覆盖内核。**
6. Linux 内核配置〔源码 CONFIRMED，WSL `~/linux-mmu/out/build/linux-6.18.7/.config`〕：`CONFIG_DEVMEM=y`、`STRICT_DEVMEM` 未设、`OF_RESERVED_MEM=y`、无 UIO；无 PLIC（`irq_external_i=0`）。用户态可用 `/dev/mem` 访问 MMIO 与 DMA 区，不必改内核。

## 3. 接口对照表

| 接口 | CPU / Linux 侧（现状） | NPU / Eth 侧（现状） | 集成要求 |
|---|---|---|---|
| DDR 用户口 | `soc_ddr_bridge`：CPU 时钟 100 MHz → 四相握手 → core_clk；AXI 256 bit，单拍或 8 拍 INCR（突发读 `DDR_BURST`），一次一笔，地址 `{2'b00,off[29:5],5'b0}`，等 B 才回 CPU | `v5_wdma`：core_clk，AXI 256 bit，INCR 最长 16 拍，最多 4 笔在途，整笔 W 进 FIFO 后才发 AW，RREADY/BREADY 恒 1 | 已有 `soc_ddr_arbiter`（ID 全 0，授权顺序 FIFO 深 8，AR/AW 轮询）；两边宽度相同，**无需宽度转换** |
| 错误响应 | 桥：越界 DECERR/SLVERR；HMIC resp 透传 | wdma：rresp/bresp≠0 置 `rd_err/wr_err` 粘滞，host link 回 status 4 | 不变 |
| MMIO | fabric（LinuxMap）3 个 Lite 口：CLINT/UART/soc_ctrl；未映射 DECERR | NPU 寄存器总线 16 位地址、两拍访问；`v5_soc_bridge` CDC，CPU 写白名单 0x100–0x10C、0x120、0x124，其余写回 error | 新增第 4 个 Lite 口 + 新基址 |
| 时钟 | CPU：`pango_clock100`（free_clk 27 MHz → 100 MHz GPLL），与 core_clk 异步 | NPU/link/wdma：core_clk = `ddrphy_sysclk` 93.75 MHz；RGMII：RXC → GPLL（`ref_clock`）125 MHz，与 core_clk 异步，前端内部异步 FIFO | 三域保持；新增约束只来自 eth fdc |
| 复位 | `v21_board_reset`（同一模块）→ DDR resetn；CPU 等 DDR ready，KEY0 只复位 CPU | 同一 `v21_board_reset`；PHY 复位由 free_clk POR 20 ms 产生 | 合并为一份；PHY 复位逻辑照搬 |
| UART 引脚 B24/… | Linux 控制台（16550 子集，115200） | host link 的 UART 通道（919 kbaud） | 引脚只给 Linux；host link 只走 UDP |
| 以太网引脚 | 无 | 13 个 RGMII/PHY 引脚 | 纯增量，与 CPU 引脚无重叠〔fdc 比较 CONFIRMED〕 |
| 控制权 | 无 NPU | host link 独占寄存器总线（B1 的 `soc_gnt` 只在 `link_idle` 时授权 CPU 单拍访问） | 需新增事务级所有权（见风险 6） |

## 4. 风险清单

| # | 风险 | 判定 | 证据 | 处置 |
|---|---|---|---|---|
| 1 | 两个 DDR 控制器 | **CONFIRMED 可统一** | 两个顶层用同一 `ddr3_100pro_v115`、同实例名 `I_ips_ddr_top`、同 RCF、同 DDR 引脚；`soc_linux_top` 已有仲裁器空口 | 只保留一个实例，wdma 接 S0 |
| 2 | 协议/宽度/突发/ID/背压不兼容 | CONFIRMED 兼容 | 见 §3；B1 ICD §8 死锁分析；arbiter 仿真断言 `ARB_HMIC_RREADY_LOW` | 直接复用；集成仿真保留断言 |
| 2a | 4 KiB 边界 | LIKELY 无影响 | wdma 最长 512 B；偏移 0x1000_0000 保持 4 KiB 对齐，突发切分与独立 NPU 相同 | 定向仿真覆盖跨 4 KiB 地址 |
| 3 | Cache 不一致 | CONFIRMED 可规避 | D-Cache 只缓存 `[0xC000_0000,0xD000_0000)`（`DdrCacheLimit`），写穿透；行缓冲同窗口；`0xD000_0000+` 由硬件强制不缓存 | NPU 缓冲全部放 `0xD000_0000+`；不声明 `dma-coherent` |
| 4 | UART 与旧 NPU MMIO 冲突 | **CONFIRMED 冲突** | `soc_axi_fabric.sv:55`、`v5_soc_bridge.v` WIN_BASE | NPU 移到 `0x4002_0000–0x4002_FFFF`；其余外设无冲突（CLINT 0x4001_0000–BFFF、soc_ctrl 0x4000_B000） |
| 5a | 时钟/PLL | LIKELY 够用 | GPLL：Linux 3、eth 3（各含 DDR 2 个），合并预计 4/6；PPLL 2/6 | 综合后核对 |
| 5b | RGMII 时序 | LIKELY 不变 | IO 原语、IODELAY 值、generated clock 约束原样搬入 | 约束逐行复制；PDS 检查 rgmii 域 |
| 5c | 复位顺序 | CONFIRMED | 两侧同一 POR；CPU 已等 `mem_ready` | CPU 复位不复位 NPU（模型参数保留） |
| 6 | Ethernet 与 Linux 控制权竞争 | **CONFIRMED 需新增** | host link 多包事务（写描述符→设起止层→启动→轮询），CPU 可在包之间写同一寄存器 | 新增 OWNER 寄存器（默认 HOST）；CPU 持有时 host 的 DMA 命令回 busy、NPU 控制写被忽略；CPU 复位自动释放 |
| 7a | 仲裁公平/吞吐 | LIKELY 可接受 | 轮询；NPU 推理时 Linux 取指延迟上升（未测） | 并发测试记录 Linux 侧时延与 NPU 周期 |
| 7b | DMA 越界写 Linux | **CONFIRMED 须处理** | 风险 5 事实 | 在 wdma 与仲裁器之间做窗口约束：`HMIC = 0x1000_0000 | npu_addr[27:0]`，越界置粘滞标志；硬件保证 NPU 写不到 `0x0000_0000–0x0FFF_FFFF` |
| 7c | 复位打断事务 | LIKELY | CPU 复位时桥在途；arbiter 只随 core 复位 | 桥已在 rst_c 下排空；NPU 侧不随 CPU 复位 |
| 8 | Linux 驱动/中断 | CONFIRMED 无 IRQ | 无 PLIC | 轮询 + 超时；用户态 `/dev/mem` 工具；正式驱动可选 |
| 9 | 资源/时序 | **LIKELY 紧张** | PDS 实测：Linux LUT 27 982、FF 21 841、DRM 17 格、APM 2 格；eth LUT 39 416、FF 33 088、DRM 115 格、APM 36 格；DDR IP 约 6.2k LUT 两边重复。估计合并 LUT 约 55–61k / 66 600（83–92%），DRM 约 130/155。参照 B1（T081 CPU+NPU+HDMI）LUT 54 526（82%）时 CPU WNS +0.441 | 先只做综合拿真实数据再决定是否全流程；I32K 的 APM 位置锁定 pcf 需随顶层重新生成 |
| 10 | 原功能被破坏 | LIKELY 可保持 | 协议/寄存器/模型包不变；变化点：UART 通道不可用（主机已默认 udpraw）、新增 OWNER 寄存器、NPU 地址整体偏移对主机透明 | 回归 netload/netvec 416/320/视频 |
| 11 | PDS license 到期 | **CONFIRMED** | `pds_F4A80DA47D72.lic` 到期日 2026-11-03 | 全流程 PDS 须在 11-03 前完成；否则需用户续期 |

## 5. 结论

不存在无法从源码确定的阻塞项。最小改动方案是"**Linux I32K 顶层 + B1 的 wdma/arbiter 连接方式 + eth 顶层的 NPU/host link/以太网段**"，NPU 核、host link、以太网 RTL、UDP 协议、主机工具与模型包都不改；新增的只有：NPU MMIO 新基址、DMA 窗口约束、OWNER 寄存器、fabric 第 4 个 Lite 口。方案和阶段见 `linux_npu_eth_plan.md`。
