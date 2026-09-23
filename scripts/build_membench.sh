#!/usr/bin/env bash
# Build the memory-hierarchy microbenchmarks (sw/membench) for the Kuzgun SoC.
# usage: scripts/build_membench.sh <out dir>
set -e
OUT=${1:?out dir}
HERE=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$OUT"
CC="clang --target=riscv64-unknown-elf -march=${MARCH:-rv64gc} -mabi=lp64d -mcmodel=medany -mno-relax"
CFLAGS="-O2 -static -nostdlib -ffreestanding -fno-builtin-printf -fno-common -fuse-ld=lld \
  -I$HERE/sw/include -I$HERE/sw/common -T$HERE/sw/common/test.ld -Wno-unused-command-line-argument"
COMMON="$HERE/sw/common/crt.S $HERE/sw/common/syscalls.c"
SRC=$HERE/sw/membench/membench.c
KB=1024; MB=$((1024 * 1024))
build() { $CC $CFLAGS "${@:2}" $COMMON "$SRC" -o "$OUT/$1.riscv"; }
#            name         kernel       working set          repetitions
build stream_l2   -DK_STREAM -DBYTES=$((96 * KB))  -DREPS=8   # fits in L2, not in L1
build stream_mem  -DK_STREAM -DBYTES=$((3 * MB))   -DREPS=2   # DRAM streaming
build sum_mem     -DK_SUM    -DBYTES=$((2 * MB))   -DREPS=2   # read-only streaming
build ptr_l2      -DK_PTR    -DBYTES=$((128 * KB)) -DREPS=16  # latency, L2 resident
build ptr_mem     -DK_PTR    -DBYTES=$((2 * MB))   -DREPS=1   # latency, DRAM
build gups_mem    -DK_GUPS   -DBYTES=$((2 * MB))   -DREPS=2   # independent random misses
ls "$OUT"/*.riscv
