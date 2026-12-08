#!/usr/bin/env bash
# Build one copy of CoreMark and of sw/mh/stream.c (STREAM-like bandwidth
# kernel) per hart for the multi-hart throughput runs:
# copy h is linked at 0x80000000 + h * 2 MiB (no data shared: the L1s are not
# coherent yet), every hart runs main, only hart 0 prints, each hart reports
# to the test device.  Run: Vkz_soc (NUM_HARTS = n) +elf-hart=<out>/coremark_0 ...
# (or stream_0 ...)
# usage: scripts/build_mh_bench.sh <coremark dir> <out dir> [harts=4]
# env:   CM_ITER (iterations per hart, default 10), MARCH, CM_FLAGS
set -e
CM=${1:?coremark dir}
OUT=${2:?out dir}
NH=${3:-4}
HERE=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$OUT"
CC="clang --target=riscv64-unknown-elf -march=${MARCH:-rv64gc} -mabi=lp64d -mcmodel=medany -mno-relax"
P=$HERE/sw/coremark
for h in $(seq 0 $((NH - 1))); do
  base=$(printf '0x%x' $((0x80000000 + h * 0x200000)))
  sed "s/\. = 0x80000000;/. = $base;/" "$HERE/sw/common/test.ld" > "$OUT/test_$h.ld"
  $CC -O3 -funroll-loops -static -nostdlib -ffreestanding -fno-builtin-printf -fno-common -fuse-ld=lld \
    -DPREALLOCATE=1 -DKZ_MH=1 -I"$HERE/sw/include" -I"$HERE/sw/common" -T"$OUT/test_$h.ld" \
    -Wno-unused-command-line-argument -Wno-implicit-function-declaration -Wno-int-conversion \
    -Wno-implicit-int -Wno-return-type -std=gnu99 \
    -I"$CM" -I"$P" -DITERATIONS=${CM_ITER:-10} -DPERFORMANCE_RUN=1 ${CM_FLAGS:-} \
    -DFLAGS_STR="\"-O3 -funroll-loops clang\"" \
    "$HERE/sw/common/crt.S" "$HERE/sw/common/syscalls.c" "$CM"/core_list_join.c "$CM"/core_main.c \
    "$CM"/core_matrix.c "$CM"/core_state.c "$CM"/core_util.c "$P"/core_portme.c \
    -o "$OUT/coremark_$h" 2> "$OUT/coremark_$h.err" || { echo "build fail: coremark_$h"; cat "$OUT/coremark_$h.err"; exit 1; }
done
for h in $(seq 0 $((NH - 1))); do
  $CC -O2 -static -nostdlib -ffreestanding -fno-builtin-printf -fno-common -fuse-ld=lld \
    -DPREALLOCATE=1 -DKZ_MH=1 -I"$HERE/sw/include" -I"$HERE/sw/common" -T"$OUT/test_$h.ld" \
    -Wno-unused-command-line-argument -std=gnu99 \
    "$HERE/sw/common/crt.S" "$HERE/sw/common/syscalls.c" "$HERE/sw/mh/stream.c" \
    -o "$OUT/stream_$h" 2> "$OUT/stream_$h.err" || { echo "build fail: stream_$h"; cat "$OUT/stream_$h.err"; exit 1; }
done
# random coherence stress (shared data: needs the coherent build, NUM_HARTS = NH)
for h in $(seq 0 $((NH - 1))); do
  $CC -O2 -static -nostdlib -ffreestanding -fno-builtin-printf -fno-common -fuse-ld=lld \
    -DPREALLOCATE=1 -DKZ_MH=1 -DNH=$NH -I"$HERE/sw/include" -I"$HERE/sw/common" -T"$OUT/test_$h.ld" \
    -Wno-unused-command-line-argument -std=gnu99 \
    "$HERE/sw/common/crt.S" "$HERE/sw/common/syscalls.c" "$HERE/sw/mh/stress.c" \
    -o "$OUT/stress_$h" 2> "$OUT/stress_$h.err" || { echo "build fail: stress_$h"; cat "$OUT/stress_$h.err"; exit 1; }
done
# shared-data kernels: coherence cost (needs the coherent build, NUM_HARTS = NH)
for h in $(seq 0 $((NH - 1))); do
  $CC -O2 -static -nostdlib -ffreestanding -fno-builtin-printf -fno-common -fuse-ld=lld \
    -DPREALLOCATE=1 -DKZ_MH=1 -DNH=$NH -I"$HERE/sw/include" -I"$HERE/sw/common" -T"$OUT/test_$h.ld" \
    -Wno-unused-command-line-argument -std=gnu99 \
    "$HERE/sw/common/crt.S" "$HERE/sw/common/syscalls.c" "$HERE/sw/mh/share.c" \
    -o "$OUT/share_$h" 2> "$OUT/share_$h.err" || { echo "build fail: share_$h"; cat "$OUT/share_$h.err"; exit 1; }
done
ls "$OUT"
