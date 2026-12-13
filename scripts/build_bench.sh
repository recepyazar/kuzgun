#!/usr/bin/env bash
# Build riscv-tests benchmarks (and CoreMark if present) for the Kuzgun SoC.
# usage: scripts/build_bench.sh <riscv-tests dir> <out dir> [coremark dir]
# env:   MARCH (default rv64gc), CM_ITER (CoreMark iterations), CM_FLAGS (e.g. -DHAS_FLOAT=0 without F/D),
#        OPT (default -O2), CM_OPT (CoreMark, default -O3 -funroll-loops), BENCHES (default: all),
#        STKSHIFT (stack per hart 2^n bytes, default 17; 11 for the 16 KiB Caravel memory),
#        LDS (linker script in sw/common, default test.ld; chip.ld packs the sections)
set -e
RT=${1:?riscv-tests dir}
OUT=${2:?out dir}
CM=${3:-}
HERE=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$OUT"
CC="clang --target=riscv64-unknown-elf -march=${MARCH:-rv64gc} -mabi=lp64d -mcmodel=medany -mno-relax"
CFLAGS="${OPT:--O2} ${STKSHIFT:+-DSTKSHIFT=$STKSHIFT} -static -nostdlib -ffreestanding -fno-builtin-printf -fno-common -fuse-ld=lld \
  -DPREALLOCATE=1 -I$HERE/sw/include -I$HERE/sw/common -T$HERE/sw/common/${LDS:-test.ld} \
  -Wno-unused-command-line-argument -Wno-implicit-function-declaration -Wno-int-conversion -Wno-implicit-int -Wno-return-type -std=gnu99"
COMMON="$HERE/sw/common/crt.S $HERE/sw/common/syscalls.c"

for b in ${BENCHES:-dhrystone median memcpy mm multiply qsort rsort spmv towers vvadd}; do
  d=$RT/benchmarks/$b
  $CC $CFLAGS -I"$d" $COMMON "$d"/*.c -o "$OUT/$b.riscv" -lm 2>"$OUT/$b.err" \
    || $CC $CFLAGS -I"$d" $COMMON "$d"/*.c -o "$OUT/$b.riscv" 2>"$OUT/$b.err" \
    || echo "build fail: $b (see $OUT/$b.err)"
done

if [ -n "$CM" ] && [ -d "$CM" ]; then
  P=$HERE/sw/coremark
  CMO=${CM_OPT:--O3 -funroll-loops}
  $CC $CFLAGS $CMO -I"$CM" -I"$P" -DITERATIONS=${CM_ITER:-10} \
    -DPERFORMANCE_RUN=1 ${CM_FLAGS:-} -DFLAGS_STR="\"$CMO clang\"" \
    $COMMON "$CM"/core_list_join.c "$CM"/core_main.c "$CM"/core_matrix.c "$CM"/core_state.c \
    "$CM"/core_util.c "$P"/core_portme.c -o "$OUT/coremark.riscv" 2>"$OUT/coremark.err" \
    || echo "build fail: coremark (see $OUT/coremark.err)"
fi
ls "$OUT"/*.riscv
