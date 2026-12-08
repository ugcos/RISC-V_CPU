# owner_pool — 8项稳定指令身份分配与引用保留

**核对日期：2026-10-17。IMPLEMENTED；历史验证为局部证据，本轮仅核对设计表达，不授新硬件资格。**

- RTL：[rtl/core/owner_pool.sv](../../../rtl/core/owner_pool.sv)。
- 正式需求：FR-003 FR-010 FR-014；[正式spec](../../../specs/003-cpu-architecture/spec.md)。契约：C0 C2，[core.md](../../../specs/003-cpu-architecture/contracts/core.md)；决策/演进见[plan](../../../specs/003-cpu-architecture/plan.md)。
- 上层阅读：[总体架构](../../CPU_ARCHITECTURE.md#dependencies)；[cpu连接](../core/cpu.md#instances)。

<a id="design"></a>

## 接口及所有权

cpu.u_owners仅分配标签，不保存指令值或年龄。retain_i[7:0]表示8个Owner仍被live slot、未捕获源或M/LSU busy引用；request_i与count_i[1:0]提出0/1/2项申请。tag_o[2]每项3位，busy_o[7:0]反映busy_q；ready_o表示沿前可用项足够，不是分配事件。

## 组合选择与时序更新

busy_d不单独存在；组合逻辑按n=0..7扫描busy_q的0位，将前两空位依次放tag_o，计算available。ready_o=!rst_i && count_i<=2 && available>=count_i。allocation初始0，只有request_i && ready_o时置选中bit；posedge更新busy_q<=retain_i|allocation，reset则清0。

| E前busy_q/retain_i | E前申请 | E后busy_q | 含义 |
|---|---|---|---|
| 0x00 / 0x00 | count2且request | 0x03 | 分配最低两个空位0/1 |
| 0xff / 0xfe | count1且request | 0xfe | E前无空位，ready=0；本沿释放不能立即分配 |
| 0xfe / 0xfe | count1且request | 0xff | 下一拍才能取tag0 |

request/count稳定到采样沿，tag只有申请成功时可消费。count=0可ready但不分配；count>2会拒绝并由仿真guard报错。retain不能引用未分配tag，guard检查retain_i & ~busy_q。

## 取消、保留与死锁边界

没有flush输入：取消槽后M/D尚在排空或源尚未捕获时，cpu必须继续retain。源引用不是新指令身份；回收仅在所有引用消失后。分配耗尽只阻新Issue，不能阻老响应/退休/排空。pool不验证全局唯一live位置、年龄或结果属于谁，这些断言在cpu/整核TB。

## 验证

tb_owner_pool独立维护oracle bitmask，核lowest-free、容量、沿前释放不可复用、取消drain身份跨2000轮churn保留；negative检查非法retain guard。T049原TB通过6010项，不能将其解释为所有流水/中断组合已证明。

## 实际接口摘录

下列声明逐字引用当前RTL（保留现有缩进）；它用于防止端口/位宽/参数漂移，不是另一份可编辑RTL。语义见上文；package无物理端口。

<!-- interface -->
~~~systemverilog
module owner_pool (
  input wire clk_i,
  input wire rst_i,
  input wire [7:0] retain_i,
  input wire request_i,
  input wire [1:0] count_i,
  output logic ready_o,
  output logic [2:0] tag_o [2],
  output logic [7:0] busy_o
);
~~~

<a id="verification"></a>

## 验证、证据与限制

- 测试/入口：[tb/core/tb_owner_pool.sv](../../../tb/core/tb_owner_pool.sv)。
- 测试/入口：[tb/core/tb_cpu.sv](../../../tb/core/tb_cpu.sv)。
- 可复核历史结果：[result.json](../../../docs/evidence/rtl/T049/20261016T161406619662Z-0ff7abee/result.json)。T049原Owner TB 6010检查通过；不是所有整核回收场景的证明。
- 本轮：已交叉读取源码、调用者、契约和以上TB；专项TB未在本轮重跑，不能仅凭存在或文档通过标记功能VERIFIED。后续行为修改需按正式plan运行相关定向、独立参考与必要Vendor/PDS门。
