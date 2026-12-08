# decoder — RV32IMZicsr与系统指令的组合译码

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/core/decoder.sv](../../../rtl/core/decoder.sv)。
- 正式需求：FR-001 FR-005 FR-006 FR-022 FR-023；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C2，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#decode)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 职责与接口

cpu.gen_lane[n].u_decoder对fetch_insn[n][31:0]并行译码，输出decoded_o（decoded_t）。无valid/clk/reset/ready；合法性不等于可Issue，fetch_error、源依赖、配对和年龄在cpu处理。CSR地址存在/RO资格由WB csr_file裁决。

## 结构与字段来源

opcode=instruction_i[6:0]，funct3=[14:12]，funct7=[31:25]；rs1=[19:15]、rs2=[24:20]、rd=[11:7]、csr_addr=[31:20]。always_comb先清整个decoded_o并选KindAlu，再按opcode覆盖，case结束对illegal清use_rs1/use_rs2/write_rd，防非法路径获得操作数或写回资格。

| opcode | kind/关键输出 | 编码限制 |
|---|---|---|
| 0x37 / 0x17 | LUI/AUIPC：b_imm=1；ALU10/0，a_pc只AUIPC | U立即数低12位0 |
| 0x33 | 整数寄存器或funct7=1的KindM | 普通funct7只0或SUB/SRA的0x20 |
| 0x13 | 整数立即数，use_rs1/write_rd/b_imm | SLLI funct7=0；右移0或0x20 |
| 0x63 | KindBranch，两源；B立即数低bit0 | funct3=2/3非法 |
| 0x6f / 0x67 | JAL/JALR，write_rd | JALR funct3=0；目标对齐在EX |
| 0x03 / 0x23 | Load/Store；I/S立即数 | Load fn0/1/2/4/5；Store fn0/1/2 |
| 0x0f | KindSystem，SysFence/SysFenceI | funct3只0/1；保留字段不额外拒绝 |
| 0x73 | CSR或精确系统编码 | CSR funct3≠0且≠4；System只ECALL/EBREAK/MRET/WFI |

I/S/B/J立即数显式符号扩展，U低12位拼0；CSR立即数零扩展instruction[19:15]。function3仍携带原funct3用于M/LSU/CSR；不要把同名字段统一解释为ALU op。

## illegal_tval与异常边界

默认illegal_tval为原32位编码；低2位不是11且低16位非0时仅报告零扩展低16位。低16位全0的最小长度例外保留原32位；此规则来自冻结ISA政策，不代表支持C或pc+2。上游不能丢失原PC/error，cpu在Issue时把取指error优先映射为cause1，否则非法cause2。

## 周期、保持与测试

组合输出随指令变化，无内部stall/flush；fetch word在背压时由fetch_unit保持，Issue一次捕获decoded_t进入EX。tb_decoder分别检查ADD/立即数、U/M映射、保留funct、System编码和illegal_tval，非法必须清副作用标志。未来新增指令需先正式需求和编码冲突评审，再更新此表及TB，不能从参考RV64功能继承。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module decoder (
  input logic [31:0] instruction_i,
  output cpu_types_pkg::decoded_t decoded_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_decoder.sv](../../../tb/core/tb_decoder.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T008/case-20261016T161749414940Z-b6a32169/result.json)。T049同源码Vendor/stalls/Spike单程序集成smoke（57退休/1Trap/6访存）；不证明本单元所有边界或参数均通过。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。
- misa/CSR权限和Trap优先级不在译码器内；不支持压缩、A/F/D或S-mode。
