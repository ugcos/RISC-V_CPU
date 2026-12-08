OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY { ram (rwx) : ORIGIN = 0x80000000, LENGTH = 32K }
SECTIONS {
 .text : { *(.text.start) *(.text*) } > ram
 .rodata : { *(.rodata*) } > ram
 .data : { *(.data*) . = ALIGN(4); __global_pointer$ = . + 0x800; *(.sdata*) } > ram
 .bss (NOLOAD) : { . = ALIGN(4); __bss_start = .; *(.bss*) *(.sbss*) *(COMMON) . = ALIGN(4); __bss_end = .; } > ram
 ASSERT(__bss_end < 0x80007800, "SoC image overlaps the reserved 1.75 KiB stack / mailbox (the AXI-B1 testbenches require the measured stack low-water to stay >= 512 B above __bss_end)")
}
