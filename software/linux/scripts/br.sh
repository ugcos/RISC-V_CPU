#!/usr/bin/env bash
# Buildroot driver for the riscvcpu NOMMU Linux. Runs inside WSL; sources and output stay in the
# WSL filesystem (~/linux-nommu), configuration comes from this worktree's br2-external.
#   br.sh config        load riscvcpu_nommu_defconfig and print the effective target options
#   br.sh build         full build (log: ~/linux-nommu/out/build.log)
#   br.sh qemu [args]   boot output/images/Image in the built host QEMU (RV32IMA, no MMU)
set -euo pipefail
BR_VER=2026.08.1
TOP=$HOME/linux-nommu
BR=$TOP/buildroot-$BR_VER
OUT=$TOP/out
EXT=$(cd "$(dirname "$0")/../br2-external" && pwd)
# WSL appends Windows directories (with spaces) to PATH; Buildroot refuses such a PATH.
export PATH=$HOME/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin BR2_DL_DIR=$TOP/dl
case "${1:-}" in
  config)
    make -s -C "$BR" O="$OUT" BR2_EXTERNAL="$EXT" riscvcpu_nommu_defconfig
    grep -E '^BR2_(riscv|RISCV|BINFMT|TOOLCHAIN_BUILDROOT_UCLIBC|TARGET_ROOTFS_|PACKAGE_HOST_QEMU|LINUX_KERNEL_CUSTOM_VERSION_VALUE|GCC_TARGET)' "$OUT/.config"
    grep -E '^# BR2_RISCV_ISA_RV[CFD] ' "$OUT/.config" || true ;;
  build)
    make -C "$OUT" 2>&1 | tee "$OUT/build.log" | grep -E '^>>> ' ;;
  dirclean)
    shift; for p in "$@"; do make -s -C "$OUT" "$p-dirclean"; done ;;
  status)
    grep -E '^>>> ' "$OUT/build.log" | tail -3; tail -2 "$OUT/build.log" ;;
  qemu)
    shift
    "$OUT/host/bin/qemu-system-riscv32" -M virt -bios none -m 128M \
      -cpu rv32,mmu=off,c=false,f=false,d=false,zfa=false,zba=false,zbb=false,zbc=false,zbs=false \
      -kernel "$OUT/images/Image" -append "console=ttyS0 earlycon" -nographic "$@" ;;
  *) echo "usage: $0 config|build|qemu" >&2; exit 2 ;;
esac
