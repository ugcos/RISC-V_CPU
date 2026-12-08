#!/usr/bin/env bash
# S0 smoke test for the Sv32 Linux: boot OpenSBI fw_jump + Image in QEMU (bare rv32i CPU with only the
# hardware-planned extensions, see br-mmu.sh), log in, run a fixed command list including mmutest.
# The full console log is kept; PASS requires every expected marker to appear.
#   qemu_mmu_smoke.sh LOGFILE [pmp-regions]     (pmp-regions 0 = no PMP, the default)
set -uo pipefail
LOG=${1:?log file}; PMP=${2:-0}
BR=$(dirname "$0")/br-mmu.sh
{
  sleep 40; printf 'root\n'
  sleep 4
  for c in 'uname -a' 'cat /proc/cpuinfo' 'free' 'cat /proc/iomem' 'ps' \
           'dmesg | grep -i -E "SBI|OpenSBI|Reserved memory|reserved mem|Machine model|riscv: base ISA|ISA extensions|satp|Sv32|Run /init|unaligned"' \
           'ls -l /lib /usr/lib/libmmut.so' '/lib/ld-musl-riscv32-sf.so.1 --list /usr/bin/mmutest' \
           'mmutest' 'echo MMU_SMOKE_DONE'; do
    printf '%s\n' "$c"; sleep 3
  done
  sleep 3
} | timeout 150 bash "$BR" qemu "$PMP" > "$LOG" 2>&1
status=PASS
for m in 'OpenSBI v1.8' 'Linux version 6.18.7' 'Run /init as init process' 'login:' 'mmu		: sv32' \
         'MMUTEST ALL PASS' 'libmmut.so' 'MMU_SMOKE_DONE'; do
  if grep -aq -- "$m" "$LOG"; then echo "found: $m"; else echo "MISSING: $m"; status=FAIL; fi
done
echo "qemu_mmu_smoke(pmp=$PMP): $status"
[ "$status" = PASS ]
