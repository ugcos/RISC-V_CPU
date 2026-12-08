# DRAFT — G1 隔离适配器实施契约（005/T007–T008）

2026-10-18；用户本轮授权G1/D0隔离实施，不等于005冻结或生产晋升。依据IC01–06、CR02/03、ADR01/02/10、U04/U08；CPU快照T066 combo-bha，100MHz和原PMA不变。

## 局部G0决定

G1地址32/data64/局部ID2/single-beat；I native ID1、D Owner3保留。每来源1槽，I读和D读可并发、按RID路由且可不同来源乱序；D写AW/W独立握手。没有Crossbar/DDR/CPU流水线修改。测试地址窗口是参数化夹具，不是正式SoC地址表。

接口原型位于experiments/soc_v1/g1/rtl，正式生产RTL不变。IF部分非法8B块只对合法word发32bit读，逐word error；全块合法才64bit读，拒绝设备取指。一个64bit总线读错误无法区分两个word，保守标记其受影响word错误，不杜撰独立目标错误位。

AXI目标端的model_b_visible_i/model_b_zero_effect_i/model_r_zero_effect_i是**明确的验证假设证书**，不是AXI端口，不代表DDR已提供语义。写OK但未证明可见、写error且不能证明零效果进入sticky Fatal；不产生普通成功/可重试Access Fault、不重放。实际DDR完成证书、Fatal系统恢复仍BLOCKED ADR10/U04。

soft reset_req_i与quiesce/sync停止新接受，旧VALID和响应继续排空；reset_safe/sync_ack只在所有原生响应消费/AXI排空且非Fatal后登记。rst_i为协调目标一起复位且无在途的冷复位；不支持仅重置适配器取消AXI。在途硬复位为协议违约断言负例。超时/错误ID/重复返回进入Fatal，保留在途归属继续排空晚到response；不复用ID。Fatal只允许外部协调冷复位清除，真实策略未实现。

CPU native未导出flush给SoC，适配器不增加虚构CPU flush端口。IF flush discard由原fetch_unit完成，G1专用TB连接真实BHA fetch_unit测试旧响应不进入新PC。Owner年龄授权来自既有CPU，适配器不重新推测年龄；TB检查每native接受唯一完成/副作用，不能替代整核精确异常验证。

RAM兼容路径是独立的原pango_exec_ram直通封装，不经过AXI原型；用同BHA核心、原G1 ELF/HEX、100MHz双实例逐周期对照。AXI路另计增加的接受/响应周期，不将它冒充CPU优化。

## 状态与验收

I：Idle→Queued→ReadWait→Held；D：Idle→ReadQueued/WriteSend→ReadWait/WriteWait→Held。AR仲裁有独立holding寄存器；AW/W各有sent位；Held背压稳定。Fatal停止新接受、抑制普通响应、在途仍按ID drain。

可执行入口run_g1.py：真实ModelSim定向+随机背压、独立byte数组期望、故意ID/partial-effect/timeout负例、真实fetch discard、Vendor RAM双实例兼容。覆盖至少包括每通道背压、AW先/W先、I/D响应重排、两半word错误、各size/lane/mask、零效果fault/不确定写fatal、flush、sync/quiesce/reset、late response及ID复用。随机seed记录且无零观察PASS。原有ISA/PDS不重跑；本轮没有物理资格。
