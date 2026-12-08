/* rvmon -DTRACE (firmware/linux/rvmon.c): 12 KiB program, stack below 0x8000_3F00, buffers from 0x8000_4000 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY { ram (rwx) : ORIGIN = 0x80000000, LENGTH = 16K }
SECTIONS {
 .text : { *(.text.init) *(.text*) } > ram
 .rodata : { *(.rodata*) } > ram
 .data : { *(.data*) *(.sdata*) } > ram
 .bss (NOLOAD) : { *(.bss*) *(.sbss*) *(COMMON) } > ram
 ASSERT(. < 0x80003000, "rvmon (TRACE) overlaps its stack")
}
