#!/usr/bin/env bash
# Build the Linux bring-up image for the Kuzgun SoC with clang/lld:
#   Linux (tinyconfig + sw/linux/kuzgun_kernel.config, initramfs with /init)
#   OpenSBI generic fw_payload at 0x80000000 with the kernel as payload
# usage: scripts/build_linux.sh <linux src> <opensbi src> <work dir>
# env:   SMP=1: SMP kernel (sw/linux/kuzgun_kernel_smp.config on top), for the
#        multi-hart SoC (run with +dtb=sw/linux/kuzgun_smp2.dtb on NUM_HARTS = 2)
# output: <work dir>/fw_payload.elf  (run with +dtb=sw/linux/kuzgun.dtb)
set -e
LINUX=${1:?linux source}
OSBI=${2:?opensbi source}
WORK=$(mkdir -p "${3:?work dir}" && cd "$3" && pwd)
HERE=$(cd "$(dirname "$0")/.." && pwd)
L=$HERE/sw/linux

# user space: minimal static /init (raw syscalls, no libc)
clang --target=riscv64-unknown-linux-gnu -march=rv64gc_zba_zbb_zbs -mabi=lp64d -O2 -static -nostdlib \
  -ffreestanding -fno-stack-protector -fuse-ld=lld "$L/init.c" -o "$WORK/init"
cat > "$WORK/initramfs.list" <<EOF
dir /dev 755 0 0
nod /dev/console 600 0 0 c 5 1
dir /proc 755 0 0
dir /sys 755 0 0
file /init $WORK/init 755 0 0
EOF
for d in kuzgun kuzgun_plic kuzgun_smp2 kuzgun_smp2_plic kuzgun_smp4 kuzgun_smp4_plic; do
  dtc -I dts -O dtb -o "$L/$d.dtb" "$L/$d.dts"
done

# kernel: apply local backports (idempotent)
for p in "$L"/patches/*.patch; do
  [ -f "$p" ] || continue
  if patch -d "$LINUX" -p1 -R --dry-run -s -f < "$p" >/dev/null 2>&1; then
    echo "already applied: $(basename "$p")"
  else
    patch -d "$LINUX" -p1 -s -f < "$p"
  fi
done
KB=$WORK/build-linux
sed "s#^CONFIG_INITRAMFS_SOURCE=.*#CONFIG_INITRAMFS_SOURCE=\"$WORK/initramfs.list\"#" \
  "$L/kuzgun_kernel.config" > "$WORK/kernel.fragment"
if [ "${SMP:-0}" = 1 ]; then cat "$L/kuzgun_kernel_smp.config" >> "$WORK/kernel.fragment"; fi
make -C "$LINUX" ARCH=riscv LLVM=1 O="$KB" tinyconfig
"$LINUX/scripts/kconfig/merge_config.sh" -m -O "$KB" "$KB/.config" "$WORK/kernel.fragment"
make -C "$LINUX" ARCH=riscv LLVM=1 O="$KB" olddefconfig
grep -q '^CONFIG_RISCV_ISA_ZBB=y' "$KB/.config" || { echo "error: CONFIG_RISCV_ISA_ZBB not enabled (toolchain check failed)"; exit 1; }
make -C "$LINUX" ARCH=riscv LLVM=1 O="$KB" -j"$(nproc)" Image

# OpenSBI with the kernel as payload
OB=$WORK/build-opensbi
rm -rf "$OB"
make -C "$OSBI" PLATFORM=generic LLVM=1 FW_PIC=n FW_TEXT_START=0x80000000 \
  FW_PAYLOAD_PATH="$KB/arch/riscv/boot/Image" O="$OB" -j"$(nproc)"
cp "$OB/platform/generic/firmware/fw_payload.elf" "$WORK/fw_payload.elf"
echo "built $WORK/fw_payload.elf"
