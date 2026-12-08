OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY { ram (rwx) : ORIGIN = 0x80000000, LENGTH = 8K }
SECTIONS {
 .text : { *(.text.init) *(.text*) } > ram
 .rodata : { *(.rodata*) } > ram
 .data : { *(.data*) *(.sdata*) } > ram
 .bss (NOLOAD) : { *(.bss*) *(.sbss*) *(COMMON) } > ram
 ASSERT(. < 0x80001800, "program overlaps test data/stack")
}
