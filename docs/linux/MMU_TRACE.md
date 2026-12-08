# Sv32 Linux 调试追踪环（MMU_TRACE）

用途：定位 Sv32 Linux 在实板上的确定性崩溃（2026-10-28，`vfs_utimes` 尾声恢复出被破坏的栈保存槽，epc=0）。
**只用于调试构建**：`soc_linux_top TRACE=0`（默认）时不例化，生产 CPU、生产 rvmon 二进制不变。

## 结构

- RTL：`rtl/linux/linux_trace.sv`，在 `soc_linux_domain` 中 `if (Trace)` 例化。所有观测信号先进寄存器，不回驱
  CPU / Cache / AXI，不影响退休、握手和顺序。状态只被冷复位（PLL 锁定）清除，KEY0 的 CPU 复位不清。
- 观测点：
  - R 环：两条退休通道（pc、insn、rd/value、**虚地址**、读/写数据、掩码）+ 陷入（pc、cause、tval）。
  - D 环：CPU D 端口（MMU 之后，**物理地址**）请求与响应，含页表遍历读。
  - A 环：CPU AXI 主口完成的事务（一次只有一笔，LEN=0；写透 Cache，所有 store 都会出现）。
- 深度 2^`TraceAddrBits`（默认 2048）/环；行宽 R 17 字、D 5 字、A 4 字，均为整行写的 DRM，没有字节写使能
  （不涉及已知的 x72 字节写 DRM 合并故障）。
- 过滤：退休通道保留条件 = retire_all，或 pc ∈ [PC_LO, PC_HI)，或访存地址 ∈ [WIN_LO, WIN_HI)；D/A 事件 = *_all
  或地址在窗口内（D 响应跟随其请求的 owner）。
- 触发（TRIG 位）：0 next_pc==VAL，1 pc==VAL，2 访存字地址==VAL，3 陷入 cause==CAUSE 且 tval==VAL。触发后 POST
  个周期三环一起冻结；CTRL[1]=1 时 CPU 复位（KEY0）也冻结（需自布防以来 CPU 运行过）。
- 冷复位默认：CTRL=0x23（使能、KEY0 冻结、记录陷入），TRIG=0x9、VAL=0、CAUSE=12（`ret` 跳到 0 或取指缺页
  tval=0），POST=256，窗口来自 PDS 参数。
- 寄存器在 soc_ctrl 0x4000_B040–0x4000_B080（`DebugPort`），寄存器表见 `linux_trace.sv` 文件头；soc_ctrl 状态寄存器
  0x0C 的位 2 = 追踪已构建（生产构建读 0，与原值一致）。

## 固件与主机

- rvmon `-DTRACE`（链接脚本 `tb/linux/rvmon_trace.ld`，`--ram-bytes 16384`，栈在 0x8000_3F00 以下）：
  `T` 导出（先寄存器行，再按时间顺序每行一个环条目，`TRACE END` 结束），`C` + 偏移 + 值写配置，`B` 跳转前重新布防。
  不带 `-DTRACE` 的 rvmon 与改动前逐字节相同（SIM/板级两种构建 SHA256 一致）。
- `scripts/linux/rvload.ps1 -Mode trace`：KEY0 后以 115200 连接（不提速：1.5625 Mbaud 下主机曾丢字节）、发 `T`、抓到 `TRACE END`；`-TraceCfg 'off=val',...`
  在 `B`（boot 模式）或 `T` 之前写配置。
- `scripts/linux/trace_decode.py uart.txt --map System.map`：三环按时间戳合并、符号化；`--check-selftest` 是定向仿真的判定。

## 使用流程（实板）

1. 烧录追踪比特流（用户手动）。
2. `rvload.ps1 -Mode boot ...`（与平时相同，可加 `-TraceCfg` 改窗口），等崩溃。
3. 按 KEY0（若已触发则早已冻结；否则此时冻结），`rvload.ps1 -Mode trace -OutDir ...` 导出。
4. `trace_decode.py <OutDir>/uart.txt --map System.map --out merged.txt` 分析。
