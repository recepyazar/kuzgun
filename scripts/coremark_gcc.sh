#!/usr/bin/env bash
# CoreMark/MHz with GCC and the flag sets commonly used for published RISC-V
# results, so the number is comparable with other cores (the regular bench
# build uses clang).  Needs the xPack riscv-none-elf-gcc in tools/install
# (scripts/setup_tools.sh gcc) and the CoreMark sources.
# usage: scripts/coremark_gcc.sh <sim> <coremark dir> [iterations] [out dir]
# output: one line per (flag set, -march): CoreMark/MHz = iterations * 1e6 / cycles
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
SIM=${1:?sim}; CM=${2:?coremark dir}; IT=${3:-20}; OUT=${4:-$HERE/build/coremark_gcc}
GCC=$(ls -d "$HERE"/tools/install/xpack-riscv-none-elf-gcc-*/bin/riscv-none-elf-gcc | tail -1)
mkdir -p "$OUT"
P=$HERE/sw/coremark
declare -A FLAGS=(
  # SiFive's published CoreMark flags
  [sifive]="-O2 -fno-common -funroll-loops -finline-functions --param max-inline-insns-auto=20 -falign-functions=4 -falign-jumps=4 -falign-loops=4"
  # aggressive set seen in vendor reports
  [o3]="-O3 -funroll-all-loops -finline-limit=600 -ftree-dominator-opts -fno-if-conversion2 -fselective-scheduling -fno-code-hoisting -fno-common -falign-functions=16 -falign-jumps=4 -falign-loops=4"
)
for f in sifive o3; do
  for m in rv64gc rv64gc_zba_zbb_zbs; do
    e=$OUT/coremark_${f}_$m.riscv
    "$GCC" -march=$m -mabi=lp64d -mcmodel=medany -static -nostdlib -nostartfiles ${FLAGS[$f]} \
      -DPREALLOCATE=1 -I"$HERE/sw/include" -I"$HERE/sw/common" -I"$CM" -I"$P" -T"$HERE/sw/common/test.ld" \
      -DITERATIONS=$IT -DPERFORMANCE_RUN=1 -DFLAGS_STR="\"gcc ${FLAGS[$f]}\"" \
      "$HERE/sw/common/crt.S" "$HERE/sw/common/syscalls.c" \
      "$CM"/core_list_join.c "$CM"/core_main.c "$CM"/core_matrix.c "$CM"/core_state.c "$CM"/core_util.c \
      "$P"/core_portme.c -o "$e" -lgcc 2> "$e.cc.log" || { echo "$f $m: build failed (see $e.cc.log)"; continue; }
    log=$e.log
    "$SIM" +elf="$e" +max-cycles=400000000 > "$log" 2>&1 || true
    ticks=$(grep -oE 'Total ticks *: *[0-9]+' "$log" | grep -oE '[0-9]+$' || true)
    crc=$(grep -q 'Correct operation validated' "$log" && echo ok || echo "CRC?")
    if [ -n "$ticks" ]; then
      printf "%-7s %-20s iterations=%s cycles=%s CoreMark/MHz=%s (%s)\n" "$f" "$m" "$IT" "$ticks" \
        "$(python3 -c "print(round($IT * 1e6 / $ticks, 2))")" "$crc"
    else
      echo "$f $m: no result (see $log)"
    fi
  done
done
