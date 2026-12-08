#!/usr/bin/env bash
# Build the Sv32 Linux DTB from linux/dts/riscvcpu-linux-mmu.dts (runs in WSL, uses the kernel tree's dtc).
#   build_mmu_dtb.sh OUT.dtb MEMORY_BYTES UART_CLOCK [EXTRA_BOOTARGS]   (e.g. "initcall_debug ignore_loglevel")
#   board:      build_mmu_dtb.sh riscvcpu-mmu-256m.dtb 0x10000000 100000000   (divisor 54, as rvmon)
#   simulation: build_mmu_dtb.sh sim-mmu.dtb 0x04000000 1843200              (divisor 1, as rvmon -DSIM)
set -euo pipefail
OUT=${1:?out.dtb}; MEM=${2:?memory bytes}; CLK=${3:?uart clock}; EXTRA=${4:-}
DTC=$HOME/linux-mmu/out/build/linux-6.18.7/scripts/dtc/dtc
SRC=$(cd "$(dirname "$0")/../dts" && pwd)/riscvcpu-linux-mmu.dts
# NPU_SOC=1 (environment): keep the NPU node of soc_linux_npu_top (docs/soc/linux_npu_eth_plan.md); otherwise drop it
# and declare the console UART as "altr,16550-FIFO128" (its 128-entry TX / 256-entry RX FIFOs, UART_TX/RX_DEPTH): the polled
# 8250 driver then writes 128 TX bytes per 10 ms poll instead of 16; "ns16550a" stays second for earlycon
if [ "${NPU_SOC:-0}" = 1 ]; then NPU_SED=(-e "/^#ifdef NPU_SOC/d" -e "/^#endif/d"
  -e 's/compatible = "ns16550a";/compatible = "altr,16550-FIFO128", "ns16550a";/'); else NPU_SED=(-e "/^#ifdef NPU_SOC/,/^#endif/d"); fi
sed "${NPU_SED[@]}" -e "s/MEMORY_BYTES/$MEM/" -e "s/UART_CLOCK/$CLK/" -e "s/earlycon\";/earlycon${EXTRA:+ $EXTRA}\";/" "$SRC" | "$DTC" -q -I dts -O dtb -o "$OUT" -
echo "$OUT $(sha256sum "$OUT" | cut -c1-16)"
