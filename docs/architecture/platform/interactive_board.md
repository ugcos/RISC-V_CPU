# T068 独立交互系统设计与验证边界

实现位置：`build/t068-worktree/rtl/interactive/`；CPU core取自T066 combo-bh逐字节冻结，不覆盖生产。正式契约C22，任务T068。100MHz CPU、74.25MHz 720p像素、10MHz MS7210配置，均来自27MHz参考；PLL不因UI忙闲门控。实物身份及新增IO Bank待核验，实验约束不能授予PINOUT_VERIFIED。

`board_keys`在CPU域双级同步5个低有效键，按位稳定DebounceCycles后生成单拍press；长按不重触发，释放也需防抖。KEY0取消优先于KEY1/2，KEY1同拍优先KEY2；KEY3独立翻转流水灯；KEY4保留。控制器IDLE保持CPU reset；一次启动进入RUN，忽略忙期启动；commit后等待CPU quiescent再进入UART或DISPLAY；trap/timeout进入ERROR且不授成绩。reset返回IDLE并撤销所有旧成绩，不复位PLL。LED独立计数器clock enable，不访问CPU存储。

`bench_io`为通用native D侧单响应MMIO设备。0x40000000起寄存器、0x40001000起2048B页面；console仍0x80007fe0但严格SB访问写入独立报告buffer，不直接驱动UART。请求ready只在响应槽可腾空时置位，owner随每笔请求登记，读响应背压保持；RAM与IO响应不能同时有效。写仅接受沿一次。CPU测量期禁止页面写/物理UART/I2C/渲染；违反即fault。

计时识别已退休mcycle CSR读取：启动后首个读取为begin，第二个为end；源于固定CoreMark port的真实两次读取，禁止其他计时CSR混入。Retired统计窗口定义(begin,end]，包含stop CSR、不含start CSR；CSR序列化不与另一槽同拍退休。记录cycles、retired、single/dual-retire组、条件分支及Load退休数，不伪称Issue/预测准确率。软件另外提交get_time、迭代数及CRC/资格flags；硬件必须核对两种计时一致、CRC正确、迭代非零、duration flag与硬件周期阈值一致并拒绝溢出/缺失窗口后才接受commit。CoreMark官方源码不改，port只在计时后记录CRC/格式化页面及结构化报告；UART与HDMI同一ELF。

UART仅result commit后从持稳报告buffer串行输出，115200/8N1；复位中断输出并清除旧长度。HDMI页面是64列32行ASCII，像素域只读独立页面RAM；软件仅在end后写入，commit后禁止再写。页面覆盖请求在旧像素域ack归零前背压；页面有效level经双级同步进入像素域，数据/页面在req至ack及显示期间保持；像素端确认回CPU域；新运行先撤req、关闭渲染并等待ack归零。异步复位断言与各域同步释放，不能按位同步多位成绩当作原子快照。

720p时序1650x750、74.25MHz，active1280x720，HS40/VS5、正极性；RGB/HS/VS/DE登记输出，反相PCLK提供半拍接口预算。MS7210复用板厂/V1带来源的初始化与开漏I2C，结束后才解除至少52ms配置复位。V1 LCD video_pll不是HDMI像素PLL，不复用其9MHz设置。I2C无芯片应不init，不得假报显示就绪。外部时序预算需对照MS7210资料，未核验项单列BLOCKED。

验证证据在T068：叶级按键/互锁/计数/CDC/像素/真实I2C，两个模式真实Vendor RAM短CRC和完整退休对照，冻结core新鲜49 ISA/Spike及控制/异常，最后完整系统PDS/位流。正式6000镜像构建不代表已运行>=10秒；实际板验需本地硬件身份、下载器、COM与显示器。T057/C14、mtval、历史X/0差异保持原状态。

板级port的输出/格式化代码使用Os以保持原32KiB/4KiB栈保留区；官方CoreMark所有算法文件仍原unroll_inline，未改黄金。新增端口代码改变镜像布局，实际诊断须重新测量，不能借用T066周期。启动与结束由真实两次mcycle退休标记统一；错误时独立UART发出T068_ERROR、HDMI用确定ERROR字形且不读取未初始化页面数据。

## T068 实板 invalid_run 诊断候选（2026-10-18）

用户报告串口 `T068_ERROR invalid_run`，属于实板失败，不能以既有短仿真或PDS通过覆盖。原R2错误文本没有区分Trap、控制器超时或bench_io校验拒绝；实际镜像身份与上板首错仍须取回原始输出。

隔离候选位于 `output/T068_R2_DIAG/`，CPU core、固件HEX和原时序/引脚值不改，仅板级bench_io增加只读故障debug总线、首次IO错误编号、最后接受写地址/数据；原commit/CRC/计时/fault判定不放松。新增 `board_fault_report` 接受544bit failure detail，在`failed_i && !captured_q`时冻结；仅原报告及24字节invalid_run输出完毕且UART模式时放行。9bit索引逐字节发送351字节文本，ready背压保持；cold reset/KEY0/新启动clear撤销旧快照。成功模式不发送诊断文本。

`interactive_top`登记首个trap的pc/cause/tval，reason按已见trap=1、IO fault=2、其他控制器Error=3编码；3为超时候选，须结合elapsed_cycles确认。17个32bit字段以8位十六进制输出，低位依次cycles/software_ticks/crc0/crc1/flags/iterations/status/report_length/last_write_data/last_write_addr/commit_checks/io_failure_code/reason/trap_pc/trap_cause/trap_tval/elapsed_cycles。status低4bit为active/window_done/fault/committed。IO failure code：1额外mcycle读、2计数溢出、3计时中或commit后写、4报告溢出、5commit拒绝。`commit_checks`是失败冻结时的即时条件，非接受commit沿的历史掩码；需和last_write_data及其他冻结字段一起判断，不能据其magic位单独反推原提交。

原版芯片/板身份门、T057/C14、mtval及跨模拟器差异保持；诊断候选不意味着实板问题已修复。验证原件位于T068 `invalid-run-20261018-01/`。

### 诊断后续：启动与综合后行为边界

2026-10-18实板dump的`reason=3`与`elapsed_cycles=2999999997`对应控制器30秒看门狗；`cycles/report_length/last_write`等为0，未出现Trap/IO故障。这是CPU启动未进计时的超时，不能解释为CRC错误。LED与按键由独立板级逻辑驱动，不证明CPU已启动。最新资格与修复进度仅见tasks的T068，原始复现与候选结果在`docs/evidence/rtl/T068/interactive-20261018-01/startup-timeout-20261018-01/`。

综合后功能检查须证明6000正式镜像能正确建立BSS边界并进入main；仅有取指/退休活动不足以证明启动完成。当前工具对原槽填充比较的综合结果与RTL不一致，因此另做最小组合真值表RED/GREEN与实际板级网表启动检查。短镜像替换RAM INIT的网表仿真必须明确标为单迭代功能诊断，不能充当原6000镜像全程仿真、布局后SDF验证或实板验收。修复恢复了实际执行逻辑后须重新做资源/时序评价，不能沿用原位流的正WNS。
