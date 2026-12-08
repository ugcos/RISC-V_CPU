#!/usr/bin/env bash
# Boot the SoC images (OpenSBI fw_jump built for 0xCFC0_0000, Sv32 Image at 0xC000_0000) with the SoC memory layout:
# DRAM described as 0xC000_0000 + MEMORY_BYTES. QEMU virt RAM starts at 0x8000_0000, so RAM is 2 GiB (covering
# 0xC000_0000) while the DT describes only the SoC window; a two-instruction trampoline at 0x8000_0000 jumps to
# OpenSBI with QEMU's reset-vector a0/a1 (hartid, DTB address) intact. CPU: the hardware-planned extensions only.
#   qemu_mmu_layout_c0.sh LOGFILE [MEMORY_BYTES]      (default 0x10000000 = board and RTL simulation DTB)
set -uo pipefail
LOG=${1:?log file}; MEM=${2:-0x10000000}
TOP=$HOME/linux-mmu; OUT=$TOP/out; W=$TOP/layout_c0; mkdir -p "$W"
Q=$HOME/linux-nommu/out/host/bin/qemu-system-riscv32
DTC=$OUT/build/linux-6.18.7/scripts/dtc/dtc
CPU="rv32i,debug=false,m=true,a=true,s=true,u=true,zicsr=true,zifencei=true,zicntr=true,mmu=true,sv32=true,svade=true,svadu=false,pmp=false"
SBI=$TOP/opensbi-soc/platform/generic/firmware/fw_jump.bin
"$Q" -M virt,dumpdtb="$W/virt2g.dtb" -bios none -m 2G -cpu "$CPU" -nographic >/dev/null 2>&1 || true
"$DTC" -q -I dtb -O dts -o "$W/virt2g.dts" "$W/virt2g.dtb"
sed -E -e 's/memory@80000000/memory@c0000000/' \
       -e "/memory@c0000000/,/};/ s/reg = <[^>]*>;/reg = <0x00 0xc0000000 0x00 $MEM>;/" \
       -e 's/(bootargs = )"[^"]*"/\1"console=ttyS0 earlycon"/' "$W/virt2g.dts" > "$W/c0-mmu.dts"
grep -q 'bootargs' "$W/c0-mmu.dts" || sed -i 's/chosen {/chosen {\n\t\tbootargs = "console=ttyS0 earlycon";/' "$W/c0-mmu.dts"
"$DTC" -q -I dts -O dtb -o "$W/c0-mmu.dtb" "$W/c0-mmu.dts"
{
  sleep 40; printf 'root\n'; sleep 4
  for c in 'uname -a' 'free' 'mmutest' 'echo LAYOUT_C0_MMU_OK'; do printf '%s\n' "$c"; sleep 3; done
  sleep 3
} | timeout 120 "$Q" -M virt -bios none -m 2G -cpu "$CPU" -dtb "$W/c0-mmu.dtb" \
      -device loader,file="$SBI",addr=0xcfc00000 \
      -device loader,file="$OUT/images/Image",addr=0xc0000000 \
      -device loader,addr=0x80000000,data=0xcfc002b7,data-len=4 \
      -device loader,addr=0x80000004,data=0x00028067,data-len=4 \
      -nographic > "$LOG" 2>&1
status=PASS
for m in 'OpenSBI v1.8' 'Linux version 6.18.7' 'Run /init as init process' 'MMUTEST ALL PASS' 'LAYOUT_C0_MMU_OK'; do
  if grep -aq -- "$m" "$LOG"; then echo "found: $m"; else echo "MISSING: $m"; status=FAIL; fi
done
echo "qemu_mmu_layout_c0($MEM): $status"
[ "$status" = PASS ]
