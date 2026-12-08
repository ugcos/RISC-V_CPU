#!/usr/bin/env bash
# Scan built ELF images for instructions outside RV32IMA_Zicsr_Zifencei:
# compressed instructions (c.* mnemonics with -M no-aliases), F/D instructions,
# and FP CSR accesses. Data words that objdump shows as ".insn" are reported
# separately and are not instructions the CPU decodes.
# Usage: isa_scan.sh ELF...   (exit 1 if anything is found)
set -uo pipefail
OBJDUMP=${OBJDUMP:-$HOME/linux-nommu/out/host/bin/riscv32-buildroot-linux-uclibc-objdump}
FP_OPS='fl[wdq]|fs[wdq]|fn?m(add|sub)\.[sdq]|f(add|sub|mul|div|sqrt|min|max)\.[sdq]|fsgnjn?x?\.[sdq]|fcvt\.|fmv\.|f(eq|lt|le)\.[sdq]|fclass\.|frrm|fsrm|frflags|fsflags|frcsr|fscsr'
bad=0
for elf in "$@"; do
  dis=$("$OBJDUMP" -d -M no-aliases "$elf") || { echo "$elf: objdump failed"; bad=1; continue; }
  insns=$(grep -cE '^\s*[0-9a-f]+:\s' <<<"$dis")
  comp=$(grep -cE '^\s*[0-9a-f]+:\s+[0-9a-f]+\s+c\.[a-z]' <<<"$dis")
  fp=$(grep -cE "^\s*[0-9a-f]+:\s+[0-9a-f]+\s+($FP_OPS)\s" <<<"$dis")
  fpcsr=$(grep -cE '^\s*[0-9a-f]+:\s+[0-9a-f]+\s+csrr?[wsc]?i?\s.*\b(fflags|frm|fcsr)\b' <<<"$dis")
  dataw=$(grep -cE '^\s*[0-9a-f]+:\s+[0-9a-f]+\s+\.insn' <<<"$dis")
  printf '%s: instructions=%d compressed=%d fp=%d fp_csr=%d insn_data_words=%d\n' \
    "$elf" "$insns" "$comp" "$fp" "$fpcsr" "$dataw"
  if (( comp || fp || fpcsr )); then
    bad=1
    grep -nE "^\s*[0-9a-f]+:\s+[0-9a-f]+\s+(c\.[a-z]|($FP_OPS)\s)|\b(fflags|frm|fcsr)\b" <<<"$dis" | head -5
  fi
done
exit $bad
