#!/usr/bin/env bash
# Line + toggle coverage of the RTL over a set of tests.
# usage: scripts/coverage.sh <coverage sim (make cov)> <out dir> <test dir|elf> ...
# env:   JOBS (default 2), MAXCYC (default 20000000), EXTRA (plusargs)
# output: <out>/merged.dat, <out>/annotate/ (sources with hit counts; lines
#         marked %000000 were never reached), <out>/summary.txt (per file)
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
SIM=$(realpath "${1:?coverage sim}"); OUT=${2:?out dir}; shift 2
VC=$HERE/tools/install/bin/verilator_coverage
mkdir -p "$OUT/dat"
OUT=$(realpath "$OUT")

for a in "$@"; do
  if [ -d "$a" ]; then ls "$a"/* ; else echo "$a"; fi
done | grep -v '/\.' > "$OUT/tests.lst"

run() {  # <elf>
  local t=$1 n
  n=$(echo "$t" | sed 's|.*/build/||; s|/|_|g')
  timeout 3600 "$SIM" +elf="$t" +quiet +uart-quiet +max-cycles=${MAXCYC:-20000000} ${EXTRA:-} \
    +cov="$OUT/dat/$n.dat" > /dev/null 2>&1
  [ -f "$OUT/dat/$n.dat" ] || echo "no coverage from $t" >&2
}
export -f run; export SIM OUT MAXCYC EXTRA
# (a .dat file is ~20 MB: merge every 20 runs and delete the parts)
rm -f "$OUT/merged.dat"
split -l 20 "$OUT/tests.lst" "$OUT/chunk."
for c in "$OUT"/chunk.*; do
  xargs -P "${JOBS:-2}" -I{} bash -c 'run {}' < "$c"
  "$VC" --write "$OUT/merged.tmp" $( [ -f "$OUT/merged.dat" ] && echo "$OUT/merged.dat") "$OUT"/dat/*.dat > /dev/null
  mv "$OUT/merged.tmp" "$OUT/merged.dat"; rm -f "$OUT"/dat/*.dat "$c"
  echo "merged $(basename "$c")" >&2
done
rm -rf "$OUT/annotate"
"$VC" --annotate "$OUT/annotate" --annotate-min 1 "$OUT/merged.dat" | tail -1 | tee "$OUT/summary.txt"
# per file: coverage points and points never hit
{
  printf "%-36s %8s %8s %6s\n" file points missed hit%
  for f in "$OUT"/annotate/*.sv; do
    tot=$(grep -cE '^[ %][0-9]{6}' "$f"); mis=$(grep -cE '^%0{6}' "$f")
    [ "$tot" -gt 0 ] || continue
    printf "%-36s %8d %8d %5.1f%%\n" "$(basename "$f")" "$tot" "$mis" "$(echo "100*($tot-$mis)/$tot" | bc -l)"
  done | sort -k4 -n
} | tee -a "$OUT/summary.txt"
