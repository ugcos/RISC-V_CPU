# S0 记录：Sv32 Linux 软件可行性（QEMU，2026-10-28）

**结论：** 在只开计划中硬件扩展的 QEMU CPU 上，OpenSBI 1.8.1 → Linux 6.18.7（S 模式，Sv32）→ musl 动态链接用户态
启动到 shell，`mmutest` 9 项全部 PASS。这只证明软件栈可行，**不代表自研 CPU 已具备任何 S 模式或 MMU 能力**。

## 1. 环境与输入

| 项 | 值 |
|---|---|
| 分支 | `linux/mmu`（从 `linux/nommu` 716c6162 分出），工作树 `wt/linux-mmu` |
| Buildroot | 2026.08.1（源码树复用 `~/linux-nommu/buildroot-2026.08.1`，只读）；输出 `~/linux-mmu/out` |
| 工具链 | GCC 15.3.0，musl 1.2.6，`rv32ima`、`ilp32`（软浮点），无 C/F/D |
| 内核 | Linux 6.18.7，配置 `linux/br2-external/board/riscvcpu/linux-mmu-rv32ima.config` |
| OpenSBI | 1.8.1，`PLATFORM=generic`，`PLATFORM_RISCV_ISA=rv32ima_zicsr_zifencei`，fw_jump |
| 用户态 | BusyBox 1.38.0、musl 动态链接、`riscvcpu-mmutest`（`linux/br2-external/package/riscvcpu-mmutest`） |
| QEMU | 11.0.0（`~/linux-nommu/out/host`），`-M virt -m 256M -smp 1` |
| QEMU CPU | `rv32i,debug=false,m,a,s,u,zicsr,zifencei,zicntr,mmu,sv32,svade=true,svadu=false`，`pmp=false` 或 `pmp=true,num-pmp-regions=16`（裸 CPU，只开列出的扩展；无 Sstc、Zicbo*、Sdtrig） |
| 配置哈希 | `buildroot.config` f0fe1e66…，`linux.config` 98b658f5… |
| 镜像哈希 | `fw_jump.bin` b1072373…，`Image` deaab36c…（5,768,988 B，内含 initramfs），`rootfs.cpio` 2dbdc453… |
| 证据目录 | `build/runs/linux/s0-20261028/`（日志、两份 .config、`images.sha256`、EFI 故障陷入记录） |

复现：
```
bash linux/scripts/br-mmu.sh config && bash linux/scripts/br-mmu.sh build
bash linux/scripts/qemu_mmu_smoke.sh <log> 0     # 无 PMP
bash linux/scripts/qemu_mmu_smoke.sh <log> 16    # 16 个 PMP
```

## 2. 结果

| 检查 | PMP=0 | PMP=16 | 证据 |
|---|---|---|---|
| OpenSBI v1.8 banner、Next Mode S-mode | PASS | PASS | `s0-final-pmp{0,16}.log` |
| `Linux version 6.18.7`、`Run /init`、`login:` | PASS | PASS | 同上 |
| `/proc/cpuinfo`：`mmu : sv32`，isa `rv32ima_ziccrse_zicntr_zicsr_zifencei_zaamo_zalrsc_svade` | PASS | PASS | 同上 |
| `mmutest`：pagesize、fork 写时复制、匿名 mmap、mprotect 只读（SEGV_ACCERR 且故障地址正确）、PROT_NONE、未映射地址（SEGV_MAPERR）、共享文件 mmap、execve、共享库调用 | 9/9 PASS | 9/9 PASS | 同上 |
| 动态链接：`ld-musl --list mmutest` 解析出 `libmmut.so` 与 `libc.so` | PASS | PASS | 同上 |
| ISA 扫描（无压缩、无浮点、无 FP CSR）：fw_jump.elf、vmlinux（871,601 条）、busybox、libc.so、mmutest、libmmut.so | 全部 0 | — | `linux/scripts/isa_scan.sh` |
| 内核和 libc 实际出现的指令 | 只有 RV32IMA + Zicsr/Zifencei + `sfence.vma`/`sret`/`wfi`/`ecall`/`ebreak` | — | objdump 统计 |

## 3. 失败与修复（保留证据）

1. **内核第一条指令非法**：`epc=0x80400000 tval=0x5a4d`（`efi-header-trap.txt`）。`CONFIG_EFI` 默认打开，Image 头的 "MZ" 是压缩指令 `c.li`。
   修复：`# CONFIG_EFI is not set`。属于软件配置，不涉及硬件。
2. **Image 21.5 MB**：RV32 下 `STRICT_KERNEL_RWX` 把每个段对齐到 4 MiB（`.init.text` 在 +4 MiB，`.rodata` 在 +12 MiB…），中间全是零。
   修复：关闭后 Image 为 5.77 MB（NOMMU 版 5.38 MB），实板串口加载时间与 NOMMU 版相当。代价是内核代码段不再按页写保护。
3. **`isa_scan.sh` 的漏检**：正则要求地址前有空格，内核地址 `c0000000` 顶格，导致 vmlinux 被报成 0 条指令。已改为 `^\s*`。
   NOMMU 内核链接在 0，地址前有空格，之前的扫描结果不受影响。

## 4. OpenSBI 1.8.1 源码核对（`~/linux-mmu/out/build/opensbi-1.8.1`）

| 问题 | 结论 | 依据 |
|---|---|---|
| fw_jump 下一阶段入口 | `FW_TEXT_START + FW_JUMP_OFFSET`，RV32 的 `FW_JUMP_OFFSET=0x400000`（4 MiB 对齐） | `platform/generic/objects.mk:27-33`，`firmware/fw_jump.S:65-74` |
| DTB 传递 | generic 平台定义了 `FW_JUMP_FDT_OFFSET=0x2200000`，因此 fw_jump **不把上一阶段的 a1 原样交给内核**，而是把 a1 指向的 FDT 复制到 `FW_TEXT_START+0x2200000`，再把这个地址作为内核的 a1 | `objects.mk:34`，`fw_jump.S:46-56`，`fw_base.S:256-296`；QEMU 实测 `Next Arg1 0x82200000`，Linux 保留 `82200000-82202fff` |
| 固件内存保留 | OpenSBI 把 M 模式专用区域写进设备树 `reserved-memory`（`mmode_resv0/1`），**与 PMP 数量无关**；Linux 以 `nomap` 保留 | `lib/utils/fdt/fdt_fixup.c:263-315`；PMP=0 实测 `OF: reserved mem: 0x80000000..0x8003ffff`、`0x80040000..0x8004ffff` |
| PMP 探测 | 用可捕获陷入的 CSR 访问写读 pmpaddr0；陷入或读出 0 → `pmp_count=0`，之后跳过全部 PMP 配置 | `lib/sbi/sbi_hart.c:520,586-594`，`sbi_hart_pmp.c:296-330`；PMP=0 实测 `PMP Count : 0` 且启动正常 |
| 委托 | `MIDELEG=0x222`（SSIP/STIP/SEIP），`MEDELEG=0x4b109`（取指不对齐、断点、U ECALL、三种缺页） | 两份日志 |
| 不对齐访问 | Linux 通过 SBI FWFT 申请把不对齐异常委托给 S，日志 `SBI misaligned access exception delegation ok`；之后由内核模拟 | 日志；Linux `CONFIG_RISCV_EMULATED_UNALIGNED_ACCESS=y` |
| 向量指令 | fw_jump.elf 中含 `vsetvli/vle8.v/vse8.v`，只在 `sbi_trap_v_ldst.c` 处理**陷入的指令本身是向量 load/store** 时执行；无 V 扩展的 CPU 不会产生这种陷入，因而不可达 | `lib/sbi/sbi_trap_ldst.c:147-149,256-257` |
| SBI 扩展 | time、rfnc、ipi、base、hsm、srst、pmu、dbcn、fwft、legacy、dbtr、sse；Linux 检测到 TIME/IPI/RFENCE/SRST/DBCN/FWFT | 日志 |
| 特权版本 | QEMU 裸 CPU 报 `Priv Version v1.12`；OpenSBI 探测 menvcfg 等 CSR 时会捕获陷入，缺少这些 CSR 不影响启动 | 日志 |

## 5. QEMU 与真实 SoC 的差别（S0 不覆盖的部分）

- 地址：QEMU virt 的 RAM 在 0x8000_0000，UART/CLINT/PLIC 的地址与 SoC 不同；S0 没有验证 0xC000_0000 布局，板上布局见 `MMU_DESIGN.md` §5.2。
- QEMU 有 PLIC，UART 用中断；SoC 没有 PLIC，UART 轮询（与 NOMMU 版相同）。
- QEMU 的时序、Cache、取消路径和双发射行为与 CPU 无关；软件通过不代表 RTL 正确。
- QEMU 在 `svadu=false` 时按 Svade 行为给出 A/D 缺页；硬件是否一致要靠 Spike 差分和 RTL 测试确认。
