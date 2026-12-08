#!/usr/bin/env bash
# Buildroot driver for the riscvcpu Sv32 (MMU) Linux. Runs inside WSL; output stays in ~/linux-mmu,
# configuration comes from this worktree's br2-external. The Buildroot source tree and the host QEMU
# (11.0.0) are reused read-only from ~/linux-nommu; the download cache is a hard-linked copy so that
# new downloads (OpenSBI, musl) never land in the NOMMU tree.
#   br-mmu.sh config        load riscvcpu_mmu_defconfig and print the effective target options
#   br-mmu.sh build         full build (log: ~/linux-mmu/out/build.log)
#   br-mmu.sh qemu [pmp]    boot fw_jump.bin + Image on QEMU virt with a bare rv32i CPU that only has
#                           the extensions planned for the hardware; pmp=0 (default) or pmp=16
set -euo pipefail
BR_VER=2026.08.1
SRC=$HOME/linux-nommu
TOP=$HOME/linux-mmu
BR=$SRC/buildroot-$BR_VER
OUT=$TOP/out
QEMU=$SRC/out/host/bin/qemu-system-riscv32
EXT=$(cd "$(dirname "$0")/../br2-external" && pwd)
export PATH=$HOME/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin BR2_DL_DIR=$TOP/dl
mkdir -p "$TOP"
[ -d "$TOP/dl" ] || cp -al "$SRC/dl" "$TOP/dl"
# Hardware-planned ISA: RV32IMA, Zicsr, Zifencei, Zicntr, M/S/U, Sv32, Svade (A/D faults, no hardware update),
# no C/F/D, no Sstc (timer through SBI), no Zicbo*/Zawrs/Zihintpause, no Sdtrig triggers (debug=false).
CPU="rv32i,debug=false,m=true,a=true,s=true,u=true,zicsr=true,zifencei=true,zicntr=true,mmu=true,sv32=true,svade=true,svadu=false"
case "${1:-}" in
  config)
    make -s -C "$BR" O="$OUT" BR2_EXTERNAL="$EXT" riscvcpu_mmu_defconfig
    grep -E '^BR2_(riscv|RISCV|TOOLCHAIN_BUILDROOT_|TARGET_ROOTFS_|TARGET_OPENSBI|LINUX_KERNEL_CUSTOM_VERSION_VALUE|GCC_TARGET|PACKAGE_RISCVCPU)' "$OUT/.config"
    grep -E '^# BR2_RISCV_ISA_RV[CFD] ' "$OUT/.config" || true ;;
  build)
    make -C "$OUT" 2>&1 | tee "$OUT/build.log" | grep -E '^>>> ' ;;
  linux)
    # re-read the kernel config fragment and rebuild Image (initramfs included); log: ~/linux-mmu/out/linux.log
    make -C "$OUT" linux-reconfigure all 2>&1 | tee "$OUT/linux.log" | grep -E '^>>> ' ;;
  dirclean)
    shift; for p in "$@"; do make -s -C "$OUT" "$p-dirclean"; done ;;
  qemu)
    shift
    pmp=${1:-0}; [ $# -gt 0 ] && shift
    if [ "$pmp" = 0 ]; then cpu="$CPU,pmp=false"; else cpu="$CPU,pmp=true,num-pmp-regions=$pmp"; fi
    "$QEMU" -M virt -m 256M -smp 1 -cpu "$cpu" -bios "$OUT/images/fw_jump.bin" \
      -kernel "$OUT/images/Image" -append "console=ttyS0 earlycon" -nographic "$@" ;;
  *) echo "usage: $0 config|build|dirclean PKG...|qemu [pmp]" >&2; exit 2 ;;
esac
