# Linux + NPU + Ethernet 集成位流：人工上板验收清单

位流、软件、命令文件见上板包 `build/runs/soc_npu/board-<tag>/`（`SHA256SUMS`）。本清单只描述操作和判据；结果写回本文件末尾的记录表（层级标〔实板〕，附串口原文 SHA256）。
**烧录由用户操作。** 断电或重新下载位流后，NPU 侧 DDR 内容（模型参数）丢失，需重新 netload。

## 当前板包：`build/runs/soc_npu/board-npu-full3-uart/`（2026-10-30）

位流 `npu-full3-uart`（SHA256 `2aefff80…473a`，源码 a1221655）＋ `riscvcpu-mmu-256m-npu-fifo128.dtb`（9c45463f）。Image/OpenSBI/dtest/基础 DTB 与 I32K 种子 3 包逐字节相同（已 cmp）。
包内 `README.md` 是本清单针对该包的展开版：命令写全了路径，新增 `cmd-npu.txt`（取出 npuctl、probe、memtest、mmutest、串口 TX 速度）、
`paste_test.txt`（454 字符粘贴，期望 md5 `0876012e…aea25`）、网页界面一步，以及 Linux 推理比对（清零 `out.cls_preds.0` 后由 Linux `run 0x100000 0 138` 重算，CRC 与 PC 发起的结果一致）。
注意：`riscvcpu-mmu-256m-npu.dtb`（16 字节 FIFO）只配 `npu-full2`；第 1 节表里的 DTB 名对 full3 包应换成 fifo128 版。

## 0. 准备

- 串口 COM3（Linux 控制台 115200）；网线接 PC I219-V，PC IP 192.168.1.100/24，静态 ARP 192.168.1.11 → 02-00-00-56-35-01，防火墙放行 UDP 5006，udpraw（Npcap）设置同 `board_pack_eth_v2_fast/PC_ethernet_setup.md`。
- 下载位流前核对 SHA256 并记录。

## 1. CPU 基线（与 I32K 种子 3 同一流程、同一软件）

| 步骤 | 命令（在 `wt/linux-npu-eth`） | 判据 |
|---|---|---|
| D2 自检 | rvload `-Mode selftest`（同 I32K 包） | `D2 PASS`，fill/store/uload 与 I32K 板测同量级 |
| DDR D-Cache 自检 | `-Kernel dtest-d4k.bin`，等 `DTEST END` | PASS，errors 0 |
| boot1（KEY0 后） | `-Mode boot -Sbi fw_jump.bin -Kernel Image-hz100 -Dtb riscvcpu-mmu-256m-npu.dtb -CommandFile cmd-boot.txt` | 进入 Shell，`Run /init` ≈ 8 s |
| boot2（KEY0 后） | 同上，`-CommandFile cmd-load.txt` | mmutest ALL PASS |

## 2. NPU 控制（Linux）

npuctl 送到板上的方法（不改内核镜像）：PC 用 `yolo_host.py ... load npuctl --addr 0x0E000000` 写入 NPU 窗口（CPU 地址 0xDE00_0000），Linux 中
`dd if=/dev/mem of=/tmp/npuctl bs=4096 skip=$((0xDE000)) count=<页数>; head -c <字节数> /tmp/npuctl > /tmp/n; chmod +x /tmp/n`。

| 步骤 | 判据 |
|---|---|
| `/tmp/n probe` | `id 56354841 integ 4c4e4531 owner HOST`，ddr_ready 1，退出码 0 |
| `/tmp/n memtest` | `memtest PASS 1048576 bytes`；之后 Shell、`mmutest` 仍正常 |
| `/tmp/n claim` 后 PC 执行任一 DDR 命令 | PC 收到 status 5（busy）；`/tmp/n release` 后 PC 恢复 |

## 3. Ethernet 通路（PC，原工具不改）

`python run_eth_stages.py --raw --from 1`：link、ARP、PING/ID、memtest、netload+netvec 416、netload+netvec 320 全 PASS（mismatch=0）；视频 w1 300 帧，判据同 `OPERATION_GUIDE_v2_fast.md` §5。

## 4. Linux 发起推理（PC 已 netload 320 参数，输入已上传）

`/tmp/n claim; /tmp/n run; /tmp/n crc <输出地址> <长度>; /tmp/n release`，CRC 与 PC 端对同一输入的 DDRCRC 一致；推理期间与之后 Shell 正常、`mmutest` PASS。

## 5. 复位与重复

KEY0（只复位 CPU）后 PC `PING` 与 `netvec 320` 不需重新 netload 仍 PASS；重复第 4 步 10 次结果一致。

## 记录

（待填）

### 2026-10-30 实板记录（`board-npu-full3-uart`，用户烧录与操作；串口原文在包内各子目录 `uart.raw`）〔实板〕

| 步骤 | 结果 |
|---|---|
| 1 D2 自检 | PASS fill 76 / store 35 / uload 61 |
| 2 DDR D-Cache 自检 | DTEST PASS errors 0，hit256 0x1d4 |
| 3 以太网 `run_eth_stages.py --raw` | stage 1–6 PASS：memtest 0 错；416 16/16 mismatch 0（133.9 ms）；320 16/16 mismatch 0（80.4 ms）。stage 7 视频未跑（PC 无 opencv） |
| 4 Linux | Shell，`Run /init` 8.02 s；ttyS0 识别为 `Altera 16550 FIFO128`；`od -N 4096` 输出 real 1.95 s；mmutest ALL PASS |
| npuctl 送入 | `dd /dev/mem` 失败（`Bad address`：/dev/mem read() 拒绝 RAM 以外地址），首次 probe/memtest 的 RC=0 是空文件，**无效**；改用 `scripts/linux/serial_put.ps1` 经串口发送，md5 一致 |
| probe / memtest | id 56354841 integ 4c4e4531 owner HOST，ddr_ready 1；memtest PASS 1 MiB；之后 mmutest PASS |
| OWNER 互斥 | Linux claim 后 PC READ 得 `busy`；未 claim 时 Linux `run` 返回 3；release 后 PC 恢复 |
| Linux 发起推理 | 输出区 `out.cls_preds.0` 清零后 `run 0x100000 0 138`：80.67 ms，CRC `1a15561f` = 074058 参考答案，与 PC netvec 结果一致 |

**发现：KEY0（CPU 复位）会破坏 NPU 侧 DDR。** rvmon 复位时自动跑 D2 自检，其容量探测与稀疏写覆盖整个 1 GiB 窗口，包括 NPU 的 256 MiB
（实测 4 个字 0x211220/0x251264/0x2912a8/0x2d12ec，间距 0x40044 = 稀疏写 `i*0x40000 + i*68`）。第 5 节"KEY0 后不需重新 netload"不成立：
KEY0 后必须重新 netload。根治需改 rvmon 自检范围（固件在位流内，需重跑 PDS），待用户决定。
