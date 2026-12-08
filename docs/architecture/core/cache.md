# I/D Cache 子系统技术设计

<a id="design"></a>

**状态：生产 `PLANNED / OPEN`；T069 隔离候选已实现并完成本地功能/物理验证，未晋升。** 下文保留 C14/T057 原设计输入，生产 CPU 仍无 Cache。2026-10-19 用户授权的 Cache V1 具体冻结边界以 [T069 契约](../../../specs/003-cpu-architecture/contracts/cache-v1.md) 为准，候选源码 `output/CACHE_V1/rtl/cache/`，不覆盖原生产或无 Cache PDS。候选 I4KiB/D2KiB、2way、32B line，取代下文16B/容量建议；本轮范围/原始证据见 `docs/evidence/cache-v1/20261019-01/`，正式6000板验及DDR/NPU仍未运行。

## T069 候选周期与集成

`native_cache` 两份实例各自保存请求/身份和响应。接受沿同步读两way data，下一沿Lookup命中后登记Response；响应背压期间保持。读miss先失效victim，再逐beat FillSend/FillWait，所有beat均成功才写tag/valid；任意错误保留无效，响应只保留请求beat的原始error位，邻近beat错误不制造请求fault。D store无posted队列，等backing成功后将登记的旧word与byte mask合并，再整word写回命中way；miss不分配。所有metadata/data数组不复位，仅valid/控制复位。ADS初次逐byte写被识别为多写口，最终整word模板实际映射DRM，保留失败原始记录。

`cache_frontend` 在CPU与原RAM/诊断解码器之间，分别保存I和D身份。两条backing端口保留，真实`pango_exec_ram`继续负责共享物理RAM的同row冲突仲裁。同步状态Run→Drain→Maintain→Finish；停止新接受但不阻塞旧响应，等缓存与backing排空后扫描失效，再给CPU注册完成。原CPU同一个sync覆盖FENCE/FENCE.I，故保守地都全局失效I；Linux配置（FenceDrainOnly=1）中FENCE只等`drained_o`，只有FENCE.I走sync（Linux在MMIO、锁、原子操作中频繁执行FENCE，每次全局失效I会使内核慢约千倍）。命令MMIO位于原诊断aperture未实现的0x40000100页，完整ABI见契约。

`cache_exec_ram`仅组合缓存与真实RAM用于整核/ISS定向测试；物理板顶层仍保留原bench_io、UART、HDMI、PLL、按键和LED。`CACHE_ENABLE=0`静态旁路不增加请求/响应延迟。普通内存完整line检查和可配置uncached hole位于frontend；未分配实际DDR/NPU地址，也不占用现有栈空间冒充共享缓冲区。

最终独立工程 `C:/Project/PDS/riscvcpu/cache_v1/final/cache_v1.pds`；父目录旧工程只保留尝试证据。100MHz新鲜全流程与网表原6000镜像启动、仅INIT换短镜像的完整CRC/报告均通过；未回标SDF，时序依据独立STA。RTL原厂RAM两模式完整退休相同；最终IRQ/异常/Owner/控制、ON/OFF各49适用ISA/ISS、叶级随机独立byte oracle与故意错误mask负例均通过。不能把这些结论扩大成完整6000实板或真实DDR验证。

已测性能明确退化：真实片内RAM同镜像计时253798→491049周期；额外12周期/随机背压模型2662813→737413周期。前者原生RAM可每拍供给，初版blocking Cache读hit需要接受、Lookup、Response/回收，且FENCE保守失效I；后者缓存复用减少外部访问，收益大于额外hit延迟。后续若优化优先无Cache片内旁路/DDR选择，或另立流水hit请求周转候选；本轮不为片内跑分扩改已验证CPU。

- 正式入口：[C14/T057 Cache/DMA 一致性契约](../../../specs/003-cpu-architecture/contracts/core.md#soc-memory-next)
- SoC 互联边界：[IC01–IC11](../../../specs/005-soc-v1-preparation/contracts/interconnect.md)
- 当前 CPU 总览：[访存与平台存储](../../CPU_ARCHITECTURE.md#memory)
- 当前 native RAM：[pango_exec_ram](../../architecture/platform/pango_exec_ram.md#design)

## 1. 目标、范围和设计原则

Cache 子系统要在不改变 CPU 接受、响应、完成、退休和 Owner 年龄语义的前提下，为 normal memory 提供 I-Cache 和 D-Cache。设备地址、不可缓存地址、取指错误和未映射访问必须在属性检查后绕过 Cache 或本地返回错误；不能用 PC、CoreMark 地址或实时预测结果推测属性。

本设计覆盖：

1. I/D 两路独立请求、查找、回填、响应保持和取消排空；
2. line/tag/valid/替换元数据及同步 Vendor RAM 的映射边界；
3. D-cache 的 byte mask、自然对齐、write-through 初始策略和 store 单次副作用；
4. miss/fill 错误、flush、warm reset 和 FENCE.I 的可见性顺序；
5. 后续 DDR/AXI/DMA 接入所需的身份、背压和非一致性维护接口。

本设计不冻结 MMU、Sv32、AXI ID 宽度、DDR PHY、DMA 硬件一致性、原子指令或 Linux ABI。当前建议先做单在途、无脏位的 Cache 基线；任何增加多在途、write-back、预取或硬件一致性的变更都必须另立决策和验证范围。

## 2. 总体结构

```mermaid
flowchart LR
    CPU_I[CPU native I64] --> ATTR_I[I 属性/范围检查]
    CPU_D[CPU native D32] --> ATTR_D[D 属性/范围/对齐检查]
    ATTR_I --> IC[I-Cache]
    ATTR_D --> DC[D-Cache]
    ATTR_I --> IB[I bypass/error]
    ATTR_D --> DB[D bypass/MMIO/error]
    IC --> IM[I fill adapter]
    DC --> DM[D fill/store adapter]
    IM --> MEM[系统存储互联]
    DM --> MEM
    IB --> MEM
    DB --> MEM
    MAINT[quiesce / sync / FENCE.I] --> IC
    MAINT --> DC
```

属性检查位于 Cache 之前，Cache 不负责判断设备副作用。I/D 的请求槽、响应槽和错误状态独立；系统互联可以在下游合并它们，但必须保存来源、CPU ID/Owner、原地址、访问大小和 fill beat，不能用回收后的 CPU Owner 路由迟到返回。

## 3. 地址属性与初始配置

所有区域使用半开区间 `[base, base + size)`，先检查完整访问覆盖和加法溢出，再决定 Cache、bypass 或 error。建议的第一版属性表如下，地址和容量仍由 T057 评审冻结：

| 区域 | 初始属性 | I 访问 | D 访问 | 维护要求 |
|---|---|---|---|---|
| 当前共享执行 RAM `0x8000_0000–0x8000_8000` | normal、R/W/X、初始 uncached 兼容 | 走当前 native RAM；Cache 版本需显式切换 | 走当前 native RAM；保留 mailbox mask 语义 | 无 Cache 时由现有 `sync` 保证；启用 Cache 后按本文 FENCE.I 规则 |
| Boot ROM（地址 TBD） | normal、R/X、不可写 | 可缓存 | 写访问本地错误 | I invalidate 由平台启动流程完成 |
| DDR normal window（地址/大小 TBD） | normal、R/W，初始建议 uncached | 评审后启用 I-Cache | 评审后启用 D-Cache | 由 bridge 完成可见性和超时策略 |
| UART/Timer/IRQ/DMA CSR | device、non-X、不可缓存、不可预取 | 一律错误 | bypass，按设备支持的 size/mask 访问 | 不允许合并、重排或投机读 |

Cacheable 属性只能有一个来源；生成器、RTL decoder、链接脚本、固件头文件和 TB 必须使用同一份表。当前 CPU 尚无属性端口，因此在 Cache 接入前要在 CPU/SoC 适配边界增加明确的属性结果或等价的受审查解码模块。

## 4. 参数建议与地址分解

下表是用于资源和时序评估的基线候选，不是最终参数：

| 参数 | I-Cache 候选 | D-Cache 候选 | 选择理由/未决项 |
|---|---:|---:|---|
| 组相联度 | 2 ways | 2 ways | 目标两路；需用 100H DRM/LUT/时序实测确认 |
| line 大小 | 16 B（4×32-bit） | 16 B（4×32-bit） | 与当前 32-bit 数据和 64-bit I beat 对齐 |
| sets | 32 或 64 | 32 或 64 | 由容量、DRM、冲突和 Fmax 决定 |
| 在途 miss | 1 | 1 | 与当前核单 outstanding 和原生端口容易对齐 |
| 替换 | 2-way 单 bit pseudo-LRU | 2-way 单 bit pseudo-LRU | 无效 way 优先，冷启动不依赖未知替换值 |
| D 写策略 | 只读 | write-through / no-write-allocate | 第一版避免 dirty eviction；write-back 另立设计 |

对于字节地址，`byte_offset = addr[1:0]`，`word_offset = addr[3:2]`，`index = addr[3+INDEX_BITS:4]`，`tag = addr[31:4+INDEX_BITS]`。实际位宽由 `LINE_BYTES`、`SET_COUNT` 和物理地址宽度推导，禁止在上层复制常数。若未来 PA 扩展到 34 位，tag、属性和 AXI 地址必须一起扩展，不能静默截断。

## 5. CPU 侧接口契约（与当前 native 对齐）

下列信号沿用当前 CPU/SoC 的命名和语义；它们描述 Cache 接入边界，不代表当前 RTL 已有 Cache 端口。Cache 放在 CPU 与 backing 适配层之间时，CPU 侧名称映射为：

| Cache 语义 | 当前 CPU 端口 | 当前 `pango_exec_ram` 适配端口 |
|---|---|---|
| I 请求 | `i_req_valid_o`, `i_req_ready_i`, `i_req_addr_o`, `i_req_id_o` | `i_valid_i`, `i_ready_o`, `i_addr_i`, `i_id_i` |
| I 响应 | `i_rsp_valid_i`, `i_rsp_ready_o`, `i_rsp_data_i`, `i_rsp_error_i`, `i_rsp_id_i` | `i_valid_o`, `i_ready_i`, `i_data_o`, `i_error_o`, `i_id_o` |
| D 请求 | `d_req_valid_o`, `d_req_ready_i`, `d_req_addr_o`, `d_req_data_o`, `d_req_write_o`, `d_req_mask_o`, `d_req_size_o`, `d_req_owner_o` | `d_valid_i`, `d_ready_o`, `d_addr_i`, `d_data_i`, `d_write_i`, `d_mask_i`, `d_owner_i`（当前 RAM 不单独使用 `size`） |
| D 响应 | `d_rsp_valid_i`, `d_rsp_ready_o`, `d_rsp_data_i`, `d_rsp_error_i`, `d_rsp_owner_i` | `d_valid_o`, `d_ready_i`, `d_data_o`, `d_error_o`, `d_owner_o` |
| 同步 | `sync_o`, `sync_i` | `sync_i`, `sync_o` |

Cache 新增的 line/fill/属性字段只属于 Cache 与 backing 适配器的内部或扩展接口；接入 CPU 时必须保留上述 native 接受、响应和身份语义。

### 5.1 I 侧

| 方向 | 信号 | 语义 |
|---|---|---|
| 输入 | `i_valid_i`, `i_addr_i`, `i_id_i` | `i_valid_i && i_ready_o` 才接受；地址为 8-byte 对齐块地址，`i_id_i` 随请求保存 |
| 输出 | `i_ready_o` | 有请求槽、响应槽和必要 fill 资源时为 1；不能由下游组合返回形成长反馈 |
| 输出 | `i_valid_o`, `i_data_o[63:0]`, `i_error_o[1:0]`, `i_id_o` | 返回原请求的两条 32-bit word 及独立错误；`i_id_o` 必须匹配已登记请求 |
| 输入 | `i_ready_i` | `i_valid_o && i_ready_i` 才消费响应；valid 期间 data/error/id 保持 |

I-cache hit 可以在固定同步 RAM 延迟后返回。miss 必须先使 victim 无效，再按 beat 顺序完整回填；全部 beat 成功后才置 line-valid。任何 fill 错误都使该 line 保持无效，错误必须归属于原 `i_id_i`，不能交给重定向后的新 PC。

### 5.2 D 侧

| 方向 | 信号 | 语义 |
|---|---|---|
| 输入 | `d_valid_i`, `d_addr_i`, `d_data_i[31:0]`, `d_write_i`, `d_mask_i[3:0]`, `d_size_i[1:0]`, `d_owner_i[2:0]` | `d_valid_i && d_ready_o` 才接受；size=0/1/2 为 1/2/4 字节，mask 已按地址对齐；Owner 与请求一起登记 |
| 输出 | `d_ready_o` | 只表示 Cache/旁路可以接受，不表示完成；设备访问需另外通过属性和年龄门 |
| 输出 | `d_valid_o`, `d_data_o[31:0]`, `d_error_o`, `d_owner_o[2:0]` | 返回原 Owner 的 word/error；LSU 仍按原地址和 size 做提取/符号扩展 |
| 输入 | `d_ready_i` | `d_valid_o && d_ready_i` 才消费；响应被背压时全部字段保持 |

Cache 不能把 `d_owner_i` 压缩成地址或当前 slot 位置。已接受 store 的副作用只能出现一次；取消只适用于尚未接受的请求。对当前 64-bit 系统 beat，D 请求的地址仍是原字节地址，`d_size_i` 和 `d_mask_i` 由适配器转换为下游 `WSTRB`，不得让 LSU 再次移位。

### 5.3 维护与同步

当前 CPU 已有 `quiesce_i/quiescent_o` 和 `sync_i/sync_o` 方向，Cache 设计保留它们的接受/完成语义：

1. `quiesce` 停止新 I/D 接受，但继续接收已接受响应并完成排空；
2. `sync_i` 只有在旧 I 响应、D 响应、store/回写队列和 fill 全部到达定义的可见点后才产生注册的 `sync_o`；
3. FENCE.I 在 Cache 版本中还必须完成必要的 D clean/write-through 可见性和 I invalidate。初始全局 invalidate 可作为第一版，范围 invalidate 另行定义；
4. `sync_o` 不能组合依赖当前 D accept，也不能因为等待同步而停止旧 response。

## 6. Cache 状态机和数据规则

### 6.1 I-cache

建议状态为 `IDLE → LOOKUP → REFILL_REQ → REFILL_WAIT → RESP`。命中只登记原始请求身份并经过同步 RAM 延迟返回；miss 记录 `{tag,index,word_offset,i_id}`，先清 victim valid，再逐 beat 发 fill。每个 beat 的返回必须匹配当前 fill owner；不能因 redirect 释放槽位后把迟到 beat 交给后继请求。flush/错误会丢弃当前 fill 的发布资格，但仍要按下游协议排空已接受返回。

### 6.2 D-cache

第一版采用 write-through/no-write-allocate：

- load hit 从有效 word 返回；load miss 先使替换行逐 word 无效，再完整填充目标 line，成功后才返回 load；
- store hit 先完成下游 backing store，再按成功响应把对应 byte merge 到 Cache word；backing 接受边沿只能产生一次物理写；
- store miss 不分配新 line，直接走 backing；部分 store 不能把无效 word 变成有效；
- 读或写 owner 未完成时阻止冲突请求，避免同一地址的旧写尚未可见就被后继读命中；
- backing 写错误若不能证明零效果，进入平台不可恢复故障策略，不能自动重发。

**T077/T081 修订（cand/t081-a2b 起）：**

- `store_buffer`（4 项）位于 CPU 与 `cache_frontend_native` 之间，只缓存 RAM 内 store，缓存时即以 error=0 应答 CPU；RAM 外请求只在缓冲为空时直通，RAM 内 load 与缓冲项地址冲突时等待排空（pass_valid）。`drained_o` 为 FENCE/同步的可见性屏障。
- `PostedWriteHit=1`（A2）：标记为 SB 排空的 cached 写命中，在 backing 接受沿写入数据阵列并立即响应；最多一个未决 ack（`ack_pending_q`），未决期间阻止新的 backing 请求、`idle_o` 为 0，`drained_o = sb_drained && !posted_pending`。posted 写的 backing 错误为不可恢复故障（仿真断言 A2_POSTED_WRITE_ERROR）。CPU 直通写命中、写 miss 仍按上面的 write-through 规则。
- `ClassifyBypass=1`（A2b）：FastHit 的 tag 查找与 0x40000100 CSR 窗口译码使用 CPU 原始请求，以 `!n_drain`（直通）和 SB 为空分别门控；事务本身（地址寄存、数据阵列读、写数据）仍使用 SB 实际选出的请求。等价性由仿真断言 A2B_CLASSIFY_MISMATCH / A2B_CSR_CLASSIFY_MISMATCH 逐拍检查。
- 证据：wt/t081-a2b `docs/t081/A2B_RESULT.md`。

若后续选择 write-back，必须增加 dirty 位、clean/evict 状态、写回错误的原子策略和 DMA 交接规则；不得在本设计上直接改一个参数宣称兼容。

### 6.3 元数据和复位

每路至少包含 `valid`、`tag`、`data`；D-cache 另按 word 保存 valid，I-cache 只有完整 line 才有效。reset 清控制状态和 valid/word-valid，tag/data/replacement RAM 可以不清零，但未知或跨复位原始值永远没有命中资格。warm reset 只能在平台 quiesce 后执行；裸 reset 不得吞掉已接受请求或 store 副作用。

## 7. Backing 适配和身份

Cache 到系统互联的最小初始配置仍各保留一个 I/D 在途槽位：

| 通道 | 请求载荷 | 返回载荷 | 身份规则 |
|---|---|---|---|
| I fill | `valid/ready/addr/id/beat` | `valid/ready/data/error/id/beat` | 保留 CPU `i_id`，beat 由 fill 状态保存；无重排 |
| D load/fill | `valid/ready/addr/owner/beat` | `valid/ready/data/error/owner/beat` | 保留 CPU `d_owner`，不能按地址猜 Owner |
| D store | `valid/ready/addr/data/mask/owner` | `valid/ready/error/owner` | 接受后不可撤销/重发；错误按 IC05 处理 |

当前 native RAM 没有独立 beat/transaction ID，因此单在途是必要限制。若未来 AXI/DDR 允许多在途，必须显式扩大 ID、建立 outstanding 表和响应重排/取消策略，不能复用当前单槽 Owner。

## 8. 错误、取消、DMA 和一致性

- 未映射、设备取指、越界、非对齐和权限错误在发出下游请求前本地返回，保证零设备使能和正确 `cause/tval`。
- 已接受的读可以在 flush 后丢弃数据，但必须保留身份直到返回排空；已接受写不能用 flush 撤销。
- fill 的逐 beat 错误不能把半行发布为有效；旧 line 在换 tag 前先失效。
- 第一版 D-cache write-through 使已完成 store 对内存可见，但 CPU 仍可能缓存 DMA 写入的旧 word；设备写回后，CPU 读取前必须按 line 做 invalidate/同步。
- DMA 默认非一致性。CPU→DMA 交接前完成 store/clean 和屏障；DMA→CPU 完成通知后 invalidate 再读取；FENCE 和 FENCE.I 不能互相冒充 Cache clean 或 DMA 一致性。
- 设备地址永远不进入预取、line fill 或合并写路径。

## 9. 验证计划与通过条件

当前没有 Cache RTL 或 Cache 专项 TB，以下是实现前必须建立的可观察检查：

| 类别 | 最小场景 | 通过条件 |
|---|---|---|
| 协议守恒 | ready 背压、同拍消费/接受、重复/迟到响应 | 每个已接受请求最多一个 completion；字段在 valid 期间稳定 |
| I-cache | hit、两路冲突、victim、半行 fill、flush、逐 word error | 只有完整 line valid；错误和旧 ID 不泄漏到新 PC |
| D-cache | byte/half/word load/store、partial store、load/store miss | mask 一次生效；invalid word 不被 partial store 置 valid |
| 年龄/副作用 | 老 fault + 年轻 store/MMIO、store cancel、Owner 复用 | 未授权操作不产生副作用；已接受 store 不重发 |
| 同步 | FENCE、FENCE.I、自修改代码、旧响应同时到达 | `sync_o` 只在可见性和旧 I 排空后注册产生 |
| DMA/属性 | normal/device 边界、DMA 前后交接、别名地址 | 属性单一来源；设备不缓存、不预取；维护顺序可观察 |
| 物理实现 | Vendor RAM byte enable、冲突、reset 保留、100H PDS | 真实 RAM 模型、资源、时序和同镜像结果分别达标 |

建议的验证顺序是：协议模型 → Cache 叶级四态仿真 → 当前 native RAM/Vendor 模型 → CPU+独立 ISS → 系统互联/DDR → 新鲜 100H PDS。文档、命中率模型或局部 Cache TB 都不能替代后续门禁。

## 10. 未决项和实现闸门

在以下事项关闭前不创建生产 Cache RTL：

1. normal/device/不可缓存地址表及 PA 宽度；
2. 2-way、line 大小、sets、I/D 容量的 DRM/LUT/Fmax 预算；
3. write-through 基线是否足够，若采用 write-back 则补齐 dirty/evict/clean 事务；
4. FENCE.I 的全局/范围 invalidate 语义和 DMA 非一致性软件契约；
5. AXI/DDR 是否允许多在途、ID 宽度、超时和不可恢复写错误处理；
6. 真实 Vendor RAM、随机背压/错误/取消、独立 ISS 和 100H PDS 验证入口。

关闭后应把冻结参数和端口复制到 `specs/003-cpu-architecture/contracts/core.md` 或新的 Cache feature spec，再按“契约/详细设计 → RTL → 定向仿真 → 独立参考 → Vendor RAM/PDS”推进。当前文档只提供设计边界和接口草案。
