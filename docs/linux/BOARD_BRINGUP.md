# Linux 实板启动步骤（soc_linux_top，本地 PG2L100H-6IFBG676）

所有操作只针对本地板卡。下载只写 FPGA 的 SRAM（掉电即失），不写配置 Flash。

## 0. 前提

- 板卡上电，USB-JTAG 和 USB-UART 都接到本机：
  - 设备管理器里能看到一个 COM 口；
  - `program_sram.ps1 -ScanOnly` 能扫到 PG2L100H。
- 位流和 SHA256：取自 `build/pds/linux-<UTC>-<tag>/`，见 `result.json` 和 `ram_check.json`。
- 内核和设备树：
  - Image：`build/runs/linux/m4/Image`（SHA256 `73210493…`，与 M1 相同）；
  - DTB：`riscvcpu-<size>.dtb`，内存大小以 D3 实测为准。

## 1. 下载位流（SRAM）

```bash
powershell -File scripts/linux/program_sram.ps1 -Sbit <sbit> -Sha256 <hash> -OutDir build/runs/linux/board/prog-<stamp>
```

脚本先扫描 JTAG 链，器件必须是 PG2L100H；再核对位流 SHA256；两项都对才执行 `cfg_program`。

## 2. D3 自检

下载完成后 rvmon 会自动运行自检。先在下载前开始采集（或者下载后按 KEY0 复位 CPU）：

```bash
powershell -File scripts/linux/rvload.ps1 -Port COMx -OutDir build/runs/linux/board/d3-<stamp> -Mode monitor -Seconds 30
```

自检也可以随时重新执行：`-Mode selftest`，对应 rvmon 的 `t` 命令。

自检结果的判读：

| 行 | 含义 |
|---|---|
| `CAP bytes=` | 实测容量：没有出现别名时，等于 1 GiB 窗口大小 |
| `VISIBILITY` | 写后立即读（读前使 D-Cache 失效，读到的是 DDR 本身） |
| `LATENCY` | 行填充、写穿透、非缓存读，单位是 100 MHz 周期 |
| `CLINT` | mtime 与 mcycle 的速率比较，以及定时器、软件中断 |
| `D2 PASS` / `D2 FAIL` | 总判定 |

如果容量小于 256 MiB，要按实测值修改：
- `soc_linux_top` 的 `DDR_EXEC_BYTES`；
- rvmon 的 `EXEC_WINDOW`；
- DTS 的 `MEMORY_BYTES`。

改完之后重新跑相关仿真和 PDS。

## 3. 加载并启动 Linux（M5/M6）

```bash
powershell -File scripts/linux/rvload.ps1 -Port COMx -OutDir build/runs/linux/board/m5-<stamp> -Mode boot -Kernel build/runs/linux/m4/Image -Dtb <dtb> -Seconds 120
```

115200 baud 下，Image 5.4 MB，加载约需 8–9 分钟。每 1 KiB 一个块带 CRC，块出错会重发；加载完成后 rvmon 从 DDR 读回整段，校验 CRC。

只要有一项校验不通过，rvmon 就拒绝 `B` 命令，不会跳转。

启动成功后，脚本在 BusyBox 的 `login:` 提示符下以 root 登录，然后依次执行：

1. `uname -a`
2. `cat /proc/cpuinfo`
3. `free`
4. `ls /`
5. `dmesg`
6. `echo LINUX_SHELL_OK`

串口原文保存在 `uart.raw` / `uart.txt`，镜像哈希和最终状态保存在 `result.json`。
