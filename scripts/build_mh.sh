#!/usr/bin/env bash
# Build the multi-hart tests in sw/mh for 1, 2 and 4 harts
# (<name>_h<n>; run each on a build with NUM_HARTS = n).  They report through
# the sifive,test0 device per hart, not tohost.
# usage: scripts/build_mh.sh <out dir>
set -e
OUT=${1:?out dir}
HERE=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$OUT"
for s in "$HERE"/sw/mh/*.S; do
  for n in 1 2 4 8; do
    clang --target=riscv64-unknown-elf -march=rv64gc -mabi=lp64d -mcmodel=medany -mno-relax -static \
      -nostdlib -nostartfiles -fuse-ld=lld -Wno-unused-command-line-argument -DNHARTS=$n \
      -T"$HERE"/sw/arch_test/link.ld "$s" -o "$OUT/$(basename "$s" .S)_h$n"
  done
done
ls "$OUT"
