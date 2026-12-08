# I32K：I-Cache 16 KiB → 32 KiB 单变量候选（2026-10-29，分支 `linux/mmu-icache32k`，从 B1 记录 `d57166df` 分出）

与 B1（`PERF_B1_DCACHE.md`，D-Cache 固定 4 KiB LUT-RAM，实板通过，tag `board/b1-d4k-20261029`）只差一个变量：`ICACHE_BYTES = 32768`。
审计与预期见 `PERF_NEXT.md` §4.3（在 `linux/mmu-burst` 上，提交 `39505362`）。**PDS 已跑（未达 WNS 门槛，见文末），未上板。**

## 改动

- `0bde63d0`：`cpu_subsys.ICacheBytes` → `cache_frontend.IBytes`（默认 16384，与改前相同）；`soc_linux_domain`/`soc_linux_top` `ICACHE_BYTES`；
  `run_pds_linux.py --icache-bytes`；TB 顶层 `tb_cpu_ddr_burst_d4k_i32k`、`tb_cpu_ddr_atomic_burst_d4k_i32k`、`tb_soc_linux_m4_mmu_burst_linebuf_d4k_i32k`；
  `run_cpu_ddr.py --i32k`、`run_soc_linux.py --i32k`。
- 从 `linux/mmu-dcache4k` cherry-pick 的 D-Cache 自检工具（`00eb4978` → `6bb725f7`）与 B1 记录（`31d05d06`、`02a9a35e`）。
- 新定向用例 `tb/linux/ddr_fencei_sets.S`（`run_cpu_ddr.py` 用例 `fencei_sets`）：在 32K 才存在的高组号（264、511）填满两路 + 第三个标签，
  运行时改写代码 → FENCE.I → 必须执行到新代码；替换与重填；16K 下同样有效。

## 仿真结果（〔仿真〕，结果 `build/runs/i32k/*.json`）

| 检查 | 命令 | 结果 |
|---|---|---|
| 默认参数等价（ICACHE 16K） | `run_cpu_ddr.py --burst --d4k --cases exec exec_atomic --stall-seeds 1`、`--cases dways dways_iss` | 8 次运行全 PASS（Spike），**周期与 B1 树逐项相同**（exec 8917/16671，exec_atomic 9009/16972，dways 191595/533854，dways_iss 191406/533410） |
| FENCE.I 高组号，16K | `--burst --d4k --cases fencei_sets` | PASS ×2（Spike 286 条） |
| I32K 全集 | `--burst --d4k --i32k --cases exec exec_atomic poison branch_pair branch_next fencei_sets dways dways_iss dways_wrong` | 22 次运行全 PASS；Spike 比对全 PASS；dways_wrong 注入被检出 |
| SoC rvmon D2（I32K） | `run_soc_linux.py firmware/linux/rvmon.c --m4 --mmu --burst --linebuf --d4k --i32k --opt=-Os --define SIM` + `mon.txt`（`e2672c1d`） | D2 PASS，fill 58 / store 35 / uload 45，与 B1 相同 |

观察：32K 下 `exec` 12,501 周期（16K 8,917），I 侧突发次数相同（132）；差值 3,584 = 14 次 FENCE.I × 256 周期——FENCE.I 逐组扫描从 256 组变为 512 组
（`pipelined_icache` Scan 状态每拍一组）。这些小用例的工作集远小于 16K，看不出容量收益。Linux 运行期 FENCE.I 次数 UNKNOWN，每次多 2.56 µs。

未覆盖：`tb/linux/tb_cache_regions.sv` 写死 `IBytes(16384)`，未在 32K 下运行；`fencei_sets` 没有做"扫描漏掉高组号"的变异验证（UNKNOWN）。

## PDS 申请（未运行，需批准）

```
PY scripts/linux/run_pds_linux.py i32k --mmu --linebuf --burst --dcache-bytes 4096 --icache-bytes 32768 --trace 0,0,0,0 --fw <本树重建的 rvmon -DTRACE 固件，SHA 须与 B 的 firmware-20261028T110407562857Z-fbb2f16c 相同>
PY scripts/linux/check_ram_linux.py build/pds/linux-<stamp>-i32k > build/pds/linux-<stamp>-i32k/ram_check.json
```
判据：CPU 慢角 WNS ≥ +0.10 ns，其余 setup/hold 不为负；RAM INIT 0 不一致；I-Cache `data0/data1` 各 2K×64 在独立 DRM36K（预期共 8 块）；
D-Cache 仍为 512×32 LUT-RAM、无 `_bwe_`/x72 合并；记录 LUT/FF/DRM。上板前跑 DDR 自检（`ddr_dcache_ways.S -DBOARD -DDBYTES=4096`），
再与 B1 同输入比较 `Run /init`、首条命令 uptime、md5sum×2、dd、ls（两次启动一致且差 > 0.01 s 才算收益）。

## PDS 结果（〔PDS〕2026-10-29，用户批准；`build/pds/linux-20261029T065158Z-i32k`）

输入：源码 = `b99f13d0`（`result.json` 132 个输入与 HEAD 逐个一致）；顶层改写 `MMU=1, TRACE=1 (0,0,0,0), DDR_LINEBUF=1, DDR_BURST=1, DCACHE_BYTES=4096, ICACHE_BYTES=32768`；
固件 `build/runs/rtl/T008/firmware-20261029T065129307063Z-c0cf5117`（rvmon -DTRACE，`ram-low/high.hex` 与 B 的 `fbb2f16c` 逐字节相同）。位流 SHA256 `5d1957b0…`。

| 项 | B1（D4K/I16K） | I32K | 判据 |
|---|---|---|---|
| CPU 慢角 setup WNS | +0.198 | **+0.020** | ≥ +0.10：**不满足** |
| 慢角 hold / 快角 setup / 快角 hold | +0.060 / — / +0.045 | +0.063 / +3.060 / +0.045 | 不为负：满足；全报告 0 条 VIOLATED |
| LUT / FF / 分布式 RAM / DRM | 26,202 / 23,408 / — / 56 | 26,862 / 24,178 / 1,692 / 60 | DRM +4 与审计估算一致 |
| RAM（`check_ram_linux.py`） | PASS | PASS：INIT 0 不一致；D-Cache `data0/data1` 512×32 LUT-RAM，无 DRM 行；全网表无 `_bwe` | |
| I-Cache 映射 | 每路 TDP 1K×36 + 1K×28 | 每路 SDP 3×2K×18 + 2K×10（`GTP_DRM36K_E1`，两路独立，共 8 块）；标签 512×18 `GTP_DRM18K_E1` + LUT-RAM 副本 | SDP ≤×18、无字节写使能，不是 x72/`BWEA[7:4]` 故障模式；但此 SDP 配置未上过板 |

最差三条慢角路径都起于 `u_cpu/ex_q[467]`，终点为 D 侧 `gen_cache.state_q_reg[0]/CE`（+0.020）、`u_dcache/cached_q`（+0.036、+0.096），14 级逻辑——
D 侧请求接受路径（与 B 的 `m_kill_q → u_dcache/cached_q` 同族），不经过 I-Cache。推断：I-Cache DRM 与 LUT 增加改变了布局，挤压了这条已有的紧路径（UNKNOWN，未验证）。
`run_pds_linux.py` 没有布局种子选项。结论：**本候选不晋级**；上板只能作为不晋级的诊断测量（所有角 slack 为正，含 0.150 ns 时钟不确定度）。

## 实板诊断（〔实板〕2026-10-29，用户烧录 `5d1957b0…`；**不晋级**：WNS 未达门槛）

包 `build/runs/linux/board-i32k/`（软件与 B1 包逐个相同，见 `SHA256SUMS`）。顺序：D2 自检 → DDR 自检 → KEY0 → boot1 → KEY0 → boot2。

| 指标 | B1（I 16K） | I32K | 差 |
|---|---|---|---|
| rvmon D2 | PASS 76/35/62 | PASS 76/35/62 | 相同 |
| DDR D-Cache 自检（`dtest-d4k.bin` `05e5fb7b…`） | PASS，errors 0，hit256 468 周期 | PASS，errors 0，hit256 **687** 周期 | +219 ≈ 3 次 I 行填充，原因 UNKNOWN |
| `Run /init`（boot1 / boot2） | 8.95 / 8.95 s | **8.00 / 8.00 s** | −0.95 s（−11%） |
| 首条命令 uptime（boot1 / boot2） | 16.42 / 16.38 s | **15.16 / 15.17 s** | −1.2 s |
| `md5sum /bin/busybox` ×2 | 0.72 / 0.72 s | 0.70 / 0.76 s | 不显著（一次快一次慢） |
| `dd` 1 MiB | 0.56 s | 0.51 s | −0.05 s |
| `ls -lR /usr` | 0.69 s | 0.59 s | −0.10 s |
| 命令结束时 uptime | 27.62 s | 26.16 s | −1.5 s |
| mmutest | ALL PASS | ALL PASS | |

串口原文 SHA256 前 8 位：`selftest` f595def1、`dtest` 3082c2fe、`boot1` cb600253、`boot2` 45ff0103（各目录 `result.json`）。
结论（实板诊断）：启动与命令段收益稳定（两次启动一致，`Run /init` −0.95 s，大于 `PERF_NEXT.md` §4.3 的 ≈1 s 上限估算的量级），md5sum 不显著；
功能正常（Shell、mmutest、两项自检）。I-Cache SDP ×18/×10 映射在本板上未见故障。**收益成立，值得修时序**：PDS 慢角 +0.020 ns 的路径在 D 侧（`ex_q[467]` → Cache 前端），
需单独的时序修复候选后再晋级。

## 时序修复（2026-10-29，分支 `linux/mmu-i32k-timing`，工作树 `wt/linux-mmu-i32k-timing`，从 `59462cf3` 分出；未烧录、未晋级）

### 核实（〔PDS〕I32K `linux-20261029T065158Z-i32k` 布线库副本 `build/runs/sta/i32k-copy`，`-nworst 50 -slack_less_than 0.15`）
- 13 条 < +0.10 的路径同族：`ex_q`/`u_m/owner_q` → D 请求地址 → store buffer `pass_valid`（扇出 101）→ Cache 前端 `state_q` CE / `u_dcache/cached_q`；
  13/13 带追踪环负载（经 `u_trace/s_daddr` 所在片的 LUT），10/13 经过 EX 级 load 交接 `handoff_end`。最差路径数据 9.40 ns 中布线 6.43 ns（68%）、逻辑 2.97 ns。
- 同 RTL 带/不带追踪环：csrfix1 +0.240 → +0.139；linebuf1 +0.357 / p3 +0.123。B/B1/I32K 的 PDS 都是 `TRACE=1 (0,0,0,0)`，而全部仿真顶层是 `TRACE=0`。

### 第 1 轮：`TRACE=0`（不改 RTL；固件 = 本树生产版 rvmon `firmware-20261029T080156397388Z-dcac6e81`）
`build/pds/linux-20261029T080210Z-i32k-notrace`，位流 `3e787e11…`。

| 项 | I32K（TRACE=1） | 第 1 轮 | 判据 |
|---|---|---|---|
| CPU 慢角 setup WNS | +0.020 | **+0.038** | ≥ +0.10：不满足 |
| 慢角 hold / 快角 setup / 快角 hold | +0.063 / +3.060 / +0.045 | +0.059 / +2.745 / +0.044 | 满足；0 条 VIOLATED |
| D 侧族最差 | +0.020 | +0.122（`u_dcache`）、+0.145（`state_q`） | 已过门槛 |
| 新最差族 | — | 乘法器 `ex_q[822]` → `u_m/N81_m4` Z，22 条 < +0.10 | |
| LUT / FF / DRM / APM | 26,862 / 24,178 / 60 / — | 25,438 / 21,711 / 17 / 4 | 追踪环的 DRM 与逻辑移除 |
| RAM | PASS | PASS：INIT 0 不一致；D `data0/1` 512×32 LUT-RAM；I 数据 8 块 DRM36K；无 `_bwe` | |

乘法器路径（33×33 乘法拆成 4 个 APM 的级联，`muldiv` 单拍乘积）在三次构建中的最差余量：B1 +0.337、I32K（TRACE=1）> +0.15、第 1 轮 +0.038；
第 1 轮 N81_m4 在 `APM_239_672`、m1–m3 在 `APM_239_768/798`（相距约 100–126 行，两段布线 0.881、1.318 ns）；B1 中 m1/m2 在 `APM_239_642`、m3/m4 在 `APM_239_672`。
结论：剩余失败是 APM 布局分散，不是逻辑深度。

### 第 2 轮：把乘法器 APM 固定在 B1 位置（`generate_constraint -device {APM}` 从 B1 布线库导出）
- `f49be4d4`（fdc `PAP_LOC`）：综合前约束检查 8 s 即失败（`ConstraintEditor-0046`，`N81_m*` 在 RTL 视图中不存在），无综合/布局结果；fdc 已在 `8cb9d5e3` 中逐字节还原
  （`8cb9d5e3` 提交说明里的 "7cXXXXX" 即 `f49be4d4`）。
- `8cb9d5e3`（pcf `def_inst_site` + `run_pds_linux.py --pcf`）：`build/pds/linux-20261029T082257Z-i32k-notrace-apmpcf`，位流 `70e78648…`；
  **约束未生效**：dev_map `Override Pcf "True"`，`W: Public-4010: Pcf file … soc_linux_i32k_apm.pcf has been covered`；APM 位置与第 1 轮相同，WNS 仍 +0.038，其余指标与第 1 轮一致，RAM PASS。

### 结论与备选（未执行，需批准）
两轮均未达 +0.10，按任务约束停止。不改架构语义的最优备选（按依据强度）：
1. **让 APM 位置约束真正生效**：dev_map 关闭 `Override Pcf`（或改用 PDS 在综合后视图可接受的约束方式），其余同第 1 轮。依据：剩余失败只有乘法器族、B1 同位置 +0.337。风险：流程选项变动需核实；一次 PDS。
2. 乘法器符号扩展位提前到 EX 寄存（去掉 `ex_q`→`N47` 一级 LUT 与 0.8 ns 布线）：RTL 改动（核内流水寄存器内容），不改延迟语义；收益 UNKNOWN。
3. `LoadHandoff` 在 Linux SoC 关闭（只对本地 RAM 且不翻译的访问生效，Linux 不触发）：只改善 D 侧族（10/13），不解决乘法器族。
`TRACE=0` 是第 1 轮的有效前提（候选失去追踪测量能力；测量需另建 TRACE 位流）。

### 第 3 轮：APM 位置约束真正生效（2026-10-29，`81e881f6` + 修正 `bec25fad`）

根因（`UG990002` 【Override .pcf】、`UG990004` `dev_map -override_pcf`）：dev_map 默认 `Override .pcf = TRUE`，按 fdc 重新生成并**改写工程 pcf 文件本身**
（第 2 轮加入的 `soc_linux_i32k_apm.pcf` 被改写成 91 行 fdc 生成内容，`W: Public-4010 … has been covered`）。
做法：`constraints/linux/soc_linux_i32k_apm.pcf` = dev_map 由（未改的）fdc 生成的完整 pcf（90 行，含 `def_port`/`def_inst_site`）+ 3 行 APM `def_inst_site`；
`run_pds_linux.py --pcf` 加 `set_option -options {override_pcf {false}} [get_actions dev_map …]`，并校验 pcf 中记录的 fdc SHA256（`1beea001…`）与当前 fdc 一致。
预验证（第 1 轮布线库副本 `build/runs/sta/r1-copy`，`dev_map -force_to_run -override_pcf FALSE` + `place`，0 个 place 错误）：布局后 `generate_constraint -device {APM}` 导出的位置即约束位置。

完整 PDS `build/pds/linux-20261029T085315Z-i32k-notrace-apmlock`（位流 `e460bf30…`，`Override Pcf "False"`）：

| 项 | 第 1 轮 | 第 3 轮 | 判据 |
|---|---|---|---|
| APM 实际位置（时序报告） | m1/m2 `APM_239_768`、m3 `APM_239_798`、m4 `APM_239_672` | m2/m1 `APM_239_642` 子 0/1、m3/m4 `APM_239_672` 子 0/1（与 B1 相同） | 约束生效 |
| CPU 慢角 setup WNS | +0.038 | **+0.089** | ≥ +0.10：**仍差 0.011 ns** |
| 慢角 hold / 快角 setup / 快角 hold | +0.059 / +2.745 / +0.044 | +0.063 / +3.209 / +0.045 | 满足；0 条 VIOLATED |
| 前三条慢角路径 | 乘法器族 | `ex_q[807]` → `u_dcache/cached_q` +0.089；→ `csr_valid_q` +0.160；→ `from_sync_q` +0.168（乘法器族已不在前三） | |
| LUT / FF / DRM / APM、RAM | 25,438 / 21,711 / 17 / 4，PASS | 相同；RAM PASS（INIT 0 不一致、D 512×32 LUT-RAM、I 8 块 DRM36K、无 `_bwe`） | |

唯一 < +0.10 的路径经过 EX 级 load 交接：`load_handoff_ok` → D 请求地址 → Cache 前端区间判断（`N42`）→ store buffer（`N36`/`N50`）→ `u_native` 地址比较进位链（`N55`，6 级 COUT）→ `cached_q`。

### 结论（按任务约束停止，未改 RTL）
- 布局约束可行且已生效：乘法器族问题解决；剩余 0.011 ns 缺口在 D 侧 handoff 路径，不在乘法器。
- 因此"乘法器符号扩展前移"不再针对当前最差路径，**不建议**做（收益落在已非关键的路径上）。
- 最小备选（需批准，二选一）：
  1. `cpu_subsys` 中 `LoadHandoff` 在 Linux SoC（`LinuxMap=1`）下取 0：交接只在地址落在本地 RAM `[0x8000_0000, 0x8000_7FE0)` 且 `!d_xlate` 时生效，
     Linux（S/U，翻译开启）与 OpenSBI（DDR）从不触发，Linux 性能不变；rvmon 本地 RAM load 少一次提前交接（只影响加载前的监控程序）。改动 1 个参数；需重跑 CPU+DDR/Spike 与 rvmon D2。
  2. 不改 RTL，接受 +0.089（低于门槛 0.011 ns，所有角为正且已计入 0.150 ns 时钟不确定度）——需用户改门槛决定，不建议默认采纳。

### 第 4 轮：方案 A，load handoff 上界判断去掉末地址加法器（2026-10-29，`f41ad215`）

改动（只改 `rtl/core/cpu.sv` 一处 + 仿真期参数检查）：`handoff_end<={1'b0,NormalRamLimit}`（`handoff_end = address + (1<<f3[1:0])`，33 位）
→ `handoff_address<NormalRamLimit`；删除 `handoff_end`（只此一处引用）；`translate_off` 区加 `LoadHandoff && NormalRamLimit[1:0]!=0` → `$fatal`。

等价依据：decoder 只放行 load funct3 ∈ {0,1,2,4,5}，size s = 1<<f3[1:0] ∈ {1,2,4}；f3[1:0]=3 时 `handoff_aligned`=0，新旧都为假。
`handoff_aligned` 保证 A ≡ 0 (mod s)；所有实例 `NormalRamLimit` = `0x80007fe0`（cpu_subsys / board_top_pg100 / interactive）或 `0x80001fe0`（tb_cpu_cache、tb_amo_order），L ≡ 0 (mod 4)。
故 A+s ≤ L ⇔ A < L（⇐：L−A 为 s 的正倍数 ⇒ ≥ s）；原式 33 位、新式 32 位比较，均无溢出。`handoff_aligned`、`>=Base`、`Base<Limit`、`!d_xlate` 等其余条件不变，适用范围不变。

〔仿真〕结果（`build/runs/i32k-timing/`）：

| 检查 | 结果 |
|---|---|
| 新旧表达式穷举对照 `tb/core/tb_handoff_range.sv`（两种 Limit × funct3 0–7 × Limit/Base/0 附近 ±4096 + 每种 20 万随机） | 3,593,264 次，在范围内 57,374 次，**不一致 0**（`handoff_range/result.txt`） |
| 新旧 RTL A/B（旧 = `git archive c9cdd5a6` 的 rtl/tb，`--source-root`）：`run_cpu_cache.py` smoke/early_memory(--ex-memory，含 --stalls seed 7)/owner_dependencies/t079_load_branch/branch_pairs（--iss）、faults（--traps 10 --stalls seed 5803）；`run_cpu.py` smoke/early_memory/t079_load_branch（--iss） | 10/10 PASS，**全部 `V2_*` 行（逐条退休、访存、计数）与结束时间逐项相同**（`ab_cache.txt`） |
| `run_cache_isa.py`（tb_cpu_cache，LoadHandoff=1） | 49/49 PASS（`build/runs/rtl/T029/20261029T103743006428Z-2c0adf32`） |
| `run_amo_order.py`、`--stalls --seed 7` | 2/2 PASS |
| `run_cpu_ddr.py --burst --d4k --i32k`（与上次 I32K 全集同 9 个用例） | 22/22 PASS，Spike 全 PASS；**每项摘要（周期、总线计数）与 `linux-mmu-icache32k/build/runs/i32k/i32k_all.json` 逐项相同** |
| SoC rvmon D2（同第 1 节命令，`mon.txt`） | D2 PASS，fill 58 / store 35 / uload 45，与上次相同 |

本树 RTL/TB 相对上次 I32K 回归只有 `cpu.sv` 不同；`tb_cpu` 不开 LoadHandoff，run_cpu 用例只作编译与邻近回归。

〔PDS〕`build/pds/linux-20261029T104840Z-i32k-notrace-apmlock-handoff`（位流 SHA256 `54502770…`，`Override Pcf "False"`）。
输入：与第 3 轮 `result.json` 逐项比对，只有 `rtl/core/cpu.sv` 不同；参数、固件 `firmware-20261029T080156397388Z-dcac6e81`、fdc、rcf、pcf（`6c664093…`）相同。

| 项 | 第 3 轮 | 第 4 轮 | 判据 |
|---|---|---|---|
| APM 实际位置 | m1/m2 `APM_239_642`、m3/m4 `APM_239_672` | 相同 | 约束生效 |
| CPU 慢角 setup WNS | +0.089 | **+0.330**（最差：`ex_q[816]` → `u_dcache/data0_doreg`；handoff 路径已不在前三） | ≥ +0.10 ✔ |
| CPU 慢角 hold / 快角 setup / 快角 hold | +0.063 / +3.209 / +0.045 | +0.061 / +3.059 / +0.044 | ✔ |
| **DDR `ddrphy_sysclk → phy_dq_sysclk_0` 慢角 setup** | +0.816 | **−0.031（1 个端点 VIOLATED）** | ✘ 新增违例 |
| 其余时钟对 setup/hold（慢/快角） | 全正 | 全正（DDR `ddrphy_sysclk` +1.762/+0.056 等） | ✔ |
| RAM | PASS | PASS：INIT 8 块 0 不一致；D `data0/1` 512×32 LUT-RAM、无 DRM、无 `_bwe`；I `data0_0..3/data1_0..3` 8 块 DRM36K + `tags0_b/tags1_b` DRM18K，与第 3 轮相同 | ✔ |
| LUT / FF / DRM / APM | 25,438 / 21,711 / 17 / 4 | 25,369 / 21,711 / 17 / 4 | |

违例路径（DDR IP 内部，未改动）：`ddrphy_dqs_rddata_align/this_group_ca_dly`（dqs_group[3]，CLMS_351_589）→ `all_group_ca_dly`（扇出 63）→
`ddrphy_control_path_adj/adj_addr[81]` → `i_mem_addr_0[10].u_outbuft_addr0/TX_DATA[1]`；逻辑 2 级，**布线 8.476 ns（93.7%）**，三段线 2.333 / 3.897 / 2.246 ns；
约束为 fdc 中厂商式 `set_multicycle_path 2` + `set_clock_uncertainty 0.4`。同一时钟对的历史余量随布局在 +0.270（B1，实板通过）～ +2.001（B）之间波动，
本轮 CPU 侧 LUT 减少 69 个，布局随之重排。该路径是否属于训练期准静态信号（可作伪路径）：UNKNOWN（IP 加密，未查到厂商说明）。

### 结论（按任务约束停止）
- 方案 A 达到 CPU 目标：WNS +0.089 → +0.330，功能回归全 PASS 且与改前逐周期一致。
- **未达到晋级标准**：出现 1 条新增 DDR PHY 跨时钟 setup 违例（−0.031 ns），与本次 RTL 无逻辑关系，属布局波动。未上板、未打 tag、未做方案 B。
- 可选下一步（需批准）：① 换布局种子/布局选项再跑一次 PDS（不改 RTL）；② 对 DDR PHY 地址输出相关逻辑加区域约束；③ 先向厂商/手册确认该路径能否作伪路径——不建议在未确认前放宽约束。

### 第 5 轮：布局种子（2026-10-29，不改 RTL / 约束 / APM 位置）

选项核实（UG990004 §4.95 `pnr`；UG990002 §3.5.6.2、§6.4）：`-gplace_seed` 首个种子、`-gplace_times` 种子数、`-seed_step` 步长、`-saved_outcome` 保留数，
这 12 个多种子选项**只在多种子模式下生效**；`-filter` 的字符串语法手册未给出（UNKNOWN，未使用）；filter/sort 的 setup/hold 取 slow/fast 两角较小值、且是全设计值，
不能表达"CPU ≥ +0.10"，所以不用 `-pick_first_timing_convergence_seed`，每个种子都保留并逐项检查。
脚本 `scripts/linux/run_pds_seeds.py`（`fbff3650` + 本提交）：复制第 4 轮构建（原目录只读），逐个核对 `result.json` 记录的 132 个输入 SHA256 未变，
复用其综合与 dev_map（网表 `soc_linux_top_syn.vm`、`soc_linux_top.dmr` 与第 4 轮逐字节相同），只重跑 `pnr`。

尝试记录（均保留）：`linux-20261029T112800Z-…`（`launch_tasks -to_action place` 被拒：多种子下 place 并入 `pnr`）；
`linux-20261029T112835Z-…`（只在 task 上 `set_option`，`pnr -force_to_run` **未用到种子选项**：各阶段校验和与第 4 轮逐一相同，顺带证明同输入结果确定）；
`linux-20261029T113816Z-i32k-handoff-seeds`（选项写在 `pnr` 命令行，种子 1/2/3 生效，`multiseed_result.csv`）。

〔PDS〕`build/pds/linux-20261029T113816Z-i32k-handoff-seeds/prj_tasks/pnr_1/place_route/seed_N/`（报告 `report_timing/`，位流 `generate_bitstream/`）：

| 项 | 种子 0（第 4 轮） | 种子 1 | 种子 2 | 种子 3 |
|---|---|---|---|---|
| 位流 SHA256 | `54502770…` | `15d14761…` | `21aa303b…` | `12146b74…`（= 顶层 `place_route/generate_bitstream`，PDS 选的最优） |
| CPU 慢角 setup WNS | +0.330 | +0.128 | +0.143 | **+0.201** |
| DDR `ddrphy_sysclk→phy_dq_sysclk_0` / `→_1` 慢角 setup | **−0.031** / — | +1.349 / +1.896 | +1.983 / +0.973 | +1.006 / +0.814 |
| DDR `ddrphy_sysclk` 内部 慢角 setup / hold | +1.762 / +0.056 | +2.511 / +0.059 | +2.449 / +0.060 | +2.839 / +0.049 |
| CPU 慢角 hold / 快角 setup / 快角 hold | +0.061 / +3.059 / +0.044 | +0.060 / +3.182 / +0.045 | +0.064 / +3.205 / +0.044 | +0.061 / +2.994 / +0.045 |
| 全部时钟对 setup/hold/recovery/removal（慢/快） | 1 处违例 | 全正，`All Constraints Met`，0 VIOLATED | 同左 | 同左 |
| APM | B1 位置 | m1/m2 `APM_239_642`、m3/m4 `APM_239_672`（三种子相同） | | |

RAM（`ram_check.json`，网表与第 4 轮相同）：PASS，INIT 8 块 0 不一致；D `data0/1` 512×32 LUT-RAM、无 DRM、无 `_bwe`；I 8 块 DRM36K + 2 块 DRM18K。
资源（dev_map，三种子共用同一映射网表）：LUT 25,369 / FF 21,711 / DRM 17 / APM 4；布线后单种子资源报告未找到（UNKNOWN，布局不改变单元数）。

### 结论
- 三个种子都满足晋级时序标准（CPU ≥ +0.10、其余 setup/hold 全正）；DDR PHY 违例由布局种子消除，证实第 4 轮为布局波动。
- 推荐候选：**种子 3**（CPU +0.201，余量最大；DDR 跨时钟 +0.814 起；位流 `12146b7476f3682d6f350d8616960d5aefdfd11464707877b367946356fcbabc`）。
  注意 CPU 余量随种子在 +0.128～+0.330 之间波动。功能回归沿用第 4 轮（RTL 未变）；上板前按 PDS 判据跑 DDR 自检与 B1 对比。未烧录、未打 tag。

## 种子 3 上板包（2026-10-29，用户选定种子 3，待烧录）

包 `build/runs/linux/board-i32k-seed3/`（`SHA256SUMS`）：位流 = `seed_3/generate_bitstream/soc_linux_top.sbit`（`12146b74…`）；
软件（`Image-hz100`、`fw_jump.bin`、`riscvcpu-mmu-256m-hz100.dtb`、`dtest-d4k.bin`、`cmd-boot.txt`、`cmd-load.txt`）与 I32K 诊断包 / B1 包逐个 SHA256 相同；
`rvload.ps1` 与 I32K 诊断时相同（`a16ea32d…`）。顺序同 I32K 诊断：D2 自检 → DDR 自检（`-Kernel dtest-d4k.bin`，等待 `DTEST END`）→ KEY0 → boot1（`cmd-boot.txt`）→ KEY0 → boot2（`cmd-load.txt`）。
与以往实板包的差别：位流内的 rvmon 是本树生产版 `dcac6e81`（`rvmon.c` 与 B1/I32K 用的 `-DTRACE` 版同一提交 `c9a9508a` blob，只是不带 `-DTRACE`：
栈顶 `0x80001f00`、无 trace dump），且 `TRACE=0`——该 rvmon 二进制此前未上过板，D2 自检首先验证它。

## 种子 3 实板测试（〔实板〕2026-10-29，用户烧录 `12146b74…`，原始串口记录）

包 `build/runs/linux/board-i32k-seed3/`，各目录 `result.json`/`uart.raw`/`uart.txt`；串口原文 SHA256 前 8 位：`selftest` d80c1d18、`dtest` a843e14f、`boot1` e97c8719、`boot2` 1ce40552。

| 指标 | B1（I 16K） | I32K 诊断（`5d1957b0`，TRACE=1，WNS +0.020） | **I32K 种子 3（`12146b74`）** |
|---|---|---|---|
| rvmon D2 | PASS 76/35/62 | PASS 76/35/62 | **PASS 73/35/59**（生产版 rvmon `dcac6e81` 首次上板） |
| DDR D-Cache 自检 | PASS，hit256 468 | PASS，hit256 687 | **PASS，errors 0，hit256 468** |
| `Run /init`（boot1 / boot2） | 8.95 / 8.95 s | 8.00 / 8.00 s | **8.00 / 8.00 s** |
| 首条命令 uptime（boot1 / boot2） | 16.42 / 16.38 s | 15.16 / 15.17 s | **15.13 / 15.14 s** |
| `md5sum /bin/busybox` ×2 | 0.72 / 0.72 s | 0.70 / 0.76 s | 0.75 / 0.70 s |
| `dd` 1 MiB / `ls -lR /usr` | 0.56 / 0.69 s | 0.51 / 0.59 s | 0.51 / 0.59 s |
| 命令结束时 uptime | 27.62 s | 26.16 s | 26.16 s |
| mmutest | ALL PASS | ALL PASS | **ALL PASS（0 failures）** |

日志：无 Oops/panic；`of_serial … IRQ index 0 not found` 与 init 网络脚本 `FAIL`（内核无网络）在 I32K 诊断日志中同样存在。
D2 的 fill/uload 比 TRACE 版少 3 周期、自检 hit256 回到 468：与 rvmon/TRACE 二进制差异有关（原因 UNKNOWN，未单独验证）。
结论（实板）：时序合格的 I32K 候选功能正常，启动收益与诊断位流一致（`Run /init` −0.95 s、首条命令 −1.3 s 对 B1）。晋级 tag 需用户决定。

晋级回退 tag：`board/i32k-seed3-20261029` → `6c1313c5`（PDS 133 个已入库输入与该提交工作区逐个一致；位流 `12146b74…` 为构建产物，不在库中）。
