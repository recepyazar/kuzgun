#!/usr/bin/env bash
# Build the directed tests in sw/directed (self-checking, tohost result).
# usage: scripts/build_directed.sh <out dir>
set -e
OUT=${1:?out dir}
HERE=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$OUT"
for s in "$HERE"/sw/directed/*.S; do
  clang --target=riscv64-unknown-elf -march=rv64gc -mabi=lp64d -mcmodel=medany -mno-relax -static \
    -nostdlib -nostartfiles -fuse-ld=lld -Wno-unused-command-line-argument \
    -T"$HERE"/sw/arch_test/link.ld "$s" -o "$OUT/$(basename "$s" .S)"
done
ls "$OUT"
