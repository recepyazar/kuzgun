#!/usr/bin/env bash
# Constrained-random stress campaign: each iteration picks (from its seed) a
# test and a random memory-system configuration (DRAM latency / bandwidth /
# jitter / grant stalls, chicken bits, prefetch distance) and co-simulates it
# against Spike (scripts/cosim_all.sh).  The architectural result does not
# depend on timing, so any mismatch is a bug.
# usage: scripts/stress.sh <sim> <iterations> [first-seed]
# env:   JOBS (parallel runs, default 2), SUITES (test dirs), SUITE_W (suite
#        weights, default "4 3 3"), OUT (result dir), XRAND=1 (also randomise
#        the state reset does not set: use with a `make xrand` simulator)
# output: $OUT/results.txt (one line per run), $OUT/fail.txt (repro commands)
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
SIM=$(realpath "${1:?sim}"); N=${2:?iterations}; S0=${3:-1}
SUITES=${SUITES:-"$HERE/build/isa $HERE/build/bench_cs $HERE/build/membench"}
OUT=${OUT:-$HERE/build/stress}
mkdir -p "$OUT"
# ISA tests with known, benign Spike differences
SKIP='rv64mi-p-mcsr|rv64ua-p-lrsc|rv64ua-v-lrsc|rv64mi-p-ma_fetch|rv64mi-p-pmpaddr|rv64ui-[pv]-ma_data'

# one test list per suite; each run first picks a suite (weights: SUITE_W)
ns=0
for d in $SUITES; do
  : > "$OUT/tests.$ns"
  for t in "$d"/*; do
    [ -f "$t" ] || continue
    [[ $(basename "$t") =~ ^($SKIP)$ ]] && continue
    echo "$t" >> "$OUT/tests.$ns"
  done
  [ -s "$OUT/tests.$ns" ] || { echo "no tests in $d"; exit 1; }
  ns=$((ns + 1))
done
read -r -a SW <<< "${SUITE_W:-4 3 3}"
: > "$OUT/suites.lst"
for ((i = 0; i < ns; i++)); do for ((k = 0; k < ${SW[i]:-1}; k++)); do echo $i >> "$OUT/suites.lst"; done; done

run_one() {  # <seed>
  local seed=$1
  RANDOM=$seed
  local sl tests; mapfile -t sl < "$OUT/suites.lst"
  mapfile -t tests < "$OUT/tests.${sl[$((RANDOM % ${#sl[@]}))]}"
  local t=${tests[$((RANDOM % ${#tests[@]}))]}
  # (no command substitution here: a subshell would re-seed RANDOM)
  local P
  pick() { local a=("$@"); P=${a[$((RANDOM % ${#a[@]}))]}; }
  local args="+stress-seed=$seed"
  pick 1 2 5 20 100 100 300; args+=" +mem-lat=$P"
  pick 1 2 4 4 8 16;         args+=" +mem-ii=$P"
  pick 0 0 3 10 50 200;      args+=" +mem-jitter=$P"
  pick 0 0 8 32 64 110;      args+=" +mem-stall=$P"
  local b
  for b in no-l2 no-nb no-pf no-inb no-ipf no-ldwake bp-1rd csr-flush-all; do
    [ $((RANDOM % 4)) = 0 ] && args+=" +$b"
  done
  [ $((RANDOM % 4)) = 0 ] && args+=" +pf-dist=$((1 + RANDOM % 15))"
  [ "${XRAND:-0}" = 1 ] && args+=" +verilator+rand+reset+2 +verilator+seed+$seed"
  local tmo=300 maxc=5000000
  case $t in */membench/*) tmo=2400 maxc=80000000 ;; */bench*) tmo=1200 maxc=20000000 ;; esac
  local res
  res=$(EXTRA="$args" TMO=$tmo MAXCYC=$maxc "$HERE/scripts/cosim_all.sh" "$SIM" "$(dirname "$t")" \
        "$(basename "$t")" 2>&1 | head -1)
  local st=PASS
  [[ $res == *" MATCH"* && $res == *"kuzgun=pass"* ]] || st=FAIL
  echo "$st seed=$seed $(basename "$t") $args :: $res" >> "$OUT/results.txt"
  if [ $st = FAIL ]; then
    echo "EXTRA='$args' TMO=$tmo MAXCYC=$maxc scripts/cosim_all.sh $SIM $(dirname "$t") $(basename "$t")" \
      >> "$OUT/fail.txt"
  fi
}
export -f run_one; export HERE SIM OUT XRAND

seq "$S0" $((S0 + N - 1)) | xargs -P "${JOBS:-2}" -I{} bash -c 'run_one {}'
p=$(grep -c '^PASS' "$OUT/results.txt" 2>/dev/null); f=$(grep -c '^FAIL' "$OUT/results.txt" 2>/dev/null)
echo "stress: PASS=${p:-0} FAIL=${f:-0}  ($OUT/results.txt)"
