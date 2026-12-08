#!/usr/bin/env bash
# M1 smoke test: boot the built Image in QEMU (RV32IMA, no C/F/D, no MMU, M-mode, -bios none),
# log in on the serial console and run a fixed command list. The full console log is kept;
# PASS requires every expected marker to appear.
#   qemu_smoke.sh LOGFILE [extra qemu args...]
set -uo pipefail
LOG=${1:?log file}; shift
BR=$(dirname "$0")/br.sh
{
  sleep 25; printf 'root\n'
  sleep 4
  for c in 'uname -a' 'cat /proc/cpuinfo' 'ls /' 'echo HELLO_RISCVCPU' 'free' 'cat /proc/meminfo | head -3' \
           'dmesg | grep -i -E "Machine model|riscv: base ISA|clint|Run /init" ' 'echo SMOKE_DONE'; do
    printf '%s\n' "$c"; sleep 2
  done
  sleep 3
} | timeout 90 bash "$BR" qemu "$@" > "$LOG" 2>&1
status=PASS
for m in 'Linux version 6.18.7' 'Run /init as init process' 'login:' 'HELLO_RISCVCPU' 'SMOKE_DONE' 'riscv32' \
         'mmu		: none' 'Mem:'; do
  if grep -aq -- "$m" "$LOG"; then echo "found: $m"; else echo "MISSING: $m"; status=FAIL; fi
done
echo "qemu_smoke: $status"
[ "$status" = PASS ]
