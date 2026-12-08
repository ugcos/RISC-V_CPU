# Cache 行填充 AXI 突发读：设计约定（T1，2026-10-29，第 4 版）

分支 `linux/mmu-burst`，从 `linux/mmu-perf-p4` @ `4174957b` 分出。本文只写设计，**不改 RTL**。下文 `文件:行号` 均指 `4174957b`。

**依据标注**：每条事实都标出依据。〔源码〕= 本分支 RTL/TB/脚本；〔约定〕= 现有设计文档或契约；〔实测〕= 有原始记录的运行结果；
〔文档〕= 只在文档中出现、没有找到原始记录的数据；〔设计〕= 本文新提出的规则，在 T2–T4 实现之前不是事实；
**UNKNOWN** = 没有依据，不能当结论引用。

第 4 版改动（第 3 版待决问题按 N1=a、N2=a、N3=a 定稿，见 §12）：
- §4.2：合法事务按 ARLEN/ARSIZE/ARBURST/地址四个字段逐项定义；补上单拍（LEN=0）的非法 ARBURST 和 Lite 目标的处理；
- §0.2 K6、§4.10：核对复位路径。发现桥的跨时钟域保持寄存器 `h_*` 会被 CPU 单独复位清零，而 DDR 侧此时可能正在使用它们，这违反 ICD §7.2 的保持规则（〔源码〕）。新增最小修复 RF1 和断言；没有 quiesce 的缺口记为未解决风险；
- §1、§8："默认关闭时硬件相同"改为可检验的功能、事务序列和回归等价要求，并写明哪些不作承诺；
- §6、§10：T5 先比较 A（`LINEBUF=1, BURST=0`）与 B（`LINEBUF=1, BURST=1`），C（`LINEBUF=0, BURST=1`）另行比较；
- §4.3.1：桥在错误应答时把 `bq_data` 清零；§4.3.5：补充 D 侧授权必须等最后一拍才释放的源码依据。

第 3 版改动：读完现有约定并新增 §0.2；新增非法形状矩阵；补全四个状态表；§9 改用现有测试平台；§10 按串口原文修正；删去没有依据的估算。

---

## 0. 现状

### 0.1 源码事实

| 环节 | 现状 | 依据 |
|---|---|---|
| D-Cache | `native_cache`，32 位、32 B 行、2 路、2 KiB（`cache_frontend` 默认 `DBytes=2048`，`cpu_subsys` 不覆盖；P3 网表中 `data0/data1` 为 256×32）。缺失时 `FillSend`→`FillWait` 循环 8 次，每次一笔单字后端请求，顺序 0→7，`beat_q` 在 Lookup 中清零，所以第一次请求地址行对齐；8 拍都回来后才进入 `Response` | 〔源码〕`native_cache.sv:117-118,256,275-302`；`cache_frontend.sv:8`；`cpu_subsys.sv:85`；〔实测〕P3 `ram_check.json` |
| I-Cache | `pipelined_icache`，64 位、32 B 行、16 KiB，每行 4 拍；每拍一笔后端请求，顺序 0→3；第 4 拍回来后才压入响应 | 〔源码〕`pipelined_icache.sv:142-146,248,261-288`；`cpu_subsys.sv:85` |
| I 侧 DDR 取指 | `cpu_mem_router` 把每个 64 位请求拆成两笔 32 位单拍读（A，A+4），每半字一位错误；两笔之间不放开仲裁，4 拍之间放开 | 〔源码〕`cpu_mem_router.sv:4-10,124-138`；〔约定〕`I_DDR_INTERFACE.md` §2.3、§8 |
| AXI 主口 | `soc_cpu_axi_master`：`AxLEN=0`、`AxSIZE=2`、`INCR`，ID=`{src,owner}`；一次一笔；读错误 = `RRESP!=OKAY \|\| !RLAST` | 〔源码〕`soc_cpu_axi_master.sv:36-53,77-82` |
| fabric | AR 接受时译码，锁定目标直到上游响应握手；DDR 目标 `d_arlen=0`；`s_arlen!=0` 或未映射时本地只回 **1 拍** SLVERR/DECERR（`RLAST=1`），不满足 AXI 的 LEN+1 拍规则 | 〔源码〕`soc_axi_fabric.sv:61-62,73,100-101,129-143` |
| DDR 桥 | CPU 侧单拍；四相握手跨时钟；DDR 侧每次读一整行 256 位（`ARSIZE=5`、`LEN=0`、行对齐），只回所需的字；`LineBuf=1` 时整行存在 CPU 域。`LEN!=0` 或 `SIZE>2` 回 1 拍 SLVERR，越界回 DECERR | 〔源码〕`soc_ddr_bridge.sv:68,97-103,119-125,138-143,170-176` |
| 写 `AWLEN!=0` | fabric 和桥都把 W 拍一直收到 `WLAST`，然后回一个 SLVERR 的 B（这对 AXI 是正确的） | 〔源码〕`soc_axi_fabric.sv:136-151`；`soc_ddr_bridge.sv:104-118` |
| DDR 仲裁 | 在 DDR 核心时钟域；Linux SoC 中 S0 接空闲，S1 是桥。桥发往 DDR 的事务形状不变，所以仲裁器不改 | 〔源码〕`soc_linux_top.sv:4-6,57,70`；〔约定〕ICD §8 |
| 时钟约束 | CPU 时钟与 DDR 时钟是异步时钟组；`n_hold`/`n_line` 靠"握手期间保持不变"保证正确，没有单独的时序约束 | 〔源码〕`constraints/linux/soc_linux.fdc:946-948`；〔约定〕ICD §7.2 |
| 窗口 | 可执行窗口 = D 可缓存窗口 = 页表遍历窗口 = 桥的 `LineBufLimit` = `[0xC000_0000, 0xD000_0000)` | 〔源码〕`soc_linux_domain.sv:51,104-107,205` |
| CPU 复位 | `rst` 在 `!mem_ready_sync \|\| key_down_q` 时拉高（KEY0 或 DDR 未就绪），不经过 quiesce（`quiesce_i=1'b0`）；桥 CPU 侧 `rst_c=rst`，DDR 侧用自己的 `core_rst_n` | 〔源码〕`soc_linux_domain.sv:79-85,108,205` |
| 行缓冲命中的周期组成 | 5–6 周期 = 主口 1 + fabric AR 1 + 桥 1 + fabric R 1 + 主口 1–2 | 〔实测〕仿真，提交 `b853581b` 的说明（`P4_PROBE`） |

结论：CPU 侧总线目前只有 LEN=0；一行 = D 侧 8 笔单拍读，或 I 侧 4×2 笔。DDR 侧本来就一次读回一整行，所以突发只需要改 CPU 时钟域内 Cache→router→主口→fabric→桥这一段，DDR 侧、仲裁器、DDR IP 都不动。

### 0.2 与现有约定的关系（本版新增，请评审）

| # | 现有约定 | 本设计的处理 |
|---|---|---|
| K1 | ICD §1：本文中的 AXI4 端口都只用 `AxLEN=0`；§2.3 主口 LEN=0、R 必须 `RLAST=1`；§3 fabric 对 `LEN!=0` 本地回 SLVERR；§7.1 桥对 `LEN!=0` 回 SLVERR。ICD 自称"RTL 与 TB 的唯一协议依据" | 〔设计〕`BurstRead=1` 时这些条款不再成立，所以 T2 必须同时修订 `specs/006-axi-soc-b1/D2-icd.md`：增加"突发读配置"一节（§4.2 的矩阵、§4.3 的状态表），原条款注明只适用于 `BurstRead=0`。已列入 §11 |
| K2 | `I_DDR_INTERFACE.md` §13 偏差 1：LEN=0 读收到 `RLAST=0` 属于从设备违反协议，系统**按 fail-stop 处理，不承诺恢复**；仿真用 `AXIM_RID_OR_RLAST` 停机；硬件里这次读作为错误交给请求方，"只有源码依据，不作为设计承诺" | 〔设计〕突发沿用同一原则：RLAST 异常仍是 fail-stop，链路级和系统级仿真中断言保持打开。§4.3.2 的本地补拍（评审 Q5）只是把"硬件里作为错误交给请求方"推广到 8 拍，使 Cache 不会停在 `FillWait`；它只在主口定向测试中（关掉 RLAST 断言）验证，**不构成系统级恢复承诺**（N1=a，已定） |
| K3 | `I_DDR_INTERFACE.md` §2.3、§8：I 侧 4 拍之间放开仲裁；A-FAIR："等待期间最多插入对方 1 笔" | 〔设计〕突发后一笔 = 一整行，A-FAIR 按笔计数的判据不变，但一笔的时长变长。另一侧的最长等待时间是一次完整突发，具体周期 UNKNOWN，T2 用 `P4_PROBE` 测出 |
| K4 | `I_DDR_INTERFACE.md` §9 A-PAIR：I 的两次读地址必须是 A 和 A+4；`cpu_mem_router.sv:149-150` 的 A-ONE 断言按"一次 I 握手对应一次 I 响应"计数 | 〔设计〕突发时一次 I 请求对应 4 个 64 位响应，这两条断言要在 `BurstRead=1` 时改写（§4.3.5）；`BurstRead=0` 时保持原样 |
| K5 | `I_DDR_INTERFACE.md` §6.3：Drain→Maintain 的覆盖表 | 〔设计〕新增一行："主口补拍阶段（`pad_q=1`）→ `axim_busy_q=1`"，其余行不变（§4.8） |
| K6 | ICD §2.3 和 `cache.md` §6.3：CPU 复位只能在 quiesce 之后进行；ICD §7.2：CPU 单独复位时已发出的 DDR 事务照常完成，CPU 侧等 ack 回落才接新请求 | Linux SoC 实际上不做 quiesce 就复位（§0.1"CPU 复位"一行）。第 4 版核对了实际复位路径（§4.10）：CPU 时钟域内所有 AXI 参与者（主口、router、fabric、CLINT、UART、soc_ctrl、桥的 CPU 侧）共用同一个 `rst`，所以复位后域内不会残留半笔事务；唯一跨域的是桥。桥用 `busy_c` 满足 ICD §7.2 的"等 ack 回落才接新请求"，但它在复位时把 `h_we/h_off/h_wdata/h_wstrb` 清零，而 DDR 侧在 `NRead/NWrite` 期间一直用这些寄存器驱动 `m_araddr/m_awaddr/m_wdata/m_wstrb`（`soc_ddr_bridge.sv:91,136-150`）。这违反了文件头和 ICD §7.2 的"保持寄存器只在对方不采样时改变"。〔设计〕T2 加入最小修复 RF1（§4.10），使实际复位路径满足 §7.2。"复位前先 quiesce"仍未实现，记为未解决风险，不宣称已验证 |
| K7 | `cache-v1.md`、`cache.md` §5.1：只有全部拍都成功才置 valid；所需拍的错误位原样返回；相邻拍错误不制造异常 | 〔设计〕不变（§5） |
| K8 | `MMU_PERF.md` P2：Linux SoC 中 CPU 是唯一的 DDR 主设备 | 〔设计〕突发不依赖这一点（突发数据只在一笔事务内有效）；行缓冲仍然依赖（§6） |

---

## 1. 范围

- 〔设计〕只做读突发，只用于 DDR 可缓存/可执行窗口内的 Cache 行填充（D 填充、I 填充、页表遍历引起的 D 填充）。
- 写、非缓存读、本地 RAM 的填充、CSR 窗口都不变。
- 每个环节"一次只有一笔在途"不变（主口 `busy_q`、fabric 目标锁、桥 `cst`）。一笔突发 = 8 拍。
- 不做关键字优先（评审 Q1）。
- 所有突发相关改动受参数控制，默认 0。默认 0 时的要求是**功能、事务序列和回归结果与 B0 等价**，用 §8 的证据检验；不宣称网表、资源或时序相同。
- 唯一不受参数控制的改动是复位修复 RF1（§4.10）。它只在 CPU 单独复位、而 DDR 侧事务未完成时改变行为，单独提交、单独测试。

---

## 2. Cache 如何发出整行请求

### 2.1 接口

| 模块 | 新参数 | 新端口 | 含义〔设计〕 |
|---|---|---|---|
| `native_cache` | `BurstRead`（默认 0） | 入 `req_burst_i`；出 `mem_burst_o` | `req_burst_i` 在请求被接受时锁存进 `burst_q`，锁存位置与 `req_cached_i` 相同（`native_cache.sv:196,218,310`）；`mem_burst_o = BurstRead && state_q==FillSend && burst_q` |
| `pipelined_icache` | `BurstRead`（默认 0） | 同上 | 同上（锁存位置 `pipelined_icache.sv:305`） |
| `cache_frontend_native` / `cache_frontend` | `BurstRead`（默认 0） | 出 `md_burst_o`、`mi_burst_o` | D：`req_burst_i = BurstRead && ddr_dline`；I：`req_burst_i = BurstRead && iexec_line`（这两个信号已有，`cache_frontend_native.sv:100-101`）。本地 RAM 的行不走突发 |

由 Cache 显式标出整行请求，而不是让 router 从"第 0 拍请求"推断：后者依赖"缺失总是 0→3 连续发出"这个不变式，而且仍然需要 4 次请求握手。

### 2.2 状态机改动（两个 Cache 相同）〔设计〕

- `FillSend`：不变。`beat_q=0`，`mem_addr_o={addr_q[31:5],0,0}`，即行基址。`burst_q=1` 时只发这一次，并带 `mem_burst_o=1`。
- `FillWait` 收到非最后一拍：`burst_q ? 留在 FillWait : 回到 FillSend`。原来固定回 `FillSend`（`native_cache.sv:298-301`、`pipelined_icache.sv:284-287`）。
- 其余不变：每拍按 `beat_q` 写数据阵列；`beat_q==requested_beat` 时锁存所需数据和错误；最后一拍才决定是否装入；`mem_ready_o` 在 `FillWait` 恒为 1（`native_cache.sv:123`、`pipelined_icache.sv:116`）。
- `BurstRead=0` 时 `burst_q` 恒为 0，被综合掉。

### 2.3 连线〔设计〕

- D：`md_burst_o` → router `d_burst_i` → 主口 `n_burst_i`。`ddr_dline` 的地址满足 `bda[31:30]==2'b11`，所以一定是 `axi_select`（`cpu_subsys.sv:102`）。仿真断言：`md_burst && !axi_select` → `$fatal`。
- I：`mi_burst_o` → router `ui_burst_i`。`iexec_line` 意味着 `to_ddr`。仿真断言：`ui_burst && !to_ddr` → `$fatal`。
- `cpu_subsys` 的 `room` 和响应多路选择不变：同一时刻只有一个来源有响应（`cpu_subsys.sv:107-112,145`）。

---

## 3. 拍与数据阵列的对应关系〔设计〕

突发：`ARADDR=行基址`（`[4:0]=0`）、`ARLEN=7`、`ARSIZE=2`、`ARBURST=INCR`。32 B 对齐的一行不会跨 4 KiB 边界。AXI 第 j 拍 = 字节 `[4j, 4j+3]`。

| AXI 拍 j | D 行内 `beat_q` | I 行内 `beat_q` | I 64 位中的位置 | I 错误位 |
|---|---|---|---|---|
| 0 / 1 | 0 / 1 | 0 | `[31:0]` / `[63:32]` | `error[0]` / `error[1]` |
| 2 / 3 | 2 / 3 | 1 | 同上 | 同上 |
| 4 / 5 | 4 / 5 | 2 | 同上 | 同上 |
| 6 / 7 | 6 / 7 | 3 | 同上 | 同上 |

- D：第 j 拍写入数据阵列第 `{set, j}` 行。
- I：偶数拍放进 `word0`，奇数拍放进 `word1`，以 `{word1,word0}`/`{err1,err0}` 交给 I-Cache。这与现有 i2axi 的拼法相同（〔源码〕`cpu_mem_router.sv:98-99,128-134`；〔约定〕`I_DDR_INTERFACE.md` §9 的 `err[1:0]` 对应表），取指单元看到的格式不变（`fetch_unit` 按字使用错误位，〔约定〕同上）。

---

## 4. AXI 突发语义

### 4.1 ID

- `ARID={src,owner}` 不变（〔源码〕`soc_cpu_axi_master.sv:36-37`）。D 侧 owner = Cache 的 `id_q`，同一次填充内不变；I 侧 = `{2'b00,i_id}`。
- fabric 和桥在 AR 时锁存 ID，突发的每一拍都回这个 ID（〔源码〕`soc_axi_fabric.sv:70,131`；`soc_ddr_bridge.sv:78,96`）。
- 主口：硬件不比较 RID（一次一笔，与现状相同）；仿真每拍检查 `RID==ARID`。

### 4.2 合法事务与非法 ARLEN/ARSIZE/ARBURST/地址的处理〔设计〕

**合法的 CPU 读事务只有两种**，按四个字段逐项定义（`BurstRead=1`）：

| 种类 | ARLEN | ARSIZE | ARBURST | ARADDR | 目标 | 发出者 |
|---|---|---|---|---|---|---|
| 单拍读 S | 0 | ≤2（主口只发 2） | INCR 或 FIXED（单拍时两者等价；主口只发 INCR） | 任意（现有行为：桥按 `addr[4:2]` 取字，忽略 `[1:0]`，ICD §2.3） | 任意已映射目标 | 主口，`n_burst_i=0` |
| 突发读 B | 7 | 2 | INCR | `[4:0]=0` | 仅 DDR（`decode==TDdr` 且 `!ar_range_bad`） | 主口，`n_burst_i=1`；地址由 Cache `FillSend` 给出 |

依据：AXI 规定 WRAP 的长度只能是 2/4/8/16 拍，所以 `LEN=0` 的 WRAP 非法；`ARBURST=2'b11` 是保留值。AXI-Lite 目标没有 LEN/SIZE/BURST 字段，fabric 现在不把 SIZE 传给 Lite（〔源码〕`soc_axi_fabric.sv:83-94`）。
主口只会发 S（INCR、SIZE=2）和 B 两种，仿真断言：`m_arvalid → m_arsize==2 && m_arburst==INCR && (m_arlen==0 || (m_arlen==7 && m_araddr[4:0]==0))`。非法形状只可能来自缺陷或 T2 的直接激励。即便如此，fabric 和桥仍按下面的矩阵**确定地**应答：应答拍数始终是 `ARLEN+1`，最后一拍带 RLAST，每拍的 RID 都是锁存的 ARID，错误拍 `RDATA=0`，满足 AXI。

**fabric（读，`BurstRead=1`）**，按优先级从上到下，第一条满足的生效：

| # | 条件 | 应答 | 是否转发 |
|---|---|---|---|
| F1 | 地址未映射（`decode==TNone`） | `ARLEN+1` 拍 DECERR | 否 |
| F2 | AXI-Lite 目标（L0/L1/L2），`ARLEN!=0` | `ARLEN+1` 拍 SLVERR | 否（ICD §3："直接本地返回 SLVERR"） |
| F3 | AXI-Lite 目标，`ARLEN==0`，ARSIZE/ARBURST 任意 | 现有路径（Lite 没有这两个字段，与现状相同） | 是 |
| F4 | DDR 目标，ARLEN/ARSIZE/ARBURST 任意 | 透传给桥，由桥判定 | 是 |

**桥（读，`BurstRead=1`）**，按优先级从上到下：

| # | 条件 | 应答 | 是否访问 DDR |
|---|---|---|---|
| B1 | `ar_range_bad`（`araddr<Base` 或 `off>=DdrBytes`） | `ARLEN+1` 拍 DECERR | 否（与现有优先级相同，`soc_ddr_bridge.sv:97-98`） |
| B2 | `ARLEN==0`，且 `ARSIZE>2` 或 `ARBURST∈{WRAP, 保留}` | 1 拍 SLVERR | 否（`ARSIZE>2` 是现有行为；ARBURST 检查是新增） |
| B3 | `ARLEN==0`，`ARSIZE<=2`，`ARBURST∈{FIXED, INCR}` | 现有单拍路径，包括行缓冲规则（§6） | 是 / 行缓冲命中时否 |
| B4 | `ARLEN==7 && ARSIZE==2 && ARBURST==INCR && ARADDR[4:0]==0` | 合法突发：一次 DDR 整行读，送出 8 拍 | 是 |
| B5 | 其他 `ARLEN!=0`：LEN 为 1–6 或 8–255；或 LEN=7 但 SIZE≠2、BURST≠INCR、`ARADDR[4:0]≠0` | `ARLEN+1` 拍 SLVERR | 否 |

- B4 只检查起始地址是否越界。因为起始地址行对齐，只要 `DdrBytes` 是 32 的倍数，整行就都在窗口内，也不会跨 4 KiB；新增仿真断言 `DdrBytes[4:0]==0 && Base[4:0]==0`（现有值 `0x4000_0000`、`0xC000_0000` 满足）。
- B1 先于 B2–B5：越界地址不论形状一律 DECERR，与现有优先级相同。
- 拍计数器宽度：fabric 和桥的本地错误应答要能数到 256 拍，所以 `len_q`/计数器为 8 位；主口只发 0 或 7，计数器为 3 位。
- B2 的 ARBURST 检查只在 `BurstRead=1` 时加入。主口在两种配置下都只发 INCR，所以这一检查不会改变任何现有事务的结果。

**`BurstRead=0` 时**：fabric 和桥保持现有行为不变，即 `LEN!=0` 或未映射只回 1 拍、不检查 ARBURST（〔源码〕`soc_axi_fabric.sv:133-134`、`soc_ddr_bridge.sv:97-98`）。这不满足 AXI，但现有主口只发 LEN=0 / INCR，所以碰不到。现有测试平台都通过主口驱动，**从来没有覆盖过这条路径**（〔源码〕`tb_soc_axi_unit.sv` 只经 `soc_cpu_axi_master` 发起访问）。保持不变是为了让默认关闭时与 B0 等价（§8）。

**写**：两种模式都不变（AWLEN≠0 时把 W 收到 WLAST，回一个 SLVERR 的 B）。本设计不发写突发。

### 4.3 状态表与事务结束规则

总原则〔设计〕：每一级在"自己的拍计数到达"和"下游 RLAST"两者中**先发生的那个**时刻结束本级事务；RLAST 原样向上游透传、不在中间修正，所以 RLAST 异常一定会到达主口并被记为错误。只有主口向 Cache 保证拍数，Cache 总是正好收到 `ARLEN+1` 拍。RLAST 异常的系统级处理仍是 fail-stop（K2）。

#### 4.3.1 桥（CPU 侧；RLAST 的唯一来源）

新寄存器〔设计〕：`burst_q`、`blen_q[7:0]`、`bcnt_q[7:0]`、`local_q`（本地错误应答，不送数据）、`bq_data[255:0]`。DDR 侧只改一处：`n_line` 的采集条件从 `LineBuf` 改为 `LineBuf || BurstRead`（`soc_ddr_bridge.sv:174`）。

| # | 当前 | 条件 | 动作 | 次态 |
|---|---|---|---|---|
| C0 | `CIdle` | AR 握手（`s_arready` 条件不变：`CIdle && !ack_c && !busy_c`），B1、B2 或 B5 | `id_q`、`resp_q<=错误码`、`blen_q<=s_arlen`（B2 时为 0）、`bcnt_q<=0`、`local_q<=1`、`write_q<=0` | `CResp` |
| C1 | `CIdle` | AR 握手，B3 | 现有动作（`soc_ddr_bridge.sv:95-103`），`blen_q<=0`、`bcnt_q<=0`、`burst_q<=0`、`local_q<=0` | 现有 |
| C2 | `CIdle` | AR 握手，B4 | `h_we<=0`、`h_off<=ar_off`、`c_req<=1`、`burst_q<=1`、`blen_q<=7`、`bcnt_q<=0`、`local_q<=0`；**不查、不改行缓冲** | `CReq` |
| C3 | `CReq` | `ack_c`，`burst_q` | `bq_data<=(n_resp==OKAY ? n_line : 0)`（错误时数据确定为 0；`n_line` 在 `mem_ready_n=0` 时不更新，是旧值，`:161`）、`resp_q<=n_resp`、`c_req<=0`；行缓冲不变 | `CResp` |
| C4 | `CReq` | `ack_c`，`!burst_q` | 现有动作（`:119-125`） | `CResp` |
| C5 | `CResp`（读） | `s_rready`，`bcnt_q==blen_q` | `burst_q<=0`、`local_q<=0` | `CIdle` |
| C6 | `CResp`（读） | `s_rready`，`bcnt_q!=blen_q` | `bcnt_q<=bcnt_q+1` | `CResp` |

输出：`s_rvalid` 不变（`CResp && !write_q`）；`s_rdata = local_q ? 0 : burst_q ? bq_data[bcnt_q*32+:32] : rdata_q`；`s_rresp=resp_q`，对每一拍都相同；`s_rlast = (bcnt_q==blen_q)`。LEN=0 时 `blen_q=0`，所以 `s_rlast` 恒为 1，与现状相同。写路径（`CWData`、写的 `CReq/CResp`）不变。`mem_ready_n=0` 时 DDR 侧回 SLVERR（`:161`），C3 把它装入 `resp_q`，8 拍都是 SLVERR。

#### 4.3.2 主口（完整转换表）

状态由寄存器组合而成：`IDLE`=`!busy_q`；`W_ADDR`=`busy_q&&write_q&&(aw_q||w_q)`；`W_RESP`=`busy_q&&write_q&&!aw_q&&!w_q`；`R_ADDR`=`busy_q&&!write_q&&ar_q`；`R_ONE`=`busy_q&&!write_q&&!ar_q&&!burst_q`；`R_BURST`=`…&&burst_q&&!pad_q`；`R_PAD`=`busy_q&&burst_q&&pad_q`。响应寄存器（`rsp_q/rdata_q/err_q/last_q/owner_q/src_q`）与上述状态正交。
新寄存器〔设计〕：`burst_q`、`cnt_q[2:0]`（下一拍的序号）、`pad_q`、`last_q`。"可送出" 记为 `S = !rsp_q || n_ready_i`。

| # | 当前 | 条件 | 动作（未列出的寄存器保持不变） | 次态 |
|---|---|---|---|---|
| E0 | 任意 | `rst_i` | 全部清零（现有 `:57-59` 加新寄存器） | `IDLE` |
| E1 | 任意 | `rsp_q && n_ready_i`（响应被消费） | `rsp_q<=0`；如果同一拍下面某行又置 `rsp_q<=1`，以置位为准（与现有代码的语句顺序相同，`:61,77-82`） | — |
| W0 | `IDLE` | `accept && n_write_i` | `busy_q,write_q,aw_q,w_q<=1`、`ar_q<=0`、`burst_q<=0`、锁存地址/数据/掩码/owner/src（现有 `:62-73`） | `W_ADDR` |
| W1 | `W_ADDR` | `m_awready` / `m_wready` | 分别清 `aw_q` / `w_q`（现有 `:74-75`） | 两者都清后为 `W_RESP` |
| W2 | `W_RESP` | `m_bvalid`（`m_bready=1`） | `busy_q<=0`、`rsp_q<=1`、`rdata_q<=0`、`err_q<=(bresp!=0)`、`last_q<=1`（现有 `:77-78`，加 `last_q`） | `IDLE` |
| R0 | `IDLE` | `accept && !n_write_i && !n_burst_i` | `busy_q<=1`、`write_q<=0`、`ar_q<=1`、`burst_q<=0`、锁存（现有） | `R_ADDR` |
| M0 | `IDLE` | `accept && !n_write_i && n_burst_i` | 同 R0，另 `burst_q<=1`、`cnt_q<=0`、`pad_q<=0` | `R_ADDR` |
| M1 | `R_ADDR` | `m_arready` | `ar_q<=0`（现有 `:76`） | `burst_q ? R_BURST : R_ONE` |
| R1 | `R_ONE` | `m_rvalid`（`m_rready=1`） | `busy_q<=0`、`rsp_q<=1`、`rdata_q<=m_rdata`、`err_q<=(rresp!=0)\|\|!rlast`、`last_q<=1`（现有 `:80-81`，加 `last_q`） | `IDLE` |
| M2 | `R_BURST` | `m_rvalid && S`，`cnt_q==7` | `rsp_q<=1`、`rdata_q<=m_rdata`、`err_q<=(rresp!=0)\|\|!rlast`、`last_q<=1`、`busy_q<=0`、`burst_q<=0` | `IDLE`（`!rlast` 时即"缺失 RLAST"） |
| M3 | `R_BURST` | `m_rvalid && S`，`cnt_q<7`，`!rlast` | `rsp_q<=1`、`rdata_q<=m_rdata`、`err_q<=(rresp!=0)`、`last_q<=0`、`cnt_q<=cnt_q+1` | `R_BURST` |
| M4 | `R_BURST` | `m_rvalid && S`，`cnt_q<7`，`rlast` | `rsp_q<=1`、`rdata_q<=m_rdata`、`err_q<=1`、`last_q<=0`、`cnt_q<=cnt_q+1`、`pad_q<=1` | `R_PAD`（总线事务已结束） |
| M5 | `R_PAD` | `S`，`cnt_q<7` | `rsp_q<=1`、`rdata_q<=0`、`err_q<=1`、`last_q<=0`、`cnt_q<=cnt_q+1` | `R_PAD` |
| M6 | `R_PAD` | `S`，`cnt_q==7` | `rsp_q<=1`、`rdata_q<=0`、`err_q<=1`、`last_q<=1`、`busy_q<=0`、`burst_q<=0`、`pad_q<=0` | `IDLE` |
| H | 任意 | 以上条件都不满足 | 保持 | 原状态 |

输出：

| 信号 | 式子 | 与现状的关系 |
|---|---|---|
| `n_ready_o` | `!rst_i && !busy_q && (!rsp_q \|\| n_ready_i)` | 不变（`:29`） |
| `n_valid_o` / `n_last_o` | `rsp_q && !rst_i` / `last_q` | `n_last_o` 新增；单拍和写的响应 `last_q=1` |
| `idle_o` | `!busy_q && !rsp_q` | 不变；`R_PAD` 期间 `busy_q=1` |
| `m_arlen` | `burst_q ? 7 : 0` | `BurstRead=0` 时恒为 0 |
| `m_rready` | `busy_q && !write_q && !ar_q && !pad_q && (!burst_q \|\| S)` | `burst_q=0` 时就是现有的 `busy_q && !write_q && !ar_q`（`:53`） |

- 互斥：同一拍 `IDLE` 中只会有 W0/R0/M0 之一（由 `n_write_i`、`n_burst_i` 区分）；`R_BURST` 中 M2/M3/M4 按 `cnt_q==7` 和 `rlast` 互斥；`R_PAD` 中 M5/M6 按 `cnt_q==7` 互斥。
- 吞吐：E1 和 M3 可以在同一拍发生（上一拍被消费，同时收下一拍），所以下游一直 ready 时，主口每周期可以收一拍。
- 仿真不变式：`pad_q → busy_q && burst_q && !ar_q`；`!busy_q → !pad_q`；`cnt_q` 只在 `burst_q=1` 时变化；突发的 `n_last_o` 只出现在第 8 个响应上。
- 断言 `AXIM_RID_OR_RLAST`（`:90`）改为：每拍 `RID==ARID`，且 `rlast==(burst_q ? cnt_q==7 : 1)`。链路级和系统级测试中它保持 fatal（K2）；只有主口定向测试为了覆盖 M2 的缺失分支和 M4–M6 才关掉 RLAST 这一项。
- 缺失 RLAST 之后，从设备如果继续送拍：`m_rready=0`，仿真由 `AXIM_R_WITHOUT_READ`（`:88`）停机；**硬件行为 UNKNOWN**。
- `BurstRead=0`：`burst_q`、`cnt_q`、`pad_q` 恒为 0，`last_q` 恒为 1，M0/M2–M6 不存在，行为与现有相同（按 §8 的 E1–E4 检验；综合后是否完全相同不作承诺）。

#### 4.3.3 fabric（读；写不变）

新寄存器〔设计〕：`len_q[7:0]`、`fcnt_q[7:0]`、`rlast_q`。

| # | 当前 | 条件 | 动作 | 次态 |
|---|---|---|---|---|
| G0 | `Idle` | `s_arvalid`，F1 或 F2 | `tgt_q`、`id_q`、`resp_q<=错误码`、`rdata_q<=0`、`len_q<=s_arlen`、`fcnt_q<=0`、`bad_len_q<=1`（本地应答） | `RResp` |
| G1 | `Idle` | `s_arvalid`，F3 或 F4 | 现有锁存（`:131`），`len_q<=s_arlen`、`fcnt_q<=0`、`bad_len_q<=0` | `RAddr` |
| G2 | `RAddr` | `t_arready` | 现有 | `RWait` |
| G3 | `RWait` | `t_rvalid` | `rdata_q`、`resp_q` 取下游（现有 `:142`）；`rlast_q<=ddr ? d_rlast : 1` | `RResp` |
| G4 | `RResp` | `s_rready`，本地应答，`fcnt_q==len_q` | — | `Idle` |
| G5 | `RResp` | `s_rready`，本地应答，`fcnt_q!=len_q` | `fcnt_q<=fcnt_q+1` | `RResp` |
| G6 | `RResp` | `s_rready`，转发，`rlast_q \|\| fcnt_q==len_q` | — | `Idle`（解除目标锁） |
| G7 | `RResp` | `s_rready`，转发，`!rlast_q && fcnt_q!=len_q` | `fcnt_q<=fcnt_q+1` | `RWait` |

- `d_arlen/d_arsize/d_arburst`：`BurstRead=1` 时透传锁存值，`BurstRead=0` 时保持现有常量（`:100-105`）。为此要另外锁存 `arburst`。
- `s_rlast`：本地应答为 `fcnt_q==len_q`；转发为 `rlast_q`，透传、不按计数改写。
- 下游提前给 RLAST（`fcnt_q<len_q`）：G6 结束本级，上游会看到提前的 RLAST。新仿真断言 `FABRIC_DDR_RLAST_EARLY`。
- 下游第 `len_q+1` 拍没有 RLAST：G6 按计数结束，上游会看到 `RLAST=0`。新仿真断言 `FABRIC_DDR_RLAST_MISSING`。下游如果继续送拍：fabric 在 `Idle` 中 `d_rready=0`，仿真由 `FABRIC_UNSOLICITED_RESPONSE`（`:166-167`）停机；**硬件行为 UNKNOWN**。
- 〔实现，T2〕现有断言 `FABRIC_UNSOLICITED_RESPONSE`（`:166-167`）在突发下要放宽：fabric 在 `RResp` 向上游送第 n 拍时，桥已经摆出第 n+1 拍（`d_rvalid=1`，`d_rready=0`，不握手）。只在"转发 DDR 读、本级未到 RLAST 也未到计数"时允许，其余情况照旧停机。
- 每拍至少 2 周期（G3 → G7 → G3），这是评审 Q2 的选择 a。
- LEN=0：G1→G2→G3→G6，与现有序列相同。

#### 4.3.4 Cache

Cache 只按自己的 `beat_q` 计数结束（`native_cache.sv:283`、`pipelined_icache.sv:269`），看不到 RLAST。主口保证拍数，所以 Cache 不会停在 `FillWait`。

| 情况 | 总线上的结束点 | 主口交给上游的拍 | Cache 的结果 |
|---|---|---|---|
| 正常 | 第 8 拍 RLAST | 8 拍，`last` 在第 8 拍 | 无错误时装入 |
| 第 k 拍（k<8）提前 RLAST | 第 k 拍 | k 拍来自总线（第 k 拍为错误）+ (8−k) 拍本地错误 | 不装入；所需字在第 k 拍及以后时报错误 |
| 第 8 拍缺失 RLAST | 主口和 fabric 都按计数在第 8 拍结束；下游之后的行为 UNKNOWN | 8 拍，第 8 拍为错误 | 不装入；所需字是第 8 拍时报错误 |

#### 4.3.5 router

D 侧〔设计〕：`d_burst_i` 透传为 `n_burst_i`；`grant_q` 的释放条件由 `d_rsp_fire` 改为 `d_rsp_fire && a_last`（`cpu_mem_router.sv:113`）。必须改：否则第 1 拍被消费后 `grant_q` 回到 `GrantNone`，第 2 拍到达时现有断言 `ROUTER_A_ROUTE_D`（`a_valid && !a_src && grant_q!=GrantD`，`:154`）就会触发（〔源码〕）。单拍响应 `a_last=1`，所以 `BurstRead=0` 时行为不变。I 侧 A-ONE 的计数 `ui_out_q`（`:144-150`）按"每次响应减 1"计，突发时 1 次请求对应 4 次响应会下溢，所以要按 K4 改写。

I 侧新增突发状态〔设计〕（原 `IRd0…IRsp` 不变，只在 `ui_burst_i=1` 时进入下面的状态）：

| # | 当前 | 条件 | 动作 | 次态 |
|---|---|---|---|---|
| J0 | `IIdle` | `ui_fire && to_ddr && ui_burst_i` | `i_addr_q`、`i_id_q`、`pair_q<=0` | `IRdB` |
| J1 | `IRdB` | `n_fire && n_src`（`n_burst_i=1`） | `grant_q<=GrantI` | `IWB0` |
| J2 | `IWB0` | `i_take` | `word0_q`、`err0_q` | `IWB1` |
| J3 | `IWB1` | `i_take` | `word1_q`、`err1_q`、`i_rsp_valid_q<=1` | `IRspB` |
| J4 | `IRspB` | `ui_rsp_fire`，`pair_q!=3` | `i_rsp_valid_q<=0`、`pair_q<=pair_q+1` | `IWB0` |
| J5 | `IRspB` | `ui_rsp_fire`，`pair_q==3` | `i_rsp_valid_q<=0`、`grant_q<=GrantNone` | `IIdle` |

- `i_take` 只在 `IWB0/IWB1` 为 1，所以 `IRspB` 期间主口被背压。
- 断言改写（K4）：`a_last` 只能出现在 `IWB1 && pair_q==3`；A-ONE 的 I 侧计数改为"一次突发请求对应 4 个响应"；A-PAIR 改为同一突发内第 2p、2p+1 拍。`BurstRead=0` 时原断言不变。
- `router_idle` 的定义不变（〔约定〕`I_DDR_INTERFACE.md` §6.2），因为新状态都不是 `IIdle`。

### 4.4 RRESP

- 桥：一次 DDR 读只有一个 `m_rresp`，突发 8 拍都回它（C3）。
- 主口：每拍的错误位独立交给上游；I 侧由 router 放进 `{err1,err0}`。
- 〔约定〕ICD §1：CPU 一侧任何非 OKAY 都映射为 Native `error=1`，即精确的 access fault。不变。

### 4.5 背压

- Cache 在 `FillWait` 恒 ready，但每一级都必须正确处理 RREADY 拉低：主口 `m_rready` 含 `S`（§4.3.2）；router I 侧在 `IRspB` 不收拍；fabric 在 `RResp` 等 `s_rready`；桥在 `CResp` 保持当前拍。
- `m_rready` 组合依赖 `n_ready_i`：D 侧是 `md_ready_o`（寄存器状态译码，`native_cache.sv:123`）；I 侧是 `i_take`（router 寄存器状态）。READY 依赖下游 READY 不违反 ICD §1 的"VALID 不能依赖 READY"。

### 4.6 仲裁与锁定

- 主口一次一笔：突发期间 `busy_q=1`，`n_ready_o=0`。
- router：D 突发持有 `GrantD` 到最后一拍被消费；I 突发持有 `GrantI` 到第 4 个 64 位响应被消费。"上次没拿到的一方优先"的规则不变，但现在以整行为单位。
- 影响（K3）：另一侧最长要等一次完整突发，周期数 UNKNOWN，T2 测出，T5 测量对整体的净影响。
- fabric：目标锁定到最后一拍（G4/G6）；读优先于写不变（`soc_axi_fabric.sv:67`）。
- DDR 侧：每次突发只发一笔 LEN=0 的 256 位读，仲裁器的粒度和 S0 的行为不变。

### 4.7 重定向

〔约定〕已接受的 I 请求永不取消，冲刷后的响应由 fetch 丢弃（`I_DDR_INTERFACE.md` §2.4、§8；`fetch_unit.sv:2`）。突发后不变：填充照常做完，无错误时装入。现有计数 `redirect_during_fill`（`tb_cpu_ddr.sv:160`；C3 记录每次 6–13 次）在突发配置下必须仍然大于 0，并与 Spike 一致。

### 4.8 FENCE.I

〔约定〕Drain→Maintain 需要 `ic_idle && dc_idle && mem_sync_i`，`mem_sync_i=ram_sync && router_idle`（`I_DDR_INTERFACE.md` §6、§7；`cache_frontend_native.sv:237`、`cpu_subsys.sv:118`）。〔设计〕突发不改这些条件：Cache 在突发期间处于 `FillWait`，`ic_idle`/`dc_idle` 为 0；主口在 `R_BURST/R_PAD` 时 `busy_q=1`，router 在 `IRdB…IRspB` 时不在 `IIdle`。§6.3 覆盖表新增一行：主口补拍阶段由 `axim_busy_q=1` 覆盖（K5）。C3 的发现仍然成立：`router_idle` 不是决定性条件，因为 router 的每笔事务都对应一笔未完成的 Cache 请求（`I_DDR_INTERFACE.md` §15）。测试沿用 `fence_during_fill`（C3：每次 exec 运行 2 次），要求在突发下仍然大于 0。

### 4.9 SFENCE.VMA / satp 写

〔源码〕完成条件 `started && d_drained_i && mmu_idle`（`cpu.sv:563-570`）；`flush_i` 清空 TLB，"a walk in flight finishes without filling anything"（`mmu_sv32.sv:18`）；Cache 是物理标记，SFENCE.VMA 不维护 Cache。〔设计〕突发不改变这些：页表遍历的 PTE 读走 D 端口，在窗口内是可缓存的 D 填充（可能是一次突发），照常完成。

### 4.10 复位

**实际复位路径**（〔源码〕）：
- `rst = cpu_reset_q[2]`，在 `!mem_ready_sync || key_down_q` 时拉高，是同步于 CPU 时钟的寄存器输出（`soc_linux_domain.sv:79-85`）。
- 用 `rst` 的模块：`cpu_subsys`（CPU、Cache、store buffer、router、主口）、fabric、CLINT、UART、soc_ctrl、桥的 CPU 侧（`soc_linux_domain.sv:108,135,156,165,177,206`）。所以 CPU 时钟域内的 AXI 主从双方在同一个沿一起复位，域内不会留下半笔事务。
- 唯一跨时钟域的是桥。DDR 侧用 `core_rst_n_i`，不受 `rst` 影响（`:214`）。桥的 CPU 侧复位后，`ack_sync`/`busy_sync` 置为 `2'b11`（`soc_ddr_bridge.sv:85`），等 DDR 侧的 `n_busy` 回落才接受新的 AR/AW（`:73-74`）。这部分满足 ICD §7.2。
- **缺陷**：`h_we/h_off/h_wdata/h_wstrb` 在 `rst_c` 下清零（`:91`），但 DDR 侧在 `NRead/NWrite` 期间一直用它们组合驱动 `m_araddr/m_awaddr/m_wdata/m_wstrb`（`:136-150`）。CPU 单独复位时如果 DDR 侧有未完成的事务，这些 AXI 字段会在 VALID 有效期间改变，这违反 AXI，也违反 ICD §7.2 的保持规则。在 `NIdle` 采样 `h_we` 的那一拍也可能拿到复位前后混合的值。DDR IP 在这种情况下的行为 UNKNOWN。这是现有缺陷，不由突发引入；突发读也走同一组 `h_*`。

**RF1（最小修复，T2 单独提交，不受参数控制）**〔设计〕：
- `h_we/h_off/h_wdata/h_wstrb` 移出 `rst_c` 的复位分支，改用声明初值 0。它们只在 `CIdle`（要求 `!busy_c`）和 `CWData` 中被写，在 `CResp→CIdle` 时清 `h_we`（`:102,116,126`）。这几个时刻 DDR 侧都不在使用它们，所以修复后它们只在对方不采样时改变。
- 上电时的值不影响功能：DDR 侧只在 `req_n=1` 时读它们，而 `c_req` 置位之前，CPU 侧一定先写了它们。
- 新增 DDR 侧仿真断言 `DDRB_HOLD_CHANGED`：`(ar_v || aw_v || w_v)` 期间，`m_araddr/m_awaddr/m_wdata/m_wstrb` 不得改变。
- 证伪顺序：先提交断言和 R1 激励，在没有 RF1 时运行，预期断言触发，以此证明缺陷存在；再提交 RF1，重跑通过。如果没有 RF1 时断言不触发，就说明本节的分析有误，停下来查明。
- 不带复位的测试不受影响：这些寄存器只是去掉了复位，正常运行时的写入时刻不变。§8 的等价判据照常适用。

**仍未解决的风险**（不宣称已验证）：
- 没有 quiesce：复位时 DDR 侧已经开始的写会在复位之后完成，写入 DDR（与 ICD §7.2 一致）。这笔写对 CPU 来说没有得到确认。复位后软件状态从头开始，所以不构成重复副作用，但"复位前写一定落盘或一定没落盘"无法保证。
- `mem_ready` 掉电路径：DDR 侧可能同时被 `core_rst_n` 复位，两侧谁先谁后由 DDR IP 决定，UNKNOWN，不在本设计中验证。
- 冷复位不在本设计范围内。

〔设计〕突发新增的寄存器全部在 `rst` 下清零；突发进行中复位时，Cache 不装入任何行（valid 已在 Lookup 中清零，复位又清全部 valid）。

**验证要求：只复位 CPU 域，DDR 域继续运行**（不得用全系统同时复位代替）。〔源码〕现状：`tb_soc_axi_unit` 只在开始时释放一次 `rst`（`tb/soc/tb_soc_axi_unit.sv:10,307`），DDR 域的 `rst_n` 来自 DDR 模型自己的复位同步（`:46`）；SoC 级 TB 有 `K <ns>` 命令，可以只按 KEY0（`tb/linux/tb_soc_linux.sv:16,138-140`）。

| # | 层级 | 激励 | 判据 |
|---|---|---|---|
| R1 | T2 `tb_soc_axi_unit` | 只拉高 `rst`（`clk_c`、`clk_n`、`rst_n_n`、`mem_ready_n` 都不动），时刻分别为：AR 已发出未握手；桥 `CReq` 且 DDR 侧在 `NRead`（单拍和突发）；桥 `CReq` 且 DDR 侧在 `NWrite`；桥 `CResp` 第 k 拍（k=0..7）；突发与 S0 并发 | `DDRB_HOLD_CHANGED` 不触发（RF1 之前预期触发）；复位后 CPU 侧不出现旧事务的 R/B 拍（`AXIM_R_WITHOUT_READ`、`FABRIC_UNSOLICITED_RESPONSE` 不触发）；DDR 侧把旧事务做完并回到 `NIdle`（`DDRB_UNSOLICITED_R` 不触发）；`busy_c` 清零前桥不接受新 AR/AW；复位时在途的写，DDR 中的结果只能是"写入了原地址的原数据"或"没写"，不得写到别的地址；复位后第一笔突发和单拍读的数据与记分板一致；S0 记分板不受影响 |
〔实现，T2〕R1 的第一个时刻"AR 已发出未握手"在这条链上不可达：fabric 在 `Idle` 时 `s_arready=1`，空闲的桥也当拍接受 AR。改为"桥刚进入 `CReq`、DDR 侧可能还没看到请求"（覆盖 4 相握手的起点）。突发另加两个时刻：DDR 侧 `NRead` 中、桥 CPU 侧送第 k 拍（k=0..7 全覆盖）。
| R2 | T2 `tb_soc_axi_unit_linebuf` 的突发版 | 复位释放后立即读同一行（突发和单拍各一次） | 数据是 DDR 中的当前值；行缓冲已清空（`lb_valid` 在 `rst_c` 下清零，`:92`） |
| R3 | T2 `tb_axim_burst`（主口定向，见 §9 的实现说明） | 在 `R_PAD` 中复位（用注入的提前 RLAST 造出这个状态） | 复位后 `idle_o=1`，下一笔正常 |
| R4 | T4 `run_soc_linux.py --burst` | rvmon D2 运行中执行 `K`，之后 rvmon 从头再跑 D2 | 两次 D2 都 PASS；两次的 `line_fill_cycles` 都记录下来（是否相同不作判据：复位后 DDR 模型状态是否一致 UNKNOWN）；无断言 |
| R5 | T5 实板（可选，由你操作） | Linux 运行中按 KEY0，再用 `rvload` 重新加载 | 进入 Shell，mmutest PASS |

R1–R3 的每个复位时刻都要有覆盖计数（TB 打印"在状态 X 时复位"的次数），计数为 0 的项不算通过。

---

## 5. 错误行不得装入；精确异常不变

- 〔源码〕〔约定 K7〕缺失时先清被替换路的 valid；任一拍出错就置 `fill_error_q`；最后一拍只有在全部无错时才写 tag/valid；出错的拍不写数据阵列（`native_cache.sv:97,254-255,282-295`；`pipelined_icache.sv:85,246-247,268-281`）。这些规则按拍工作，与拍来自 8 笔单拍读还是 1 笔突发无关，突发不改它们。
- 所需字的错误：D 侧经 `rsp_error_o` 交给 LSU 产生访问异常；I 侧按半字错误位交给取指，在退休时产生取指访问异常。路径不变。
- 非所需字的错误：这一行不装入，所需字照常返回，不产生异常。
- 突发的差别：桥对一次突发只有一个 RRESP，所以桥自己产生的错误 8 拍都相同；只有 §4.3.2 的补拍才会出现"前几拍好、后几拍坏"。上面的规则同样覆盖这种情况。
- 已有测试：`tb_cache_regions` 的"error beat"段（`tb/linux/tb_cache_regions.sv:123`）；`ddr_poison.S` 的 a–f（C3：整行被错误字污染后会重新填充，`line_8400_reads ≥ 57`）。这些测试在突发配置下都要通过（§9）。

---

## 6. 参数与桥的整行寄存器

| 层级 | 参数 | 默认 | 作用 |
|---|---|---|---|
| `soc_linux_top` | `DDR_BURST` | 0 | 总开关 |
| `soc_linux_domain` | `DdrBurst` | 0 | 传给 `cpu_subsys`、`soc_axi_fabric`、`soc_ddr_bridge` |
| `cpu_subsys` | `BurstRead` | 0 | 传给 `cache_frontend`、`cpu_mem_router` |
| `cache_frontend(_native)` | `BurstRead` | 0 | 产生 `req_burst_i` |
| `native_cache` / `pipelined_icache` | `BurstRead` | 0 | §2.2 |
| `cpu_mem_router` | `BurstRead` | 0 | §4.3.5，内含主口的 `BurstRead` |
| `soc_cpu_axi_master` | `BurstRead` | 0 | §4.3.2 |
| `soc_axi_fabric` | `BurstRead` | 0 | §4.2、§4.3.3 |
| `soc_ddr_bridge` | `BurstRead` | 0 | §4.2、§4.3.1 |

整行寄存器：在 `CReq` 收到 `ack_c` 的那个沿把 `n_line` 拷进 CPU 域的 `bq_data`，然后逐拍送出。这与 `LineBuf` 装入 `lb_data` 的路径和时机相同（`soc_ddr_bridge.sv:119-125`），后者已在实板上用过（linebuf1、P3）。不按拍直接从 `n_line` 选择输出：那样跨时钟域的组合路径会持续 8 个周期，而两个时钟组之间没有时序约束。

**突发与行缓冲（评审 Q3）**：`bq_data` 独立于 `lb_data`。
- 突发读不查行缓冲（C2 不看 `lb_hit`），也不更新行缓冲（C3 不写 `lb_valid/lb_tag/lb_data`；现有装入条件 `:122` 加上 `!burst_q`）。
- 单拍读写按原规则：窗口内单拍读命中时本地应答，未命中时装入（`:99-102,122-124`）；接受同一行的 AW 时失效（`:106`）；复位清空。
- 正确性：突发不改变行缓冲的内容，行缓冲只会因写而过时，而写的失效规则不变。
- 同时打开 `LineBuf` 和 `BurstRead`（T5 的 B 配置）时，行缓冲只服务窗口内的单拍读。按源码推断，这种读在 B 配置下几乎不存在：窗口内的 D 读在 `cache_frontend_native` 中都是 `dcacheable`（`ddr_dline`，`:101,105-107`），缺失时走突发填充，命中时不访问总线；原子操作也经同一个 D 端口（〔约定〕`A_EXTENSION.md`）；I 取指在执行窗口内都是突发填充。这只是推断，T4 用桥的行缓冲命中/装入计数在仿真中实测；如果不为 0，要列出来源。

---

## 7. 关键字优先（评审 Q1：不做）

做法：`ARBURST=WRAP` 从所需字开始，Cache 收到第一拍就响应。收益 UNKNOWN（没有测量）。代价（〔源码〕）：Cache 现在要等整行装入后才响应（`native_cache.sv:283-297`），改成中途响应就要定义"填充未完成时接受新请求"的规则，涉及 FastHit 分类不变式（`:84-90,365-367`）和 I-Cache 的信用计数（`pipelined_icache.sv:50-52,321-332`）；桥、fabric、主口还都要支持 WRAP。

---

## 8. 回归基线：默认关闭时与开发前的父提交等价

- **B0** = T2 第一个 RTL 提交的父提交，也就是 T1 设计文档的最后一个提交。它的 RTL/TB/脚本/固件/约束与 `4174957b` 相同，T2 开始前用 `git diff --stat 4174957b B0 -- rtl tb scripts firmware constraints` 证明（输出必须为空）。B0 检出到只读工作树 `wt/linux-mmu-burst-base`（评审 Q4，T2 开始时创建），用它自己的脚本运行。
- **等价的含义**：所有新参数为 0 时，下面四类证据在 B0 和 T2/T3/T4 的每个阶段提交上都一致。

| # | 证据 | 判据 | 证明了什么 |
|---|---|---|---|
| E1 | 每个测试的 PASS/FAIL | 相同 | 功能等价（在测试覆盖范围内） |
| E2 | 退休记录、访存记录、Spike 比对结果 | 逐行相同 | 体系结构可见行为相同 |
| E3 | 结束周期数、Cache/router/行缓冲计数器、`redirect_during_fill` 等覆盖计数 | 数值相同 | 时序行为相同（逐周期） |
| E4 | `P4_PROBE` 拍时间戳（主口、fabric、桥每个握手的周期号）、rvmon D2 串口输出 | 逐行相同 | 总线事务序列及其时刻相同 |

- **不作承诺的部分**：综合网表、资源、时序不要求相同，也不宣称相同。参数为 0 时新寄存器是常数，按设计应被综合掉，但这只是〔设计〕推断。T5 中 A 直接用已实测的 P3 位流（§10），所以不需要参数为 0 的新 PDS 来证明它。
- **RF1 例外**：RF1 不受参数控制，但它只去掉了 4 个寄存器的复位，正常运行时的写入时刻不变，所以不带中途复位的测试仍按 E1–E4 判定等价。带中途复位的测试（R1）在 B0 上预期失败，这正是 RF1 要修的缺陷（§4.10）。
- 〔实现，T2〕等价检验的做法："同一份测试平台、两份 RTL"。B0 的测试平台原样复制到 `build/b0tb/`，分别在 B0 工作树和当前 RTL 上运行，比较 E1–E4。原因：测试平台本身加了新代码后，ModelSim 的随机线程种子顺序会变，同一种子产生不同的激励（T2 实测：`SOC_STATS` 不同但都 PASS；用 B0 测试平台跑新 RTL 则完全相同），这不是 RTL 的差别。用新测试平台跑参数为 0 的配置仍然要全部 PASS，但不要求与 B0 逐行相同。
- 等价检验用的测试：

| 测试 | 脚本 / 顶层 | 覆盖 |
|---|---|---|
| 总线链路 | `run_soc_sim.py … tb_soc_axi_unit` / `_linebuf`，种子 1/7/23，`P4_PROBE` 拍时间戳 | 主口、fabric、桥 |
| router | `scripts/run_router.py`（`tb_cpu_mem_router` 三种模式）；`scripts/run_router_rlast0.py`（6 例 fail-stop） | router、主口 |
| Cache 窗口 | `scripts/run_cache_regions.py`（`tb_cache_regions` 及 5 个错误参数顶层） | `cache_frontend_native` |
| CPU+DDR | `scripts/run_cpu_ddr.py`（`tb_cpu_ddr`、`ddr_exec.S`、`ddr_poison.S`，Spike 比对） | `cpu_subsys` 全链路 |
| 本地 RAM Cache | `scripts/run_cache_isa.py`、`scripts/run_cpu_cache.py`（`tb/tb_cpu_cache.sv`） | 只走本地 RAM 的 Cache 路径 |
| CPU ISA | `run_cpu.py` 的 `sv32.S`、`privs.S`、`privs_irq.S`、`t080_btb_alias.S`、`csr_btb_alias.S`（`--iss`）；`run_official_isa.py`（三种配置）；`run_official_vm.py` | 核心 |
| SoC | `run_soc_linux.py … --m4 --mmu` 和 `--linebuf`：rvmon D2 的输出 | 系统 |

- 辅助基线：`compare_param_off.py` 对 `linux/nommu` 的对照照常运行，但不能代替 B0。
- 回退点不动：tag `board/linebuf1-20261028`、`board/p3-measure-20261028`，分支 `linux/mmu-perf-board-linebuf1`。

---

## 9. 测试清单（全部是现有测试平台的扩展）

| 阶段 | 测试平台（现有） | 需要的扩展〔设计〕 | 必测 |
|---|---|---|---|
| T2 | `tb/soc/tb_soc_axi_unit.sv`（主口→fabric→桥→DDR 模型，S0，逐字节记分板） | 新增 `tb_soc_axi_unit_burst` 顶层；驱动器支持 `n_burst_i`；加一个可以直接驱动 fabric/桥 AR 的激励端口，用来发非法形状（现有 TB 只经主口，§4.2） | 突发与单拍交错；§4.2 矩阵的每一行（F1–F4、B1–B5，各至少 1 次，包括 LEN=255）；RLAST 只在第 8 拍；每拍 RRESP；数据顺序；随机 RREADY；DDR 未就绪；与写交错；S0 并发；R1/R2（含 `DDRB_HOLD_CHANGED`，RF1 前后各跑一次）；`LineBuf` 0/1（`LineBuf=1` 时突发不命中、不装入，单拍命中次数与 B0 相同） |
| T2 | `tb/linux/tb_axim_burst.sv`（〔实现〕新增，代替原计划的 `tb_cpu_mem_router` 扩展：后者的从设备模型与 I/D 配对检查耦合太深，T2 只需要主口；router 的突发仍在 T3 扩展 `tb_cpu_mem_router`）。原计划：`tb_cpu_mem_router.sv`（主口+router+可注入错误的 AXI 从设备模型；现在检查 `arlen==0` 并恒给 `rlast=1`，`:241,293`） | 从设备模型支持 LEN=7；新增注入：第 k 拍提前 RLAST（k=1..7）、第 8 拍缺失 RLAST；可以只关掉 RLAST 断言 | 主口 §4.3.2 的每一行至少命中 1 次（覆盖计数）；补拍期间背压；R3 |
| T2 | `scripts/run_router_rlast0.py` | 增加突发中的 RLAST 异常注入 | 断言打开时按 fail-stop 停机，归属正确（K2） |
| T3 | `tb/linux/tb_cache_regions.sv`（`cache_frontend_native` + 后端模型） | 后端模型按 `md_burst_o`/`mi_burst_o` 连续回 8/4 拍 | 原有检查全部在 `BurstRead=1` 下重跑；错误拍不装入、之后重新缺失 |
| T3 | `tb/linux/tb_cpu_mem_router.sv` | I/D 突发请求方 | §4.3.5 的 J0–J5；A-FAIR（K3）；A-ONE/A-PAIR 改写后 0 触发 |
| T4 | `tb/linux/tb_cpu_ddr.sv`（`cpu_subsys` + 行为级 AXI DDR 从设备；现在 `m_rlast` 接常数 1、`arlen!=0` 判失败，`:47,70`） | 从设备支持 LEN=7、按拍给 RLAST、错误页和 poison 按拍生效 | `ddr_exec.S`、`ddr_poison.S` 全部通过并与 Spike 一致；`redirect_during_fill`、`fence_during_fill`、`id_ties` 都大于 0；A-COVER-1/2/3、A-IDLE 0 触发 |
| T4 | `tb/linux/tb_soc_linux.sv` | `tb_soc_linux_m4_mmu_burst` 顶层 | rvmon D2 PASS，记录 `line_fill_cycles`；R4；`run_cpu.py`/官方测试的 `BurstRead=1` 版本 |

〔实现，T3/T4〕测试平台改动：`tb_cache_regions_burst`（后端按 `md_burst_o/mi_burst_o` 连续回 8/4 拍，(a) 改为按拍计数比较 RAM 与 DDR，并要求每次 DDR 填充恰好一次突发、RAM 填充从不突发）；`tb_cpu_mem_router_burst`（`run_router.py --modes 3`，70% 的 DDR I 请求、40% 的 D 读为整行突发，从设备逐拍注入错误）；`tb_cpu_ddr_burst`/`_atomic_burst`（`run_cpu_ddr.py --burst`，从设备逐拍回 RLAST，错误页和 poison 逐字生效，`line_8400_reads` 改按拍计数）；`tb_soc_linux_m4_mmu_burst[_linebuf]`（`run_soc_linux.py --burst`）。参数为 0 的等价检查用 B0 的测试平台或 B0 工作树自己的脚本（§8 的实现说明）。
变异测试（每项都必须被检出）：桥 RLAST 提前一拍；桥 RLAST 缺失；8 拍 RRESP 不一致；拍序错位；router 提前释放授权；主口少补一拍；突发误装行缓冲；Cache 在错误拍后仍置 valid。

---

## 10. T5 性能比较（按原始记录修正）

### 10.1 基线 A：P3 位流

| 项 | 值 | 依据 |
|---|---|---|
| 位流 | `wt/linux-mmu/build/runs/linux/board-mmu-p3/soc_linux_top.sbit`，SHA256 `4266ec35…` | 〔实测〕该目录 `SHA256SUMS` |
| 配置 | `MMU=1, TRACE=1 (0,0,0,0), DDR_LINEBUF=1` | 〔实测〕`build/pds/linux-20261028T114940Z-mmu-p3-measure/result.json` 的 `edited` |
| 源码 | 134 个 PDS 输入的 SHA256 与当前工作树（`4174957b`）完全一致，2026-10-29 逐个核对 | 〔实测〕同上 `inputs` |

不用 linebuf1 位流（`aac6ca4a`）作基线：它没有 md5sum/dd/ls 的数据，而且它的源码（`efd96a2c`）早于窗口修正 `1dd559ca`。

### 10.2 A 的实测数据及来源

| 指标 | boot1（`cmd-boot.txt`） | boot2（`cmd-load.txt`） | 原始记录 |
|---|---|---|---|
| 到 `Run /init` | 15.668685 s | 15.667207 s | 〔实测〕`board-mmu-p3/boot1.console.txt:7055`、`boot2.console.txt:7051` |
| 第一条 Shell 命令时的 uptime | 27.80 s | 27.87 s | 〔实测〕`boot1/uart.txt:7042`；`boot2.console.txt` 中 `cat /proc/uptime` 的第一次输出 |
| `md5sum /bin/busybox` | 未运行 | 0.97 s、0.97 s | 〔实测〕`boot2.console.txt` |
| `dd` 1 MiB / `ls -lR /usr` | 未运行 | 0.88 s / 1.21 s（各 1 次） | 〔实测〕同上 |
| 命令结束时 uptime | — | 41.00 s | 〔实测〕同上 |
| mmutest | 未运行 | ALL PASS | 〔实测〕`boot2.console.txt:7088` |
| rvmon `line_fill_cycles` | 104 | — | 〔文档〕只见于 `MMU_PERF.md` P3。`board-mmu-p3`、`board-mmu-linebuf1` 的串口原文中都没有 rvmon 的输出（rvload 是在 `MON>` 之后开始记录的），两个工作树的 `build/runs` 中也没有值为 103/104 的 `LATENCY` 记录。**没有原始记录** |

需要注意的事实：
- 两次启动的命令清单不同，所以 md5sum/dd/ls 各自只有 boot2 的 1 个样本（md5sum 是同一次启动中的 2 个样本）。
- busybox `time` 的输出分辨率是 0.01 s，所以 dd 的 2% 相当于 0.018 s，比 2 个输出单位还小。
- 两次启动的差别：`Run /init` 相差 1.5 ms，uptime 相差 0.07 s。只有两个样本，不能据此给出噪声的统计结论。
- linebuf1 位流（不带 TRACE，源码 `efd96a2c`）的 `Run /init` 是 15.668831 s（〔实测〕`board-mmu-linebuf1/boot1/uart.txt:7014`），与 P3 相差不到 0.2 ms。这只是一次观察，不能证明 TRACE 对时序没有影响。

### 10.3 B 与 A 的比较方法

- 三个配置，其余参数（`MMU=1, TRACE=1 (0,0,0,0)`）都与 A 相同：

| 配置 | `DDR_LINEBUF` | `DDR_BURST` | 位流 | 用途 |
|---|---|---|---|---|
| A | 1 | 0 | P3（已实测，§10.1） | 基线 |
| B | 1 | 1 | T5 新建 | **主比较**：与 A 只差突发这一个变量（以及 RF1，见下） |
| C | 0 | 1 | B 通过后另建 | 行缓冲在突发下是否还有用；只在 B 晋级后评估 |

- 只有 B 与 A 的差别能归因于突发。C 与 B 的差别归因于行缓冲（按 §6 推断，预期性能差别很小、只省资源；以实测为准）。不把 C 与 A 直接比较的差别归因于突发。
- B 与 A 之间的其他差别及其影响：
  - RF1：只在 CPU 单独复位时改变行为，启动和命令测量过程中不按 KEY0，所以不影响功能上的测量结果。
  - 布局布线：B 是新的 PDS 运行，布局与 A 不同。时钟频率相同，所以布局只影响时序余量，不影响周期数。
  - A 的源码是 `4174957b`（P3 构建输入与之逐个一致），没有 `DDR_BURST` 参数；按 §8 的等价要求，它等同于 `BURST=0`。如果评审要求严格同源，就用 T4 的最后一个提交构建 A'（`LINEBUF=1, BURST=0`），只做 PDS 和 RAM 检查作对照，实板只在 B 与 A 的差别难以解释时才需要。
- 输入一致性（构建前后各核对一次）：

| # | 输入 | A 的值 | B 的要求 |
|---|---|---|---|
| I1 | rvmon RAM INIT | `-DTRACE` 版；`ram-low.hex` `ba1a3dfd…`、`ram-high.hex` `99258c75…`（目录 `build/runs/rtl/T008/firmware-20261028T110407562857Z-fbb2f16c`） | `--fw` 指向同一目录，或者重新编译后两个 SHA256 相同；`check_ram_linux.py` 的 `init.mismatch=0` |
| I2 | TRACE | `TRACE=1`，窗口 `0,0,0,0` | 相同 |
| I3 | 约束 | `soc_linux.fdc` `47382f0b…` | 相同 |
| I4 | RTL/IP | 134 个输入（见 10.1） | 只允许 §11 列出的 RTL 文件（含 RF1）不同，以及 `soc_linux_top.sv` 的参数编辑；用 `git diff 4174957b <B 的提交> --stat` 列出 |
| I5 | 软件 | `Image-hz100` `31b73c56…`、DTB `837db135…`、`fw_jump.bin` `eef5cfdf…`、`cmd-boot.txt` `a6311781…`、`cmd-load.txt` `cf93128d…` | 复制同一批文件，SHA256 相同 |
| I6 | 上板 | `rvload -Mode boot`，115200 / 加载 1.5625 Mbaud，不带 `-TraceCfg`（`boot1/result.json`） | 相同 |
| I7 | RAM 结构 | D-Cache `data0/data1` 为 256×32 LUT-RAM，`dcache_drm_rows` 为空 | 相同 |

- 运行顺序要与 A 一一对应：boot1 用 `cmd-boot.txt`，boot2 用 `cmd-load.txt`。
- rvmon：B 用 `rvload -Mode selftest` 记录 D2 的串口原文（〔源码〕`scripts/linux/rvload.ps1:6,126-127`）。A 的 104 没有原始记录，所以 **T5 要请你把 A 位流重新烧一次**，用同样的 `-Mode selftest` 补录 A 的原文；补录之前，`line_fill_cycles` 的比较只能写成"与文档值比较"（§12 N2）。
- 任何一项输入不一致，都要先解释原因；解释不了就构建 A'（见上）作为基线。

### 10.4 门槛

**硬门槛**
1. PDS：CPU 慢角 setup WNS ≥ +0.10 ns，其余 setup/hold 不为负；`check_ram_linux.py` 通过（D-Cache 仍是 LUT-RAM，不能出现两路合并的 x72 DRM）；`result.json` 的输入 SHA 与工作树一致；I1–I7 全部一致。
2. 功能：rvmon D2 PASS；boot1、boot2 都进入 Shell；mmutest ALL PASS；`cmd-load.txt` 全部执行完。

**候选性能门槛**：这是评审保留的目标值（Q7），不是由测量推出的预测，B 目前没有任何实测数据。所有数值都按串口输出的分辨率（0.01 s）比较。

| 指标 | A（P3 实板） | B 的候选门槛 | 怎么取 B 的值 |
|---|---|---|---|
| rvmon `line_fill_cycles` | 104〔文档〕（补录后用补录值） | ≤ 80 | `-Mode selftest` 原文 |
| 到 `Run /init` | 15.668685 / 15.667207 s | ≤ 14.5 s | boot1、boot2 中较慢的一次 |
| 第一条 Shell 命令时 uptime | 27.80 / 27.87 s | ≤ 26.0 s | boot1、boot2 中较慢的一次 |
| `md5sum /bin/busybox` | 0.97、0.97 s | ≤ 0.92 s | boot2 的两次都要满足 |
| `dd` 1 MiB | 0.88 s | ≤ 0.89 s（不退步：比 A 多不超过 1 个输出单位） | boot2 |
| `ls -lR /usr` | 1.21 s | ≤ 1.23 s（A×1.02 = 1.234，按输出分辨率取 1.23） | boot2 |

如果 T4 的仿真 `line_fill_cycles` 已经说明 ≤ 80 不可能达到，就先停下来汇报，不跑 PDS。

---

## 11. 最小修改文件范围

| 阶段 | 文件 | 改动 |
|---|---|---|
| T2 | `rtl/soc/soc_cpu_axi_master.sv` | §4.3.2 |
| T2 | `rtl/soc/soc_axi_fabric.sv` | §4.2、§4.3.3 |
| T2 | `rtl/soc/soc_ddr_bridge.sv` | §4.2、§4.3.1、§6；RF1 与 `DDRB_HOLD_CHANGED`（§4.10，单独提交） |
| T2 | `tb/soc/tb_soc_axi_unit.sv` | §9 T2 |
| T2 | `tb/linux/tb_cpu_mem_router.sv`、`scripts/run_router_rlast0.py` | §9 T2 |
| T2 | `specs/006-axi-soc-b1/D2-icd.md` | 增加突发读配置一节（K1） |
| T3 | `rtl/cache/native_cache.sv`、`rtl/cache/pipelined_icache.sv` | §2.2 |
| T3 | `rtl/cache/cache_frontend_native.sv`、`rtl/cache/cache_frontend.sv` | §2.1 |
| T3 | `rtl/soc/cpu_mem_router.sv` | §4.3.5 |
| T3 | `tb/linux/tb_cache_regions.sv`、`tb/linux/tb_cpu_mem_router.sv` | §9 T3 |
| T3 | `docs/linux/I_DDR_INTERFACE.md` | 新增一节：K3–K5 的断言和覆盖表改动 |
| T4 | `rtl/soc/cpu_subsys.sv`、`rtl/linux/soc_linux_domain.sv`、`rtl/linux/soc_linux_top.sv` | 参数与连线 |
| T4 | `tb/linux/tb_cpu_ddr.sv`、`tb/linux/tb_soc_linux.sv`、`scripts/run_soc_linux.py`、`scripts/linux/run_pds_linux.py` | §9 T4、`--burst` |
| T4 | `docs/architecture/core/cache.md`、`docs/linux/MMU_PERF.md` | Cache 后端接口；仿真实测数据 |

**不改**：`cpu.sv`、`fetch_unit.sv`、`mmu_sv32.sv`、`store_buffer.sv`、`pango_exec_ram`、`soc_ddr_arbiter.sv`、DDR IP、约束文件。AXI-B1 的 `soc_top`/`soc_cpu_domain` 也使用主口、fabric 和桥；参数默认 0，所以那边不受影响，但不在那边验证。

---

## 12. 评审结果

**第 1 版评审结果（2026-10-29）**

| # | 问题 | 结果 |
|---|---|---|
| Q1 | 关键字优先 | 不做 |
| Q2 | fabric R 通路 | a：寄存器式，每拍 2 周期（§4.3.3） |
| Q3 | `LineBuf` 与突发同时打开 | 突发绕过行缓冲、不更新行缓冲；单拍按原规则（§6） |
| Q4 | B0 的运行方式 | 只读工作树（建议 `wt/linux-mmu-burst-base`），T2 开始时创建 |
| Q5 | 提前 RLAST | 主口本地补拍（§4.3.2 M4–M6） |
| Q6 | 按整行锁定授权 | 接受，T5 测量净效果 |
| Q7 | 数值门槛 | 保留为候选门槛（§10.4） |
| Q8 | 分支 | T2/T3/T4 都在 `linux/mmu-burst` 上按阶段提交，不另开分支（取代开发计划 §2 中"每个任务一条分支"）；每个阶段报告提交号 |

**第 3 版待决问题的结论（2026-10-29 定稿）**

| # | 问题 | 结论 |
|---|---|---|
| N1 | 补拍与 fail-stop 的关系 | a：系统级仍是 fail-stop；补拍只保证硬件不挂住，不构成恢复承诺 |
| N2 | A 的 `line_fill_cycles` 没有原始记录 | a：T5 时请你重烧 P3 位流，用 `-Mode selftest` 补录 |
| N3 | ICD 修订时机 | a：随 T2 一起改 |

---

## 13. 验收标准（T1）

- 本文提交到 `linux/mmu-burst`，提交中只有这一个文件；`git diff 4174957b HEAD -- rtl tb scripts firmware constraints` 为空。
- 每条事实都有依据标注；没有依据的地方写 UNKNOWN。
- 第 4 版完成自检后直接进入 T2（按 2026-10-29 的总任务书，不再逐项等待确认）。T2 的第一个提交之前创建 B0 只读工作树并证明它与 `4174957b` 的 RTL/TB/脚本/固件/约束相同。
