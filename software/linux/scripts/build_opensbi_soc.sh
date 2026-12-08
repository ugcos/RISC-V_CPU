#!/usr/bin/env bash
# OpenSBI 1.8.1 fw_jump for the riscvcpu SoC (runs in WSL): the source and toolchain of the Buildroot build in
# ~/linux-mmu/out. Layout (docs/linux/MMU_DESIGN.md section 5.2): OpenSBI in the last 4 MiB of the 256 MiB executable
# DDR window (FW_TEXT_START=0xCFC00000), the kernel at the DDR base (FW_JUMP_ADDR=0xC0000000) so that the RV32 linear
# map is VA == PA (with the kernel at 0xC0400000, __va_to_pa(-PAGE_SIZE) overflows 32 bits in setup_bootmem() and
# memblock reserves all RAM), the DTB copied to FW_JUMP_FDT_ADDR=0xCF000000.
#   build_opensbi_soc.sh            -> ~/linux-mmu/opensbi-soc/platform/generic/firmware/fw_jump.bin
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
TOP=$HOME/linux-mmu
SRC=$TOP/out/build/opensbi-1.8.1
OUT=$TOP/opensbi-soc
rm -rf "$OUT"   # this script's own output: link addresses are make variables, so always rebuild
make -s -C "$SRC" O="$OUT" CROSS_COMPILE="$TOP/out/host/bin/riscv32-buildroot-linux-musl-" PLATFORM=generic \
  PLATFORM_RISCV_ISA=rv32ima_zicsr_zifencei PLATFORM_RISCV_ABI=ilp32 FW_TEXT_START=0xCFC00000 FW_JUMP_ADDR=0xC0000000 FW_JUMP_FDT_ADDR=0xCF000000 -j8
F=$OUT/platform/generic/firmware/fw_jump.bin
echo "$F $(stat -c %s "$F") $(sha256sum "$F" | cut -c1-16)"
"$TOP/out/host/bin/riscv32-buildroot-linux-musl-objdump" -h "$OUT/platform/generic/firmware/fw_jump.elf" | grep -E "text|data" | head -3
