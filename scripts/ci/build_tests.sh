#!/usr/bin/env bash
# Build every test program set the regressions use (needs clang + lld with
# the RISC-V target, dtc; sources from scripts/ci/fetch_sources.sh):
#   build/isa (riscv-tests), build/arch/elf (riscv-arch-test), build/bench
#   (+ CoreMark), build/bench_cs (bench without mm), build/membench,
#   build/directed
# usage: scripts/ci/build_tests.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")/../.." && pwd)
cd "$HERE"
mkdir -p build
SRC=tools/src
scripts/build_isa_tests.sh "$SRC/riscv-tests" build/isa > build/isa.build.log 2>&1 || { tail -20 build/isa.build.log; exit 1; }
# the same suites compiled for rv64imac (no F/D/B in the code itself), so that
# MIN / TINY-like configurations run them meaningfully; the virtual-memory
# environment needs F, so physical-memory tests only
MARCH=rv64imac MABI=lp64 P_SUITES="rv64ui rv64um rv64ua rv64uc rv64mi rv64si" V_SUITES="" \
  scripts/build_isa_tests.sh "$SRC/riscv-tests" build/isa_imac > build/isa_imac.build.log 2>&1 || { tail -20 build/isa_imac.build.log; exit 1; }
python3 scripts/build_arch_tests.py "$SRC/riscv-arch-test" build/arch > build/arch.build.log 2>&1 || { tail -20 build/arch.build.log; exit 1; }
scripts/build_bench.sh "$SRC/riscv-tests" build/bench "$SRC/coremark" > build/bench.build.log 2>&1
mkdir -p build/bench_cs
for b in build/bench/*.riscv; do
  [ "$(basename "$b")" = mm.riscv ] || ln -sf "../bench/$(basename "$b")" build/bench_cs/
done
# Caravel chip: the benchmarks that fit its 16 KiB (-Os, packed sections, 2 KiB stack)
MARCH=rv64imc OPT=-Os CM_OPT=-Os STKSHIFT=11 LDS=chip.ld CM_ITER=2 CM_FLAGS=-DHAS_FLOAT=0 \
  BENCHES="median multiply towers vvadd" scripts/build_bench.sh "$SRC/riscv-tests" build/bench_chip "$SRC/coremark" \
  > build/bench_chip.build.log 2>&1
scripts/build_membench.sh build/membench > build/membench.build.log 2>&1
scripts/build_directed.sh build/directed > build/directed.build.log 2>&1
# multicore: multi-hart tests (1 / 2 / 4 harts) and per-hart program copies
scripts/build_mh.sh build/mh > build/mh.build.log 2>&1
for n in 2 4; do
  CM_ITER=3 scripts/build_mh_bench.sh "$SRC/coremark" build/mh_bench$n $n > build/mh_bench$n.build.log 2>&1 || echo "build fail: mh_bench$n"
done
grep -h "build fail" build/*.build.log || true
printf "isa %s, isa_imac %s, arch %s, bench_cs %s, membench %s, directed %s\n" \
  "$(ls build/isa | grep -vc '^\.')" "$(ls build/isa_imac | grep -vc '^\.')" "$(ls build/arch/elf | wc -l)" "$(ls build/bench_cs | wc -l)" \
  "$(ls build/membench/*.riscv | wc -l)" "$(ls build/directed | grep -vc '\.')"
