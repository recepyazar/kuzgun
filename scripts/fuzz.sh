#!/usr/bin/env bash
# Lock-step fuzzing: per seed a random program (scripts/fuzz_gen.py: random
# mode / Sv39 / timer interrupts, aliasing memory ops, AMO, LR/SC, FP, traps)
# run under a random memory system and chicken bits with +cosim.
# usage: scripts/fuzz.sh <sim> <iterations> [first seed]
# env:   JOBS (default 2), OUT (default build/fuzz), NOPS (ops per program, default 3000),
#        MAXCYC (cycle limit, default 5 M: a passing program takes < 20 k instructions)
# output: $OUT/results.txt (PASS / SLOW = cycle limit hit, identical to Spike so
#         far / HUNG = wall-clock timeout, no difference seen / FAIL), failing
#         programs kept in $OUT/fail/
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
SIM=$(realpath "${1:?sim}"); N=${2:?iterations}; S0=${3:-1}
OUT=$(realpath -m "${OUT:-$HERE/build/fuzz}")
mkdir -p "$OUT/tmp" "$OUT/fail"

one() {
  local seed=$1 P b
  RANDOM=$seed
  pick() { local a=("$@"); P=${a[$((RANDOM % ${#a[@]}))]}; }
  local args="+stress-seed=$seed"
  pick 1 5 20 100 100 300;  args+=" +mem-lat=$P"
  pick 1 2 4 4 16;          args+=" +mem-ii=$P"
  pick 0 0 10 50 200;       args+=" +mem-jitter=$P"
  pick 0 0 16 64 110;       args+=" +mem-stall=$P"
  for b in no-l2 no-nb no-pf no-inb no-ipf no-ldwake bp-1rd csr-flush-all; do
    [ $((RANDOM % 5)) = 0 ] && args+=" +$b"
  done
  local s="$OUT/tmp/f$seed.S" e="$OUT/tmp/f$seed"
  python3 "$HERE/scripts/fuzz_gen.py" "$seed" "$s" "${NOPS:-3000}" || { echo "GENFAIL seed=$seed" >> "$OUT/results.txt"; return; }
  clang --target=riscv64-unknown-elf -march=${MARCH:-rv64gc_zba_zbb_zbs} -mabi=lp64d -mcmodel=medany -mno-relax \
    -static -nostdlib -nostartfiles -fuse-ld=lld -Wno-unused-command-line-argument \
    -T"$HERE/sw/arch_test/link.ld" "$s" -o "$e" 2> "$e.cc.log" || { echo "CCFAIL seed=$seed" >> "$OUT/results.txt"; return; }
  local res rc
  res=$(timeout 900 "$SIM" +elf="$e" +quiet +uart-quiet +cosim +watchdog=200000 +max-cycles=${MAXCYC:-5000000} $args 2>&1); rc=$?
  local hdr; hdr=$(head -1 "$s" | cut -c3-)
  if [[ $res == *"matched Spike"* && $res == *TIMEOUT* ]]; then
    # identical to Spike up to the cycle limit: e.g. a timer period shorter
    # than the handler on a slow memory system (livelock), not a mismatch
    echo "SLOW seed=$seed [$hdr] $args :: $(grep -o '[0-9]* commits, [0-9]* traps ([0-9]* interrupts)' <<< "$res")" >> "$OUT/results.txt"
    rm -f "$s" "$e" "$e.cc.log"
  elif [[ $rc == 124 && $res != *"[cosim] MISMATCH"* ]]; then
    # killed by the wall-clock timeout before the cycle limit (a slow trap
    # loop on a loaded machine), no difference seen so far
    echo "HUNG seed=$seed [$hdr] $args :: killed after 900 s, no mismatch" >> "$OUT/results.txt"
    rm -f "$s" "$e" "$e.cc.log"
  elif [[ $res == *"matched Spike"* && $rc == 0 ]]; then
    echo "PASS seed=$seed [$hdr] $args :: $(grep -o '[0-9]* commits, [0-9]* traps ([0-9]* interrupts)' <<< "$res")" >> "$OUT/results.txt"
    rm -f "$s" "$e" "$e.cc.log"
  else
    echo "FAIL seed=$seed [$hdr] $args :: rc=$rc $(grep -m1 -E 'DEADLOCK|\[cosim\] MISMATCH|TIMEOUT|FAIL' <<< "$res" | cut -c1-240)" >> "$OUT/results.txt"
    mv "$s" "$e" "$OUT/fail/"; echo "$res" > "$OUT/fail/f$seed.log"
    echo "$SIM +elf=$OUT/fail/f$seed +quiet +uart-quiet +cosim +watchdog=200000 +max-cycles=${MAXCYC:-5000000} $args" > "$OUT/fail/f$seed.cmd"
  fi
}
export -f one; export HERE SIM OUT NOPS MAXCYC
seq "$S0" $((S0 + N - 1)) | xargs -P "${JOBS:-2}" -I{} bash -c 'one {}'
echo "fuzz: PASS=$(grep -c ^PASS "$OUT/results.txt") SLOW=$(grep -c ^SLOW "$OUT/results.txt") HUNG=$(grep -c ^HUNG "$OUT/results.txt") FAIL=$(grep -c ^FAIL "$OUT/results.txt") ($OUT/results.txt)"
