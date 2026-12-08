/* Linux C3 CPU-level DDR tests: boot code and trap handler in local RAM, test code/data in the DDR window.
   .ddr starts exactly at 0xC0000000 and must stay below the error page 0xC0009000; tests place code with .org
   offsets from there. .ddrhi is the last 8-byte block of the 1 MiB window (0xC00FFFF8). */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY { ram (rwx) : ORIGIN = 0x80000000, LENGTH = 6K
         ddr (rwx) : ORIGIN = 0xC0000000, LENGTH = 0x9000
         ddrhi (rwx) : ORIGIN = 0xC00FFFF8, LENGTH = 8 }
SECTIONS {
 .text : { *(.text.init) *(.text*) *(.rodata*) *(.data*) } > ram
 .ddr : { *(.ddr) } > ddr
 .ddrhi : { *(.ddrhi) } > ddrhi
 ASSERT(ADDR(.ddr) == 0xC0000000, ".ddr must start at the DDR base")
}
