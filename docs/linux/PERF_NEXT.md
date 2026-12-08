# 突发读之后的优化候选排序（阶段 B，2026-10-29）

依据层级：〔实板〕P3 实板追踪（`MMU_PERF.md` P3）；〔QEMU〕下面的离线缓存模拟；〔仿真〕RTL 仿真。QEMU 和仿真都不是实板性能，
只用来排序。突发读 B 的实板数据还没有（`BURST_T5.md`），所以每次填充的周期 F 在实板上 UNKNOWN（仿真 58，P3 实板 104）。

## 1. 离线缓存模拟（〔QEMU〕）

方法：`scripts/linux/perf/qemu_cache_sweep.py`。QEMU 11.0 打开插件另行构建（WSL `~/qemu-plug`，不改 Buildroot 输出），
`contrib/plugins/cache.c` 经 `scripts/linux/perf/qemu_cache_plugin_wt.py` 改成与 RTL 相同的 D 策略：2 路 LRU、32 B 行、
写直通且写不分配、只统计物理地址 `[0xC000_0000, 0xD000_0000)`。I-Cache 16 KiB 2 路 32 B（插件按虚拟取指地址，近似）。
负载：P3 同一 `Image-hz100`（31b73c56）和 `fw_jump.bin`，QEMU 自己的 DTB；`boot` = 上电到 `login:`；`cmds` = 再执行
boot2 的命令（md5sum×2、dd、ls -lR 等，不含追踪循环）。`-icount shift=0`。原始日志 `build/t4/qemu_cache/`。

| 配置 | boot：D 读缺失 | boot：I 缺失 | cmds 段（cmds−boot）：D 读缺失 | cmds 段：I 缺失 |
|---|---|---|---|---|
| 基线 D 2K/2 路，I 16K | 2,202,447 | 3,766,466 | 770,893 | 859,118 |
| D 4K/2 路 | 1,603,228（−27%） | — | 675,666（−12%） | — |
| D 4K/4 路 | 1,473,635（−33%） | — | 593,894（−23%） | — |
| D 8K/2 路 | 1,208,521（−45%） | — | 438,431（−43%） | — |
| D 16K/2 路 | 944,949（−57%） | — | 314,987（−59%） | — |
| I 32K/2 路（D 2K） | 2,221,344 | 2,386,945（−37%） | 762,815 | 547,625（−36%） |

其他计数（boot，D 2K）：D 读 2429 万次，DDR 窗口 store 1845 万次（写不分配，store 缺失 686 万）；执行指令 1.14 亿条。

## 2. 候选排序

| # | 候选 | 改善什么 | 证据与可信度 | 预期收益（未测量） | 修改范围 / 风险 |
|---|---|---|---|---|---|
| 1 | DDR 窗口 store 不再阻塞（把 store buffer 窗口扩到 D 可缓存的 DDR 窗口） | 启动、吞吐 | 〔实板〕阻塞 store 占 17–29% 时间（P3 追踪窗口）；〔QEMU〕启动 1845 万次 store，每次阻塞约 35 周期（rvmon `store_cycles=35`） | 上限是 store 时间占比；连续写由排空速率（每次一笔 AXI 写）限制，实际可得 UNKNOWN | 中：`store_buffer` 的前提"窗口内的 store 不会出错"要对 DDR 重新论证（越界不可能；`mem_ready` 掉落时 CPU 已被复位，§3）；顺序、FENCE、SFENCE、AMO、页表遍历要逐条核对 |
| 2 | I-Cache 16K → 32K | 启动、代码量大的负载 | 〔QEMU〕I 缺失 −37%（启动少 138 万次填充），多于 D 4K 的 −60 万 | 按 F 周期估算；F 在实板 UNKNOWN | 低–中：I-Cache 数据阵列在 DRM（56/155 已用），扩容主要风险是时序 |
| 3 | D-Cache 2K → 4K（或 8K） | 启动、数据密集负载 | 〔QEMU〕D 读缺失 4K −27%/−12%，8K −45%/−43%；〔实板〕0.5 ms 窗口内 D 重取 7–19% | 低于 #2（4K），8K 与 #2 相当 | 低–中：D-Cache 必须保持 LUT-RAM（x72 DRM 故障），容量翻倍约增加数百 LUT；读多路选择更宽，时序风险 |
| 4 | 行缓冲命中路径 | — | 突发后 D/I 填充不再走行缓冲；B 配置中行缓冲只服务窗口内单拍读（按源码推断几乎没有） | 小 | 建议在 C 配置（`LINEBUF=0`）实板验证后去掉行缓冲以省资源，不做优化 |
| 5 | 桥 CDC 握手 | 每次 DDR 访问的固定开销 | 〔仿真〕突发首拍前约 40 周期中，CDC 往返占比 UNKNOWN（需要拆分探针） | UNKNOWN | 高：协议安全，必须有专项验证，暂不做 |

排序理由：#1 的上限最大，但收益最不确定、正确性风险最高；按总任务书 B2 第 3 条，先做设计分析和小规模仿真实验，不直接改生产 RTL。
#2、#3 改动小、可单变量比较，而且 QEMU 数据给出了可证伪的预期（缺失下降比例）。D-Cache 是任务书点名的 B1，先按 B1 做 4K 候选；
同时记录：按 QEMU 数据 I-Cache 32K 的潜在收益更大，B1 之后优先评估。

## 3. 各候选的下一步

- **B1（D-Cache 4K）**：独立工作树和分支（从 `linux/mmu-burst` 分出，不改 B 候选），只改 `cpu_subsys` 的 `DBytes`；
  验证：Cache 单元/窗口测试、`run_cpu_ddr.py`（含 `--burst`）、`compare_param_off`、rvmon D2；PDS + RAM 检查（D-Cache 必须仍为 LUT-RAM）；
  实板与 B 单变量比较（同一 I1–I7 输入，只差 `DBytes`）。在 B 的实板结果出来之前不跑 PDS。
- **B2（posted store）**：先写设计，逐条核对 `store_buffer` 契约在 DDR 窗口下是否成立；用 `run_cpu_ddr.py` 和 rvmon `store_cycles` 做小规模实验。
- **I-Cache 32K**：B1 之后。
