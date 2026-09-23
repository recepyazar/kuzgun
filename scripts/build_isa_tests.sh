#!/usr/bin/env bash
# Build riscv-tests ISA suites (p = physical, v = virtual memory) with clang/lld.
# usage: scripts/build_isa_tests.sh <riscv-tests dir> <out dir>
set -e
RT=${1:?riscv-tests dir}
OUT=${2:?out dir}
mkdir -p "$OUT"
CC="clang --target=riscv64-unknown-elf -march=rv64gc_zba_zbb_zbs -mabi=lp64d -mcmodel=medany -mno-relax"
CFLAGS="-static -nostdlib -nostartfiles -fuse-ld=lld -Wno-unused-command-line-argument"

build_p() {   # suite name
  local s=$1
  for src in "$RT"/isa/$s/*.S; do
    local t=$(basename "$src" .S)
    $CC $CFLAGS -I"$RT"/env/p -I"$RT"/isa/macros/scalar -T"$RT"/env/p/link.ld \
      "$src" -o "$OUT/$s-p-$t" 2>/dev/null || echo "build fail: $s-p-$t"
  done
}
build_v() {
  local s=$1
  for src in "$RT"/isa/$s/*.S; do
    local t=$(basename "$src" .S)
    $CC $CFLAGS -O2 -ffreestanding -I"$(dirname "$0")/../sw/include" -DENTROPY=0x$(echo -n $t | md5sum | cut -c1-7) -I"$RT"/env/v -I"$RT"/isa/macros/scalar \
      -T"$RT"/env/v/link.ld "$RT"/env/v/entry.S "$RT"/env/v/*.c "$src" \
      -o "$OUT/$s-v-$t" 2>/dev/null || echo "build fail: $s-v-$t"
  done
}
for s in rv64ui rv64um rv64ua rv64uf rv64ud rv64uc rv64uzba rv64uzbb rv64uzbs rv64mi rv64si; do build_p $s; done
for s in rv64ui rv64um rv64ua rv64uf rv64ud rv64uc rv64uzba rv64uzbb rv64uzbs; do build_v $s; done
ls "$OUT" | wc -l
