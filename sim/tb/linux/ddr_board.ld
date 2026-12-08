/* Board-loaded DDR test (tb/linux/ddr_dcache_ways.S -DBOARD): one image at 0xC0000000 loaded by rvmon 'L' and entered
   by 'B' in M mode (scripts/linux/rvload.ps1 -Mode boot -Kernel ddr.bin); no local RAM part (rvmon owns it). */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY { ddr (rwx) : ORIGIN = 0xC0000000, LENGTH = 0x9000 }
SECTIONS {
 .ddr : { *(.ddr) } > ddr
 ASSERT(_start == 0xC0000000, "_start must be the load address")
}
