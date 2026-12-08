OUTPUT_ARCH(riscv)
ENTRY(_start)
/* 32 KiB local RAM of soc_linux_domain (cpu_subsys pango_exec_ram Base 0x8000_0000); same layout as the AXI-B1
 * CoreMark (firmware/soc/link.ld): image below 0x8000_7800, stack 0x8000_7800-0x8000_7F00 (painted by cm_start.S). */
MEMORY { ram (rwx) : ORIGIN = 0x80000000, LENGTH = 32K }
SECTIONS {
 .text : { *(.text.start) *(.text*) } > ram
 .rodata : { *(.rodata*) } > ram
 .data : { *(.data*) . = ALIGN(4); __global_pointer$ = . + 0x800; *(.sdata*) } > ram
 .bss (NOLOAD) : { . = ALIGN(4); __bss_start = .; *(.bss*) *(.sbss*) *(COMMON) . = ALIGN(4); __bss_end = .; } > ram
 ASSERT(__bss_end <= 0x80007800, "CoreMark image overlaps the 0x8000_7800 stack area")
}
