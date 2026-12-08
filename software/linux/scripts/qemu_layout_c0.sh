#!/usr/bin/env bash
# Boot the same Image with this project's memory layout (docs/linux/BOOT_PROTOCOL.md):
# DRAM described as 0xC000_0000 + 256 MiB, Image loaded at 0xC000_0000. QEMU virt RAM always
# starts at 0x8000_0000, so RAM is 2 GiB (covering 0xC000_0000) while the DT describes only the
# project window; a two-instruction trampoline at 0x8000_0000 jumps to the kernel with QEMU's
# reset-vector a0/a1 (hartid, DTB address) intact.
#   qemu_layout_c0.sh LOGFILE
set -uo pipefail
LOG=${1:?log file}
TOP=$HOME/linux-nommu; OUT=$TOP/out; W=$TOP/layout_c0; mkdir -p "$W"
Q=$OUT/host/bin/qemu-system-riscv32
DTC=$OUT/build/linux-6.18.7/scripts/dtc/dtc
CPU=rv32,mmu=off,c=false,f=false,d=false,zfa=false,zba=false,zbb=false,zbc=false,zbs=false
"$Q" -M virt,dumpdtb="$W/virt2g.dtb" -bios none -m 2G -cpu "$CPU" -nographic >/dev/null 2>&1 || true
"$DTC" -q -I dtb -O dts -o "$W/virt2g.dts" "$W/virt2g.dtb"
# Replace the single memory node with the project window.
sed -E -e 's/memory@80000000/memory@c0000000/' \
       -e '/memory@c0000000/,/};/ s/reg = <[^>]*>;/reg = <0x00 0xc0000000 0x00 0x10000000>;/' \
       -e 's/(bootargs = )"[^"]*"/\1"console=ttyS0 earlycon"/' "$W/virt2g.dts" > "$W/c0.dts"
grep -q 'bootargs' "$W/c0.dts" || sed -i 's/chosen {/chosen {\n\t\tbootargs = "console=ttyS0 earlycon";/' "$W/c0.dts"
grep -A3 'memory@' "$W/c0.dts"
"$DTC" -q -I dts -O dtb -o "$W/c0.dtb" "$W/c0.dts"
{
  sleep 25; printf 'root\n'; sleep 4
  for c in 'uname -a' 'cat /proc/meminfo | head -2' 'free' 'echo LAYOUT_C0_OK'; do printf '%s\n' "$c"; sleep 2; done
  sleep 3
} | timeout 75 "$Q" -M virt -bios none -m 2G -cpu "$CPU" -dtb "$W/c0.dtb" \
      -device loader,file="$OUT/images/Image",addr=0xc0000000 \
      -device loader,addr=0x80000000,data=0xc00002b7,data-len=4 \
      -device loader,addr=0x80000004,data=0x00028067,data-len=4 \
      -nographic > "$LOG" 2>&1
status=PASS
for m in 'Linux version 6.18.7' 'mem 0x00000000c0000000-0x00000000cfffffff' 'Run /init as init process' 'LAYOUT_C0_OK' 'Mem:'; do
  if grep -aq -- "$m" "$LOG"; then echo "found: $m"; else echo "MISSING: $m"; status=FAIL; fi
done
echo "qemu_layout_c0: $status"
[ "$status" = PASS ]
