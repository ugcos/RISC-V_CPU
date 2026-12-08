# I 侧 DDR 接口设计（C0 修订 2，待评审；评审通过前不开始 C1 的 RTL）

§1–§4 是第一版；§5–§12 是 C0 补充（2026-10-27），两部分冲突时以 §5–§12 为准。"C0 修订 2" 标出的段落是本轮按 RTL 核对后的更正。

适用范围：分支 `linux/nommu` 的 Linux 专用 SoC 顶层（不含 NPU）。生产 CPU 和 `soc-axi-b1` 原顶层不受影响：新增参数的默认值都是"关闭"，关闭时生成的硬件与改动前相同。

## 1. 现状（RTL 证据）

- 取指：`fetch_unit`（Outstanding=2、RefillOnFlush=1）按 8 B 对齐发 64 位读请求，ID 只有 1 位。**已被接受的读请求不会取消**：冲刷后它的响应仍然回来，由 fetch 自己丢弃（`fetch_unit.sv:2,98-100`）。
- I-Cache：`pipelined_icache`，16 KiB，32 B 行。后端**同一时刻只有 1 笔事务**：可缓存时是 FillSend/FillWait 共 4 拍，每拍 64 位；不可缓存时走 Send/Wait。`mem_ready_o` 只在 Wait 和 FillWait 状态有效。错误宽度 2 位，每 32 位字对应 1 位。
- `cache_frontend_native.sv:98` 的 `ireject` 把 RAM 窗口以外的取指判为错误；`cpu_subsys.sv` 里 I 侧后端只接到 `u_ram`。
- D 侧后端：32 位，owner 3 位，同一时刻 1 笔；`axi_select` 决定走片上 RAM 还是 `soc_cpu_axi_master`。后者也是 1 笔在途，LEN=0、SIZE=2，store 要等收到 B 才回答。

## 2. 方案：在 cpu_subsys 内新增 `cpu_mem_router`（I/D 共享一个 AXI 主口）

```
pipelined_icache.mi_* (64b) ─┬─ 地址在片上 RAM ──────────► u_ram I 口（不变）
                             ├─ 地址在 DDR 执行区 ─► i2axi（1×64 → 2×32 读）─┐
                             └─ 其他地址 ──────────► 本地返回错误           │
native_cache.md_* (32b) ─────┬─ 片上 RAM ──────────► u_ram D 口（不变）      ├─► 仲裁 ─► soc_cpu_axi_master ─► fabric ─► ddr_bridge
                             └─ axi_select ─────────────────────────────────┘
```

### 2.1 请求和响应协议
- **I 请求：** 在 `mi_valid_o && mi_ready_i` 时握手，地址按 8 B 对齐，带 1 位 ID。router 锁存地址、ID 和目标，之后在 `mi_ready_i` 上反压，直到这笔的响应被 I-Cache 消费（`mi_valid_i && mi_ready_o`）。同一时刻只有 1 笔，和 I-Cache 现有的行为一致。
- **I 响应：** `mi_data_i = {word1, word0}`，`mi_error_i = {err1, err0}`，`mi_id_i` 原样返回。
- **D 侧：** 协议、ID 和"store 收到 B 才回答"的规则都不变。

### 2.2 宽度转换（i2axi）
- 一次 64 位请求拆成两次 AXI 读，**严格按顺序**：先 `addr`，再 `addr+4`，都是 LEN=0、SIZE=2、INCR。
- 两次读都返回后，拼成 `{rdata(addr+4), rdata(addr)}`，错误位分别等于两次读各自的 `RRESP!=OKAY || !RLAST`（判定在 `soc_cpu_axi_master` 内完成，见 §9）。
- i2axi **不直接驱动 AXI**：它是 `soc_cpu_axi_master` 原生端口（`n_*`）上的一个请求方，经仲裁先后发两次 32 位原生读；AR/R 握手全部由 `soc_cpu_axi_master` 完成（C0 修订 2）。
- **任何一次出错，两次读也都要做完**，这样 I-Cache 的逐字错误语义保持不变：被访问的字出错时报取指错误（cause 1）；只是相邻字出错时，这一行不置 valid（`pipelined_icache` 的现有行为）。
- 不使用 burst，桥不用改。每行的代价是 4 拍 × 2 = 8 次 DDR 事务。整行一次返回属于后续性能优化，不在本次范围内。

### 2.3 I/D 仲裁
- 只在 AXI 主口空闲时授权。主口一次只做 1 笔，所以所有 DDR 和 MMIO 访问**整体串行**，按授权顺序全局有序。
- 两边同时请求时轮流授权，上一次给了谁，这次优先另一方。i2axi 的两次读之间**不放开**仲裁，以免一个 64 位取指被 D 访问插入中间。（插入其实也不影响正确性，但这样踪迹更简单。）
- 不会死锁：D 请求只来自最老、已授权的指令（`cpu.sv:590-597`），完成后不依赖 I 请求；I 请求也不依赖 D 请求。
- AXI ID：`{src, owner}`，D 为 `{0, owner}`，I 为 `{1, 2'b00, id}`。fabric 原样透传 ID；响应按锁存的源路由，ID 只用于断言检查。

### 2.4 重定向和冲刷
- 不加取消逻辑。fetch 不会取消已接受的读，I-Cache 的填充也一定会做完，所以 router 和 i2axi 必须把每笔事务做完并交回响应。被冲刷那一笔的响应由 fetch 丢弃。
- 代价：重定向时要等当前这行填完，最坏约 8 次 DDR 往返。

### 2.5 背压
- router 对 I-Cache：响应寄存器只有 1 个，在 `mi_ready_o` 有效之前一直保持。
- 对 AXI：`RREADY` 只在 i2axi 等待 R 的时候拉高，现有主口就是这样。
- D 侧的背压路径不变。

### 2.6 存储顺序
- **store 到取指（自修改代码，FENCE.I）：**
  1. FENCE.I 先等 store buffer 排空（`s_sync_i = sync_i && drained_o`）。store buffer 只缓冲片上 RAM 的写；DDR 写要等收到 B 才完成，本身就是阻塞的。
  2. 进入 `Drain` 后，**从 Drain 进入 Maintain** 需要 `ic_idle && dc_idle && mem_sync_i`。**本设计把 `mem_sync_i` 改成 `ram_sync && router_idle`**，确保 AXI 上没有在途事务。（C0 修订 2：原文误写成"进入 Drain 的条件"，以 §7 为准。）
  3. `Maintain` 让 I-Cache 全部失效。
  4. 之后的取指从 DDR 重新读。DDR 写在之前已经收到 B，而且桥是串行的。
- 剩余假设：HMIC 返回 B 之后，再读同一地址一定能读到新值。这一点**未验证**，见 §4。
- **D-Cache 缓存 DDR：** 新增参数 `DdrCacheBase/Limit`，作为第二个可缓存区间。写穿透；`PostedWriteHit` 仍然只对 store buffer 的排空生效，所以 DDR 写保持阻塞。这个顶层不含 NPU，没有 DMA 一致性问题。以后接回 NPU 时，DMA 缓冲区要用非缓存区，或者在 0x4000_0100 的 cache CSR 上做区间失效。
- **load/store 和 MMIO：** CPU 侧本来就不推测访存、同一时刻只有 1 笔；加上主口串行，DDR 和 MMIO 之间严格按程序顺序。

### 2.7 参数（默认值都表示关闭）
- `cache_frontend_native`：`IExecBase/IExecLimit` 控制 `ireject` 和 `icacheable` 的第二个区间；`DdrCacheBase/DdrCacheLimit` 控制 `dcacheable` 和 `kcacheable` 的第二个区间。两组都是闭开区间，按行对齐。
- `cpu_subsys`：`DdrExecEnable`。
- 区间取设备树里描述的内存范围（见 §4），不取整个 1 GiB 窗口。不在区间内的 DDR 地址：取指报访问错误，数据访问按非缓存处理。

## 3. 改动清单和验证

| 改动 | 验证 |
|---|---|
| 新增 `rtl/soc/cpu_mem_router.sv`（含 i2axi 和仲裁） | 单元测试平台：随机延迟的 AXI 从设备，I/D 同时请求，错误注入（单字错和双字错），反压，冲刷后的响应；断言检查同一时刻只有 1 笔、ID 匹配、响应保持不变 |
| `soc_cpu_axi_master` 的 ID 位宽或来源字段 | 回归 `tb_soc_cpu_axim`（G2-b） |
| `cache_frontend_native` 增加第二个区间 | 参数关闭时：cache 单元测试、`run_cache_isa`、CoreMark RTL 短测周期数必须和改动前一模一样 |
| `cpu_subsys` 接入 router，`mem_sync` 改成 ram_sync 加 router_idle | CPU 级定向测试：在 DDR 中执行程序；向 DDR 写指令后 FENCE.I 再执行；跨行和替换；D 侧缓存 DDR 的读写；和 Spike 差分 |

## 4. 需要实测的硬件假设
- **DDR 容量和地址别名：** 从约束推算，`mem_a[14:0]` 加 `mem_ba[2:0]` 加 32 位 DQ，在列地址为 10 位时是 1 GiB（`soc_top.v:35-39`），但**这只是推算**。设备树的内存大小要等到自检固件做完两项测试后才能定：
  1. 按 2^k（k=20..29）步长依次写入互不相同的值，再全部读回，检查有没有地址别名；
  2. 全范围稀疏读写。

  在那之前，QEMU 和仿真暂时只用 256 MiB。
- **HMIC 写后读可见性，以及 DDR 往返延迟：** 用同一个自检固件在实板上测：先写再立刻读，并用 `mcycle` 计时。

---

## 5. Linux 顶层地址映射（C0 补充）

| 区域 | 地址 | 目标 | 属性 |
|---|---|---|---|
| 片上 RAM（引导程序） | 0x8000_0000–0x8000_7FFF | `pango_exec_ram`（不变） | 可执行，可缓存（原 `RamBase/RamLimit`） |
| Cache 维护 CSR | 0x4000_0100–0x4000_013F | `cache_frontend_native` 内部（不变） | 设备 |
| UART（16550 子集） | 0x4000_2000–0x4000_2FFF | AXI-Lite 槽 L1（原 NPU 窗口） | 设备，只允许字访问，寄存器间隔 4 B |
| SoC 控制 | 0x4000_B000–0x4000_B0FF | `soc_ctrl`（不变） | 设备 |
| CLINT | 0x4001_0000–0x4001_BFFF | AXI-Lite 新槽 | 设备；msip 在 +0，mtimecmp 在 +0x4000，mtime 在 +0xBFF8 |
| DDR 执行/缓存区 | 0xC000_0000–0xCFFF_FFFF | 经 router → AXI → DDR 桥 | 可执行，可缓存。**256 MiB 是暂定值**（§10） |
| DDR 窗口其余部分 | 0xD000_0000–0xFFFF_FFFF | 同上 | 只能不可缓存的数据访问，取指报访问错误 |

`cpu_subsys` 的 `axi_select` 要从 `bda[31:16]==16'h4000` 扩展到 `bda[31:17]==15'h2000`（覆盖 0x4000_0000–0x4001_FFFF）。这一改动在 D1 中做，C1 到 C3 不涉及。

## 6. `router_idle` 的严格定义（C0 修订 2）

### 6.1 术语（本节和 §9、§12 统一使用）

| 术语 | 含义 |
|---|---|
| VALID | 发送方拉高 `*_valid`，表示这一拍有请求或响应可交出；可能连续多拍没有被接受 |
| READY | 接收方拉高 `*_ready`，表示这一拍能接受 |
| 握手 | 同一拍 VALID 和 READY 都为 1。请求或响应在**这一拍**被交出，接收方从**下一拍**起持有它 |
| 待握手 | VALID=1、READY=0；请求仍归发送方，接收方的寄存器里还没有它 |
| outstanding | 请求已握手、对应的响应还没有被请求方握手消费 |

### 6.2 定义

```
router_idle = (i_state == I_IDLE)          // i2axi 没有锁存任何 I 请求（无 I 侧 outstanding）
            && !i_rsp_valid_q              // 没有等 I-Cache 消费的 64 位响应
            && (grant_q == GRANT_NONE)     // 仲裁器不归 I 也不归 D
            && !axim_busy_q && !axim_rsp_q // soc_cpu_axi_master：无 AXI outstanding，也无待上交的响应
```

- 四个条件都由寄存器直接组合得到，不经过任何 valid/ready 组合路径。
- `axim_busy_q`/`axim_rsp_q` 就是 `soc_cpu_axi_master.sv` 的 `busy_q`/`rsp_q`：`busy_q` 在原生请求握手（`accept`）的那一拍之后置 1，此时 `aw_q/w_q/ar_q` 同时置 1，所以任何 AXI VALID 出现时 `busy_q` 已经为 1；`busy_q` 一直保持到 R 或 B 握手，同一拍 `rsp_q` 置 1，保持到上游握手消费（`soc_cpu_axi_master.sv:21-27,47-48,56-75`）。
- 断言 A-IDLE：`router_idle` 为真时，AXI 上的 AWVALID、WVALID、ARVALID 必须全为 0，而且不允许出现 BVALID/RVALID。
- `router_idle` 只给 `mem_sync_i` 使用（§7），不做其他用途。

### 6.3 覆盖表：每一拍由谁挡住 Drain→Maintain

Drain→Maintain 的条件是 `ic_idle && dc_idle && mem_sync_i`（`cache_frontend_native.sv:214`），`mem_sync_i = ram_sync && router_idle`。

| 阶段 | 协议状态 | 由谁覆盖 | 源码依据 |
|---|---|---|---|
| I-Cache 有请求挂在 `mi_valid_o`，router 未接受 | 待握手 | `ic_idle`=0 | `pipelined_icache.sv:109,118`：`mem_valid_o` 只在 Send/FillSend，`idle_o` 只在 Idle 且响应队列空 |
| D-Cache 有请求挂在 `md_valid_o`，router 未接受 | 待握手 | `dc_idle`=0 | `native_cache.sv:116,125` |
| D-Cache posted write 已交给后端、未收到应答 | outstanding | `dc_idle`=0（`!ack_pending_q`），并且 `drained_o`=0 | `native_cache.sv:125-126`，`cache_frontend.sv:58` |
| store buffer 里有未排空的写 | — | `drained_o`=0 → `s_sync_i`=0，状态机停在 Run | `cache_frontend.sv:58-60` |
| I 请求握手的那一拍 T | 握手 | `ic_idle`=0（请求方在 Send/FillSend） | 同上；router 寄存器在 T+1 才变化 |
| router 已锁存 I 请求，还没向主口发原生读 | outstanding（I 侧） | `i_state`≠I_IDLE | §8 |
| 仲裁已授权，原生请求还没握手 | 待握手（主口侧） | `grant_q`≠GRANT_NONE | §8 |
| 原生请求握手，AR/AW/W VALID 已拉高，READY=0 | AXI 待握手 | `axim_busy_q`=1 | `soc_cpu_axi_master.sv:58` |
| AR/AW 已握手，R/B 未回 | AXI outstanding | `axim_busy_q`=1 | `soc_cpu_axi_master.sv:47-48,72-75` |
| R/B 已握手，响应还没交给 i2axi 或 D 侧 | 响应待握手 | `axim_rsp_q`=1 | `soc_cpu_axi_master.sv:27,56` |
| 两次读都完成，64 位响应还没交给 I-Cache | 响应待握手 | `i_rsp_valid_q`=1 | §8 |
| I-Cache 已收到响应，还没交给 fetch | 上游响应待握手 | `ic_idle`=0（`used_q`≠0） | `pipelined_icache.sv:118` |

- **同一拍边界：** 上游请求在第 T 拍握手时，router 寄存器在 T+1 才变化，所以第 T 拍 `router_idle` 可能仍为 1；但这一拍请求方处在 Send/FillSend，`ic_idle`/`dc_idle` 必为 0。反过来，响应在第 T 拍被 I-Cache 握手时，I-Cache 在 T+1 才回到 Idle（填充时还可能进入下一拍的 FillSend），所以 `ic_idle` 和 `router_idle` 中至少一项在每一拍为 0，中间没有空隙。
- **Drain 期间不接新请求：** `allow_new = state_q==Run && !sync_i`，Drain/Maintain/Finish 中 `i_ready_o` 和非 CSR 的 `d_ready_o` 恒为 0，I-Cache/D-Cache 的 `req_valid_i` 也被同一信号屏蔽（`cache_frontend_native.sv:83,115-116,124,135`）。已经被 I-Cache 接受的填充会在 Drain 中**继续发完剩余拍**，这是正常行为，router 必须照常服务。

### 6.4 断言 A-COVER（修订）

原文"Drain 状态里任何一拍都不能出现 `mi_valid_o`、`md_valid_o` 或 AXI VALID"是**错的**：Drain 正是用来等已接受的填充做完的，那时这些 VALID 合法出现。改为三条：

| 编号 | 断言 |
|---|---|
| A-COVER-1 | `state_q` 为 Maintain 或 Finish 的每一拍：`router_idle`=1，`mi_valid_o`=`md_valid_o`=0，所有 AXI VALID=0 |
| A-COVER-2 | `state_q`≠Run 的每一拍：`i_ready_o`=0，且（非 CSR 时）`d_ready_o`=0 |
| A-COVER-3 | Drain→Maintain 这一拍：`ic_idle && dc_idle && ram_sync && router_idle` 全为 1 |

C1 单元测试平台检查 A-IDLE；C3 集成测试平台检查 A-IDLE 和 A-COVER-1/2/3。

## 7. FENCE.I（以及 FENCE）的同步语义

现有流程按顺序是（C0 修订 2 补全第 1 步）：

1. **冲刷和停取指：** FENCE.I 第一次到达 WB 槽 0（`fence_start`），CPU 立即冲刷 fetch 并重定向到 `pc+4`（`cpu.sv:531-533`）；同时 FENCE.I 在 WB 期间 `serial_live`=1，`stop_fetch`=1，fetch 不再发新请求（`cpu.sv:518,562`）。冲刷前已被 I-Cache 接受的取指请求不会取消，`fetch_unit` 把它们标记为 discard，响应回来后丢弃（`fetch_unit.sv:2-3,98-100`）；
2. 下一拍 FENCE.I 置 `sync_o`（`cpu.sv:342-343`）；
3. `cache_frontend` 中 `s_sync_i = sync_i && drained_o`，即 store buffer 为空，且没有 posted write 在等后端应答（`cache_frontend.sv:58-60`）；
4. `cache_frontend_native` 收到 `s_sync_i` 后**从 Run 进入 Drain**，此后不接新请求（§6.3）；**从 Drain 进入 Maintain** 的条件是 `ic_idle && dc_idle && mem_sync_i`，本设计中 `mem_sync_i = ram_sync && router_idle`（原文把这一条写成了"进入 Drain 的条件"，已更正）；
5. Maintain：I-Cache 全部失效；D-Cache 不失效，因为它是写穿透，DDR 中的数据已经是最新的；
6. Finish：回 `sync_o`，FENCE.I 完成并退休，`serial_live` 落下，fetch 从 `pc+4` 开始发新请求。

保证和前提：
- **旧响应不会被使用：** 冲刷前已接受的取指在第 1 步被标记 discard；第 1 步到第 6 步之间 fetch 不发新请求；第 4 步要求 `ic_idle`，所以这些旧请求（包括可能正在进行的 DDR 行填充）都在 Maintain 之前做完并被丢弃。第 5 步之后的第一次取指一定是 miss，从 DDR 重新读。
- **正在填充的行：** 冲刷时正在进行的 DDR 行填充不取消，在 Drain 中做完、写入 I-Cache，随后在 Maintain 中被全部失效。
- 第 5 步之后的第一次取指 miss，一定排在 FENCE.I 之前所有 DDR 写的 B 响应之后。依据是 DDR 写要等 B 才算完成（posted write 由 `drained_o` 覆盖），并且主口和桥都串行。
- 唯一剩下的硬件假设是：**HMIC 返回 B 之后，再读同一地址一定能读到新值**。这一点在 D3 上实板实测；在那之前，RTL 仿真用的行为级 DDR 按这一假设建模，并在测试结果里注明。
- FENCE 和 FENCE.I 走同一条路径，现有代码中 FENCE 同样会让 I-Cache 失效，本设计不改变这一点。

## 8. 请求的生命周期（I 侧）

i2axi 是 `soc_cpu_axi_master` 原生端口上的请求方（§2.2），下面的"原生读"指 `n_valid_i && n_ready_o` 握手，AR/R 握手在主口内部完成。

```
I_IDLE --mi_valid&&mi_ready--> I_RD0 (锁存 id、addr；申请仲裁)
I_RD0  --grant 得到, 原生读(addr) 握手--> I_W0 --原生响应握手--> 存 word0、err0=n_error
       --原生读(addr+4) 握手--> I_W1 --原生响应握手--> 存 word1、err1=n_error，置 i_rsp_valid_q → I_RSP
I_RSP  --mi_valid_i && mi_ready_o--> I_IDLE (放开仲裁)
```

- 冲刷不影响这个状态机：已经接受的请求一定走完整个流程，被冲刷的响应由 `fetch_unit` 的 discard 机制丢弃。
- I-Cache 在消费完上一笔响应之前不会发下一笔请求，因此 I 侧**同一时刻最多 1 笔**。行填充的 4 拍是 4 笔独立请求，每拍之间仲裁会放开。
- 仲裁从 I_RD0 一直保持到 I_RSP 结束；D 侧在这期间排队等待。I_RSP 不会无限期占用仲裁：I-Cache 在 Wait/FillWait 中 `mem_ready_o` 恒为 1（`pipelined_icache.sv:116`）。
- 背压：router 对 I-Cache 的 `mi_ready_i` 在 I_IDLE 且没有 RAM/本地错误请求在途时为 1（目标是 RAM 时还要 RAM I 口 ready），与仲裁无关：请求先锁存，在 I_RD0 中等仲裁（C1 实现时更正，原文"且仲裁可授权"与上面的状态图矛盾）；i2axi 对主口响应的 ready 只在 I_W0/I_W1 为 1。

## 9. AXI 仲裁、ID 路由和错误响应的断言

仿真断言，C1 单元测试和 C3 集成测试都要打开：

| 编号 | 断言 |
|---|---|
| A-ONE | AXI 主口同一时刻最多 1 笔事务；I 侧最多 1 笔；D 侧最多 1 笔 |
| A-ID | R/B 返回的 ID 等于发起时锁存的 `{src, id}`。src=1 表示 I，src=0 表示 D。`soc_cpu_axi_master` 的 `m_arid/m_awid` 由 `{1'b0, owner_q}` 改为 `{src_q, owner_q}`（§3 第 2 行） |
| A-ROUTE | 主口响应只交给锁存的源，另一侧在同一拍不能出现响应 valid |
| A-HOLD | I 和 D 的响应从 valid 拉高到被消费期间，data、err、id 都不变；请求在待握手期间 addr、id、write、mask、data 都不变 |
| A-PAIR | 只有两次读都完成后，`i_rsp_valid_q` 才能置位；两次读的地址必须是 `addr` 和 `addr+4`，并且同属一个 8 B 块 |
| A-ERR | 见下面的 `err[1:0]` 对应表；D 侧 `md_error_i` 等于 `BRESP!=OKAY`（写）或 `RRESP!=OKAY \|\| !RLAST`（读），沿用 `soc_cpu_axi_master.sv:72,75` |
| A-FAIR | I 和 D 同时请求时，按上一次授权的反方向授权：同一方不能在对方等待时连续两次得到授权 |
| A-IDLE | 见 §6.2 |
| A-OFF | `DdrExecEnable=0` 时，router 不会产生任何 I 侧 AXI 事务 |
| A-COVER-1/2/3 | 见 §6.4 |

**`err[1:0]` 和两次读的对应关系（C0 修订 2：与主口现有判定统一）。** I 请求地址为 A，按 8 B 对齐：

| 位 | 对应的数据 | 来源 | 置 1 的条件 |
|---|---|---|---|
| `mi_data_i[31:0]` / `mi_error_i[0]` | 地址 A 的字，也就是低位指令 | 第 1 次原生读（ARADDR=A）的 `n_error_o` | 这次 AXI 读的 `RRESP!=2'b00`（SLVERR、DECERR，以及本系统不应出现的 EXOKAY），或 `RLAST`≠1 |
| `mi_data_i[63:32]` / `mi_error_i[1]` | 地址 A+4 的字，也就是高位指令 | 第 2 次原生读（ARADDR=A+4）的 `n_error_o` | 同上，只看第 2 次读自己的 R 响应 |

- 原文写的"SLVERR 或 DECERR"漏掉了 EXOKAY，与主口 `err_q <= m_rresp != 2'b00 || !m_rlast`（`soc_cpu_axi_master.sv:75`）不一致，已统一。
- 两次读**互相独立**：第 1 次出错时照样发第 2 次，两个错误位分别锁存，不会互相覆盖或合并。出错那个字的数据位清零（i2axi 自己的约束；下游不使用出错字的数据）。
- 下游语义沿用现有逻辑，不改：
  - `fetch_unit` 按字取用错误位：低位字用 `rsp_error_i[0]`，高位字用 `rsp_error_i[1]`（`fetch_unit.sv:81,89`）。只有真正被执行的那个字出错，才报取指错误（cause 1，tval 等于该字的 PC）。
  - I-Cache 填充时，只要任意一拍的任意一个错误位为 1，这一行就不写 valid；被访问那一拍的两个错误位原样交给 fetch（`pipelined_icache.sv:145,268,273`）。
- 定向测试 T6 分别注入三种情况：只有第 1 次读出错、只有第 2 次读出错、两次都出错。每种情况分别让 A 和 A+4 作为被执行的指令，检查 cause、tval，以及这一行是否保持无效。

## 10. 容量、延迟和暂定配置

- 设备树内存、`IExecLimit` 和 `DdrCacheLimit` 都暂定为 0xC000_0000 起的 256 MiB。在 D3 完成 DDR 容量和地址别名测试之前，**代码注释和提交信息都要标明"暂定"**。
- 延迟风险：每条 32 B 行需要 8 次 DDR 事务（I 侧 4 拍，每拍 2 次读；D 侧 8 次读），一次 miss 的代价约 8×L。L 是单次 DDR 往返的 CPU 周期数，目前 **UNKNOWN**，按结构估计 40–70。D3 用 `mcycle` 实测。如果 L 超过约 80 个周期、内核启动慢到不可接受，就启动可选阶段 C4：桥一次返回整条 256 位行。

## 11. 定向测试（C1 单元测试 / C3 CPU 级）

| 编号 | 场景 | 判据 |
|---|---|---|
| T1 | 向 DDR 写入指令序列，执行 FENCE.I，再跳过去执行 | 执行的是新指令；Spike 差分一致 |
| T2 | 先执行旧代码让它进入 I-Cache，再改写同一地址，FENCE.I 后执行 | 执行的是新代码，旧行已失效 |
| T3 | DDR 行填充期间发生分支重定向（被冲刷的请求还在途） | 被冲刷的响应被丢弃，之后的取指不使用旧数据；A-HOLD 和 A-ONE 成立 |
| T4 | DDR 的 store 紧跟这一行的取指 miss（不带 FENCE.I，只检查总线顺序） | AXI 上 B 响应一定先于这一行的 AR |
| T5 | I 和 D 同时 miss，地址相同或不同 | 授权顺序满足 A-FAIR，没有死锁 |
| T6 | 错误注入：只错一个字、两个字都错、被访问的字出错 | 被访问的字出错时报取指错误（cause 1）；只是相邻字出错时，这一行不置 valid |
| T7 | 参数全部关闭 | rv32ui/um、control-case、CoreMark RTL 短测周期数与改动前完全一致 |
| T8 | DDR 行填充进行到第 1–3 拍时，执行 FENCE.I（冲刷前已接受的取指还在途），FENCE.I 之后紧跟的指令所在行在填充前后被 D 侧改写 | 填充在 Drain 中做完；Maintain 前 `router_idle`=1；FENCE.I 之后执行的是新指令；A-COVER-1/2/3 成立 |

## 12. 可执行的验收标准（C0 修订 2）

以下全部满足才算 C1 单元测试通过；C3 集成测试复用其中的断言和计数门槛。任何一条断言触发、记分板不一致或看门狗超时都判 FAIL，不允许为了通过而放宽门槛或修改监视器。

### 12.1 C1 单元测试平台（`tb_cpu_mem_router`）

| 项目 | 激励 | 判据（全部要满足） |
|---|---|---|
| 随机背压 | 主口 AXI 从设备 5 个通道的 READY 各自随机（每拍为 1 的概率在 {1.0, 0.5, 0.2} 中按种子选取），R/B 响应延迟随机 0–40 拍；I-Cache 侧响应 ready 和 D 侧响应 ready 也各自随机 | 至少 10 个种子；每个种子至少 5000 笔 I 请求和 5000 笔 D 请求（其中写至少 2000 笔）完成 |
| 记分板 | 参考模型按授权顺序执行每一笔访问，存储器为行为级 DDR | I 响应的 64 位数据、err[1:0]、id 与参考模型逐笔一致；D 响应的数据、error、owner 逐笔一致；数量一致，0 丢失、0 重复 |
| 锁存 ID / 路由 | ID 由测试平台随机给出 | A-ID、A-ROUTE 全程 0 次触发；每个 I id（0/1）和每个 D owner 值都至少出现 100 次 |
| 响应稳定 | 响应侧随机反压 | A-HOLD 全程 0 次触发；"响应 valid 且 ready=0 持续 ≥3 拍"的事件 I、D 各至少 200 次 |
| 公平性 | 同时请求比例 ≥30% 的模式 | A-FAIR 0 次触发；"I、D 同一拍都在等授权"的事件至少 1000 次；任一方从开始等待到获得授权，中间最多插入对方 1 笔事务（逐笔测量，最大值必须 ≤1） |
| 无死锁 | 全部模式 | 看门狗：任何一笔请求从 VALID 拉高到握手不超过 2000 拍，从握手到响应被消费不超过 4000 拍；测试结束时 `router_idle`=1 |
| 错误注入 | 第 1 次读错、第 2 次读错、两次都错、`RLAST`=0、EXOKAY；D 读错、D 写 BRESP 错 | 每类至少 50 次；err[1:0] 与注入位置逐位一致（A-ERR），不出现错误位串到另一次读；出错后下一笔正常访问结果正确 |
| 一笔在途 | 全部模式 | A-ONE、A-PAIR、A-IDLE 0 次触发 |
| 关闭参数 | `DdrExecEnable=0` | A-OFF 0 次触发；在同一组种子下 D 侧事务序列（地址、数据、顺序）与不接 router 时逐笔相同 |

### 12.2 C3 CPU 级（`cpu_subsys` 集成）

| 项目 | 判据 |
|---|---|
| T1–T6、T8 | 各自判据成立；能和 Spike 比对的程序（T1、T2、T8）逐条退休记录一致 |
| 随机背压 | T1、T2、T3、T8 每个至少 5 个种子打开 DDR 侧随机背压，全部通过 |
| A-COVER-1/2/3、A-IDLE | 全部程序、全部种子 0 次触发 |
| T7（参数关闭） | rv32ui/um、control-case、CoreMark RTL 短测周期数和架构流 SHA 与改动前完全一致 |

结果按仿真层级单独报告，不代表综合、PDS 或实板结论；HMIC 写后读一致性仍是 D3 实板验证项（§4、§7）。

## 13. C1 实现说明（2026-10-27）

- RTL：`rtl/soc/cpu_mem_router.sv`（内含一份 `soc_cpu_axi_master`）。`soc_cpu_axi_master` 新增 `n_src_i`/`n_src_o`（ID 最高位，0=D、1=I）和 `idle_o`（`!busy_q && !rsp_q`）；只用 D 的实例把 `n_src_i` 接 0，此时生成的 AXI 信号与改动前相同。
- 仲裁状态 `grant_q` 有三个值：GrantNone、GrantI（从 I 的第 1 次原生读握手到 64 位响应被消费）、GrantD（从 D 请求握手到 D 响应被消费）。GrantD 不阻挡 D 自己，只用于 `router_idle` 和路由断言；I 不在 I_RD0/I_RD1 时，D 的 `d_ready_o` 等于主口的 `n_ready_o`，与直连主口逐拍相同（A-OFF 测试用 D 踪迹哈希比对）。
- I 侧 RAM 路径：组合直通到 RAM I 口，只多一个"在途"标志（`i_out_q`）阻止第二笔；它不进入 `router_idle`，由 `ic_idle` 和 `ram_sync` 覆盖（§6.3）。
- 测试：`scripts/run_router.py`，测试平台 `tb/linux/tb_cpu_mem_router.sv`（三个顶层：`tb_cpu_mem_router` 开、`_off` 关、`_direct` 直连参考）。

**与 §12.1 的偏差（如实记录，待评审）：**
1. **`RLAST`=0（已关闭，改为负向测试，2026-10-27）。** 设计约定：LEN=0 的读收到 RLAST=0 是从设备违反协议，系统**按 fail-stop 处理，不承诺恢复**。依据：
   - 片上不会产生：`soc_axi_fabric` 和 `soc_ddr_bridge` 对上游的 RLAST 恒接 1（`soc_axi_fabric.sv:64`、`soc_ddr_bridge.sv:65`），二者对各自下游的 RLAST=0 也都 `$fatal`（`FABRIC_DDR_RID_RLAST`、`DDRB_RLAST`）；
   - 仿真：`soc_cpu_axi_master` 的现有断言 `AXIM_RID_OR_RLAST` 在 R 握手那一拍停机，断言保持原样。
   
   负向测试 `scripts/run_router_rlast0.py`：分别在 I 第 1 个字、I 第 2 个字、D 读三种响应的第 1 次和第 37 次注入 RLAST=0（RRESP=OKAY），共 6 例。判据：仿真恰好以 `AXIM_RID_OR_RLAST` 一次 fatal 结束；时间是注入响应出现后的下一拍，即它的握手拍；之前记分板没有任何错误；被注入的响应的 ID 最高位和地址与预期来源一致。6 例全部符合。
   
   验收边界：RLAST=0 只验证"被检出并停机，归属正确"。停机之后的错误位传递和 router 恢复**不在验收范围内**。综合后的硬件里没有断言，此时 `err_q` 包含 `!RLAST`，这次读会作为错误交给原请求方，事务照常完成（`r_done` 不依赖 RLAST）——这一点只有源码依据，没有仿真证据，也不作为设计承诺。
2. **"5 个通道的 READY 随机"** 中，R、B 两个通道的 READY 由主口驱动（`m_rready`/`m_bready`，现有逻辑），从设备侧不能随机。测试平台随机的是 AR/AW/W 的 READY（每拍概率按种子从 {100, 50, 20}% 中选）和 R/B 的 VALID 延迟（0–40 拍）；上游 I、D 的响应 ready 每拍随机（按种子取 60% 或 30%）。
3. **A-FAIR 的判定**比 §12.1 更严：除"等待期间最多插入对方 1 笔"外，测试平台在每个"同一拍双方都在请求"的决策点检查授权必须给上一次没得到的一方，并要求每种子至少 200 个这样的决策点（为制造平局，D 主设备有 40% 的请求在 I 开始等仲裁的那一拍发出）。
4. **变异测试**（不是 §12.1 的要求，用来确认检查有效）：7 个人为改坏的 router（错误位对调、出错字不清零、两次错误合并、I 绝对优先、D 绝对优先、`router_idle` 漏掉主口状态、两次读之间放开仲裁）全部被测试平台或 RTL 断言检出。

## 14. C2 实现说明（2026-10-27）

- 参数（`cache_frontend_native`，经 `cache_frontend` 透传）：`IExecBase/IExecLimit`（第二个可执行区间：取指不再报错，整行在区间内时可进 I-Cache）、`DdrCacheBase/DdrCacheLimit`（第二个 D 可缓存区间，同时作用于 `dcacheable` 和 FastHit 分类用的 `kcacheable`）。
- 边界约定：
  - 两个区间都是闭开区间 [Base, Limit)；Base 和 Limit 都必须 32 B 对齐，Base < Limit；
  - `Limit = 0` 表示关闭（默认）。关闭时新增的项是常量 0，逻辑与改动前相同；Base 不为 0 而 Limit 为 0 视为配置错误；
  - 区间可以表示的最高地址是 0xFFFF_FFE0（Limit 是 32 位）；
  - 两个区间都不得与 [RamBase, RamLimit) 重叠；IExec 与 DdrCache 之间允许重叠（Linux 顶层二者相同）；
  - Uncached 窗口仍然从任何可缓存区间中挖掉与它相交的行；
  - 取指：地址 8 B 对齐，且 `addr+8 ≤ IExecLimit` 时才接受；可缓存要求整行在区间内。
  - 以上配置约束由仿真断言在时间 0 检查（`C2_IEXEC_RANGE`、`C2_DDRCACHE_RANGE`、`C2_*_OVERLAPS_RAM`、`C2_*_BASE_WITHOUT_LIMIT`）；综合时不检查。
- 写：DDR 区间内的写仍是阻塞的写穿透。posted write 只对 store buffer 的排空生效，而 store buffer 只覆盖 RAM（`store_buffer` 的 Base/Limit 仍是 RamBase/RamLimit）。
- tag 是完整的地址高位（`TagBits = 32-LineBits-SetBits`），DDR 行和 RAM 行不会混淆。
- 测试：`scripts/run_cache_regions.py`，测试平台 `tb/linux/tb_cache_regions.sv`。

## 15. C3 集成说明（2026-10-27）

- `cpu_subsys` 新增参数 `DdrExecEnable`、`IExecBase/IExecLimit`、`DdrCacheBase/DdrCacheLimit`、`AtomicA`、`PrivU`，默认全部关闭。
  - `cpu_mem_router` 取代原来直接实例化的 `soc_cpu_axi_master`：I-Cache 后端经 router，RAM 取指直通 RAM I 口；
  - `mem_sync_i = ram_sync && router_idle`；
  - IExec 只在 `DdrExecEnable=1` 时传给 cache；
  - `d_drained_i` 仍接真实的 `cache_frontend.drained_o`。
- 测试：`scripts/run_cpu_ddr.py`，测试平台 `tb/linux/tb_cpu_ddr.sv`，程序 `tb/linux/ddr_exec.S`（与 Spike 比对）和 `tb/linux/ddr_poison.S`（RTL 自检）。固件由 `scripts/build_ddr_firmware.py` 和 `tb/linux/ddr.ld` 生成。`compare_iss.py` 新增 `--mem`，默认值不变。
- §12.2 对照：

| 项 | 证据 |
|---|---|
| T1 新写区域 FENCE.I 后执行 | `ddr_exec.S` 第 6 段，自检通过，Spike 一致 |
| T2 已缓存行改写后 FENCE.I | 第 5 段 |
| T3 行填充中重定向 | 每次运行 `redirect_during_fill` 6–13 次，Spike 一致 |
| T4 DDR store 后取指 miss 的总线顺序 | 从设备检查"有事务在途时不得出现新的 AR/AW/W"，全程 0 次违例 |
| T5 I/D 同时请求 | 每次 exec 运行 `id_ties` 12 次 |
| T6 字级错误 | `ddr_poison.S` a–f，自检通过；整行被错误字污染时重新填充（`line_8400_reads` ≥ 57） |
| T7 参数关闭 | G2c：2,402,053 周期、2,475,630 条、SHA `992ab584…`、AXI 事务 3,504 次，与 AXI-B1 记录相同 |
| T8 行填充途中 FENCE.I | 每次 exec 运行 `fence_during_fill` 2 次，被改写的那一行每次都执行到新指令 |
| 随机背压 | exec 5 个种子（ready 50%/20%，延迟 0–40），exec_atomic 和 poison 各 1 个 |
| A-COVER-1/2/3、A-IDLE | 全部运行 0 次触发 |

- **发现（不是缺陷）**：在当前 Cache 结构下，`router_idle` 不是 Drain→Maintain 的决定性条件。所有运行中，"Drain 期间其他条件都满足而 `router_idle`=0"的拍数都是 0（`router_idle_decisive=0`），并且把 `router_idle` 从 `mem_sync` 中去掉的变异照样通过全部测试。原因是 router 里的每笔事务都对应 I-Cache 或 D-Cache 的一笔未完成请求（§6.3），所以 `ic_idle && dc_idle` 已经蕴含 router 空闲。保留它作为防御：以后加入不经过 Cache 的主设备（例如 posted 桥）时，它才会起作用。
- 未做：G3（需要 NPU 网络数据的 DDR 预载镜像，Linux 顶层不含 NPU）；PDS。

## 16. 突发读配置（`BurstRead=1`，2026-10-29，`docs/linux/BURST_DESIGN.md`）

参数为 0 时本文以上各节不变（等价证据见 `BURST_DESIGN.md` §8）。参数为 1 时，DDR 窗口内的 Cache 行填充是一笔 AXI INCR 突发（`ARLEN=7`、`ARSIZE=2`、行对齐），下列条款改写：

- **§2.2 宽度转换**：I 侧整行突发的 8 拍按 `{第 2p+1 拍, 第 2p 拍}` 拼成第 p 个 64 位响应（p=0..3），每个半字一个错误位；单拍 I 读（例如 Uncached 窗口）仍是 A、A+4 两笔。
- **§2.3 仲裁（K3）**：一笔 = 一整行。I 突发从 AR 握手持有授权到第 4 个 64 位响应被消费；D 突发持有到标记 `last` 的响应被消费（`cpu_mem_router.sv` 中 `d_rsp_fire && a_last`）。A-FAIR 按笔计数的判据不变（`tb_cpu_mem_router_burst` 10 个种子 `max_inserted` 均为 1/1），但对方的最长等待从一个 32 位读变成一整行。
- **§9 断言（K4）**：A-ONE 的 I 侧计数在突发时以第 4 个响应为结束（`ui_rsp_end`）；`ROUTER_A_ROUTE_I` 允许主口在 `IRspB` 期间保持下一拍；新增 `ROUTER_BURST_ALIGN`、`ROUTER_BURST_NOT_DDR`、`ROUTER_D_BURST_SHAPE`、`ROUTER_BURST_LAST_MISSING/_EARLY`。A-PAIR 对突发改由测试平台检查（同一突发内第 2p、2p+1 拍）。
- **§6.3 覆盖表（K5）**：新增一行：主口补拍阶段（`pad_q=1`）由 `axim_busy_q=1` 覆盖；router 的 `IRdB/IWB0/IWB1/IRspB` 都不是 `IIdle`，由 `router_idle` 的原定义覆盖。Cache 在突发期间停在 `FillWait`，`ic_idle`/`dc_idle` 为 0。
- **§13 RLAST**：仍按 fail-stop 处理；主口对提前或缺失的 RLAST 本地补出错误响应，只保证硬件不停在等待状态，不构成恢复承诺。
