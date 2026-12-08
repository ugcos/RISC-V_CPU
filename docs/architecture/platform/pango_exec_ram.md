# pango_exec_ram — 单时钟双bank共享可执行Vendor RAM适配

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/platform/pango_exec_ram.sv](../../../rtl/platform/pango_exec_ram.sv)。
- 正式需求：FR-009 FR-010 FR-011 FR-012 FR-023；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C4 C7，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#memory)；[board_top_pg100调用关系](board_top_pg100.md#design)。

<a id="design"></a>

## 平台职责与参数

board_top_pg100.u_ram把CPU I64/D32连到真实GTP_DRM36K_E1。它不是Cache或AXI，I/D看同一可写可执行内容。Bytes默认8192、Base默认0、InitLow/InitHigh默认NONE；板实例Bytes=32768/Base=0x80000000、固件双HEX。guard只检查Bytes为2幂且>=8192、Base对齐8；不保证所有容量都已仿真/布局，64KiB等需独立资格。

Chunks=Bytes/8192；每chunk两32-bit bank，I端A口读两bank拼64，D端B口按offset[2]选一bank读写32。板32KiB有4chunk/8实例；RowBits=$clog2(Bytes/8)，物理地址使用offset[12:3]和厂商BLOCK_Y(c)区分chunk，不能把参数扩大当资源已验证。

## 数据/控制结构

~~~mermaid
flowchart LR
    I[I addr/id] --> IA[range/alignment + i_fire]
    D[D addr/data/mask/owner] --> DA[range + d_fire]
    DA --> COL[同row D写冲突]
    COL --> IA
    IA --> A[全部chunk A口条件CE 两bank]
    DA --> B[选中chunk/bank B口CE]
    A --> IQ[i_full/id/error/chunk + 64bit响应]
    B --> DQ[d_full/owner/error/chunk/bank + 32bit响应]
    IQ --> SYNC[registered sync_q]
    DQ --> SYNC
~~~

pack32把每8bit数据填36bit原语的9bit lane，parity补0；unpack32取[34:27]/[25:18]/[16:9]/[7:0]。BWEB=d_mask_i，原语DATA_WIDTH_A/B=32、DOA_REG/DOB_REG=0、两端同clk；CE接受一次才触发物理读写，ORCE恒1。不得据NORMAL_WRITE写口输出推断有效load数据。

## 地址、接受与错误

i_offset=i_addr_i-Base，d_offset=d_addr_i-Base。i_bad是低于Base/超Bytes/非8对齐；d_bad只有范围错误，D对齐/size由LSU保证。i_bad响应error两位全1；d_bad置d_error并禁止CE，不能产生部分写。错误响应data可能来自先前/第0chunk无关输出，消费者只能按error解读。

d_ready_o=!rst && (!d_full_q || d_ready_i)，d_fire=d_valid_i&&d_ready_o。collision要求本拍有效D写、I/D地址都合法且offset[31:3]相同；I ready相同一槽空间条件再!collision。D优先仅对尚未accept的I，已登记I旧输出不能被当作新PC/ID响应。

| 沿前条件 | 接受与存储动作 | 沿后响应 |
|---|---|---|
| I读且空间足够，无冲突 | 两bank A口CE | i_full=1、保存id/error/chunk，拼64数据 |
| D读/写且空间足够 | 一个B口CE，写时byte mask | d_full=1、保存owner/error/bank/chunk |
| 同row I读+D写 | D可accept，I ready=0 | D写完成；I需重试，无伪I返回 |
| rsp ready=0且full=1 | 同方向不再accept，CE保持 | 原identity和读输出稳定 |
| 旧rsp ready=1且新req有效 | 旧响应消费同时新accept | 同沿clear full后新accept再次置full，容量仍1 |

## 同步完成和复位

i_full_q/d_full_q、id/owner/error、选择bank/chunk是状态；数据在原语输出，不另复制fabric full data寄存。sync_q在E沿登记sync_i && !i_full_q && !d_full_q && !i_fire && !d_fire；即使旧full恰在E消费，仍需下一干净采样沿，避免组合Daccept→sync ack→retire→kill回路。sync_o=sync_q&&!rst。

rst同步清full/选择/metadata/sync，原语输出reset不等于清阵列；热复位必须先quiesce。接受请求与相应响应至少跨采样沿，不能零延迟直通。平台无存储排序队列、ECC恢复或可重试写错误机制。

## 测试与资格

tb_exec_ram检查双bank初始化/byte enable/CE保持/冲突；tb_exec_ram32独立HEX字面期望遍历4096行、8DRM/错误/mask/背压/代码写后可见；tb_lsu_vendor_turnover检查LSU与物理RAM身份和交接。当前T048板包的镜像/报告身份与引脚实物核验仍分开，不能从源实例数直接授物理资源或板验资格。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module pango_exec_ram #(
  parameter integer Bytes=8192,
  parameter logic [31:0] Base=0,
  parameter InitLow="NONE", InitHigh="NONE"
)(
  input wire clk_i,rst_i,
  input wire i_valid_i,
  output wire i_ready_o,
  input wire [31:0] i_addr_i,
  input wire i_id_i,
  output wire i_valid_o,
  input wire i_ready_i,
  output wire [63:0] i_data_o,
  output wire [1:0] i_error_o,
  output wire i_id_o,
  input wire d_valid_i,
  output wire d_ready_o,
  input wire [31:0] d_addr_i,d_data_i,
  input wire d_write_i,
  input wire [3:0] d_mask_i,
  input wire [2:0] d_owner_i,
  output wire d_valid_o,
  input wire d_ready_i,
  output wire [31:0] d_data_o,
  output wire d_error_o,
  output wire [2:0] d_owner_o,
  input wire sync_i,
  output wire sync_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/vendor/tb_exec_ram32.sv](../../../tb/vendor/tb_exec_ram32.sv)。
- 测试/入口：[tb/vendor/tb_exec_ram.sv](../../../tb/vendor/tb_exec_ram.sv)。
- 测试/入口：[tb/platform/tb_lsu_vendor_turnover.sv](../../../tb/platform/tb_lsu_vendor_turnover.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/pds/T048/lsu6000-candidate-20261016-03/result.json)。仅既有T048构建/打包身份；不能代替单模块功能或实板引脚资格。
- 原T048专项：[ModelSim result](../../../docs/evidence/rtl/T048/20261016T084850632064Z-13691563/result.json)，4198项检查PASS；仅该TB/参数的功能结果，未授板上身份/完整CPU/PDS资格，本轮未重跑。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。

## 下一阶段存储边界（PLANNED）

SoC两路I/D Cache、DDR、DMA、Timer/IRQ及未来S/U/Sv32/原子语义从[正式C14/T057入口](../../../specs/003-cpu-architecture/contracts/core.md#soc-memory-next)恢复；当前模块仍是原共享RAM，无Cache/DMA属性与MMU资格。下一阶段先明确属性、物理地址宽度、写错误提交点与非一致性DMA所有权交接，不以4.5跑分作为启动条件。
