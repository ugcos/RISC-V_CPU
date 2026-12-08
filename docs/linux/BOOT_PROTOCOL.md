# Linux 启动约定（内核配置、设备树、引导程序三方统一）

| 项 | 约定 | 依据 |
|---|---|---|
| 内核 | Linux 6.18.7，NOMMU，`RISCV_M_MODE`，RELOCATABLE（NOMMU 下自动选上），链接地址为 0，运行时自重定位 | `arch/riscv/Kconfig:214`，`asm/pgtable.h:14-20` |
| initramfs | **编进内核 Image**（`BR2_TARGET_ROOTFS_INITRAMFS`）。引导程序**不加载**单独的 initrd；设备树里**不写** `linux,initrd-start/end` | `br2-external/configs/riscvcpu_nommu_defconfig` |
| 装载 | 引导程序把 `Image` 放到 `0xC000_0000`，把 DTB 放到 `0xC800_0000`（+128 MiB，远离内核的 `_end`）。两者都必须落在设备树描述的内存范围内 | 内核会 `memblock_reserve` 自身和 DTB（`mm/init.c:243,315`） |
| 跳转 | 在 M 模式下跳到 `0xC000_0000`，`a0 = hartid (0)`，`a1 = DTB 物理地址`，其余寄存器不作要求；跳转前执行 `fence.i` | `head.S` 的 `_start_kernel` |
| 计数器 | 跳转前写 `mcounteren = 0x7`，让 U 模式可以读 cycle、time、instret；内核本身用的是 CLINT 的 mtime | `docs/linux/PRIV_U.md` |
| 内存描述 | `memory@c0000000 { reg = <0xc0000000 SIZE>; }`。SIZE 暂定 256 MiB，等 DDR 容量和别名测试完成后确定；不能描述到 4 GiB 顶端 | `mm/init.c:285-291`；`docs/linux/I_DDR_INTERFACE.md` §4 |
| 命令行 | 写在设备树的 `chosen/bootargs`：`console=ttyS0,115200 earlycon` | — |
| 控制台 | `ns16550a`，寄存器间隔 4 B（`reg-shift = 2`），可以不接中断（8250 驱动会改用轮询） | `8250_core.c` 的 `univ8250_setup_timer` |
| 定时器 | `riscv,clint0`，`interrupts-extended` 同时连到 cpu-intc 的 3（MSIP）和 7（MTIP） | `timer-clint.c:203-205` |
| QEMU 对照 | `-M virt -bios none -cpu rv32,mmu=off,c=false,f=false,d=false`。`-kernel` 由 QEMU 放到 RAM 起点，DTB 由 QEMU 生成；只用来验证软件，不能代替硬件验证 | `linux/scripts/br.sh qemu` |

本 SoC 的外设地址（CLINT、UART）要等 Linux 顶层的地址映射评审后才定，硬件 DTS 那时再写。
