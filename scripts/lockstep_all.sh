#!/usr/bin/env bash
# Lock-step co-simulation (+cosim: Spike linked into the testbench, compared
# at every commit / trap) over a directory of tests.
# usage: scripts/lockstep_all.sh <sim> <dir> [pattern]
# env:   EXTRA (plusargs), MAXCYC (default 20000000), TMO (s, default 600), JOBS (default 2)
# Tests listed in scripts/na_tests.txt (features Kuzgun does not implement)
# are reported N/A instead of TESTFAIL.
set -uo pipefail
SIM=$(realpath "${1:?sim}"); DIR=${2:?dir}; PAT=${3:-*}
run() {
  local t=$1 out rc
  out=$(timeout ${TMO:-600} "$SIM" +elf="$t" +quiet +uart-quiet +cosim +max-cycles=${MAXCYC:-20000000} ${EXTRA:-} 2>&1)
  rc=$?
  if [[ $out == *"matched Spike"* && $rc == 0 ]]; then
    printf "%-36s OK   %s\n" "$(basename "$t")" "$(grep -o '[0-9]* commits, [0-9]* traps ([0-9]* interrupts)' <<< "$out")"
  elif [[ $rc == 124 && $out != *"[cosim] MISMATCH"* ]]; then
    printf "%-36s HUNG (killed after ${TMO:-600} s, no mismatch seen)\n" "$(basename "$t")"
  elif [[ $out == *"matched Spike"* ]] && na=$(awk -v t="$(basename "$t")" '$1==t{$1=""; print substr($0,2); f=1} END{exit !f}' "$NA_LIST"); then
    printf "%-36s N/A  (%s)\n" "$(basename "$t")" "$na"
  elif [[ $out == *"matched Spike"* ]]; then
    printf "%-36s TESTFAIL (rc=%d, lock-step clean)\n" "$(basename "$t")" $rc
  else
    printf "%-36s MISMATCH %s\n" "$(basename "$t")" "$(grep -m1 '\[cosim\] MISMATCH' <<< "$out" | cut -c1-200)"
  fi
}
NA_LIST=$(dirname "$(realpath "$0")")/na_tests.txt
export -f run; export SIM MAXCYC TMO EXTRA NA_LIST
# (build logs next to the programs: .err / .log / .cmd / .S are not tests)
ls "$DIR"/$PAT | grep -v '/\.' | grep -vE '\.(err|log|cmd|S|ld|txt)$' | xargs -P "${JOBS:-2}" -I{} bash -c 'run {}' | sort > /tmp/lockstep.$$
cat /tmp/lockstep.$$
echo "OK=$(grep -c ' OK ' /tmp/lockstep.$$) TESTFAIL=$(grep -c ' TESTFAIL ' /tmp/lockstep.$$) MISMATCH=$(grep -c ' MISMATCH ' /tmp/lockstep.$$) HUNG=$(grep -c ' HUNG ' /tmp/lockstep.$$) N/A=$(grep -c ' N/A ' /tmp/lockstep.$$)"
rm -f /tmp/lockstep.$$
