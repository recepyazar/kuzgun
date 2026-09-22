#!/usr/bin/env bash
# Full regression for one configuration: ISA tests (pass/fail + Spike co-sim)
# and benchmarks.  usage: scripts/regress.sh <CFG> [out.log]
CFG=${1:-2W}
HERE=$(cd "$(dirname "$0")/.." && pwd)
SIM=$HERE/build/obj_$CFG/Vkz_soc
OUT=${2:-$HERE/build/regress_$CFG.log}
{
  echo "### config $CFG"
  "$HERE/scripts/cosim_all.sh" "$SIM" "$HERE/build/isa" '*' | tail -n +1
  echo "### benchmarks"
  for b in "$HERE"/build/bench/*.riscv; do
    [ "$(basename "$b")" = mm.riscv ] && continue
    timeout 600 "$SIM" +elf="$b" +uart-quiet +max-cycles=50000000 2>&1 | grep -E "\[kuzgun\]" | tr '\n' ' '
    echo
  done
} > "$OUT" 2>&1
echo "done: $OUT"
