OUTPUT_ARCH(riscv)
ENTRY(_entry)
/* cmrun stub at the start of the DDR window (docs/soc/cmrun.md): code + data below the header at 0xC000_1F00. */
MEMORY { ddr (rwx) : ORIGIN = 0xC0000000, LENGTH = 0x1F00 }
SECTIONS {
 .text : { *(.text.entry) *(.text*) } > ddr
 .rodata : { *(.rodata*) *(.srodata*) } > ddr
 .data : { *(.data*) . = ALIGN(4); __global_pointer$ = . + 0x800; *(.sdata*) } > ddr
 .bss : { *(.bss*) *(.sbss*) *(COMMON) } > ddr
 ASSERT(SIZEOF(.bss) == 0, "stub must not have .bss (not part of the loaded blob)")
}
