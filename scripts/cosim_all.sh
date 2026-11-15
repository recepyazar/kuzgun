#!/usr/bin/env bash
# Lock-step style co-simulation check: run each test on Kuzgun and Spike and
# compare commit logs (pc, instruction, rd writes).  Also reports whether
# each side passed.  Kuzgun runs with +cosim-counters (cycle reads return
# instret, as on Spike), so programs that print timing compare end to end.
# usage: scripts/cosim_all.sh <sim> <dir> [pattern]
# env: EXTRA (extra simulator plusargs), MAXCYC, TMO (seconds), DIFFOPT (e.g. --skip-counters),
#      SPIKE_ARGS (extra Spike options)
SIM=${1:?sim}; DIR=${2:?dir}; PAT=${3:-*}
PATH=$(cd "$(dirname "$0")/.." && pwd)/tools/install/bin:$PATH   # project-local spike
TMP=$(mktemp -d)
match=0; mism=0; sfail=0
for t in "$DIR"/$PAT; do
  [ -f "$t" ] || continue
  n=$(basename "$t")
  timeout ${TMO:-300} "$SIM" +elf="$t" +trace="$TMP/k" +max-cycles=${MAXCYC:-5000000} +quiet +uart-quiet +cosim-counters $EXTRA >/dev/null 2>&1; krc=$?
  timeout ${TMO:-300} spike --isa=${SPIKE_ISA:-rv64gcb_zicntr} ${SPIKE_ARGS:-} -l --log-commits "$t" 2>"$TMP/s" >/dev/null; src=$?
  [ $src = 0 ] || sfail=$((sfail+1))
  res=$(python3 "$(dirname "$0")/cosim_diff.py" "$TMP/k" "$TMP/s" $DIFFOPT 2>&1 | head -1)
  if [[ $res == OK* ]]; then match=$((match+1)); tag=MATCH; else mism=$((mism+1)); tag="MISMATCH ($res, $(grep -c "^core" "$TMP/s") commits)"; fi
  printf "%-28s kuzgun=%-4s spike=%-4s %s\n" "$n" "$([ $krc = 0 ] && echo pass || echo fail)" \
    "$([ $src = 0 ] && echo pass || echo fail)" "$tag"
done
# (spike-fail: tests the reference itself fails; a MATCH there only means
# both stopped at the same point, so such tests check little)
echo "MATCH=$match MISMATCH=$mism spike-fail=$sfail"
rm -rf "$TMP"
