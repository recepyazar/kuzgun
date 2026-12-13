#!/usr/bin/env bash
# Multi-hart lock-step fuzzing: per seed, every hart runs its own random
# program (scripts/fuzz_gen.py ... mh: own mtimecmp), linked 2 MiB apart, all
# at once on the coherent multi-hart SoC under a random memory system, with
# +cosim (each hart against its own Spike hart, shared memory model).
# usage: scripts/fuzz_mh.sh <sim (NUM_HARTS = n)> <harts> <iterations> [first seed]
# env:   JOBS (default 2), OUT (default build/fuzz_mh), NOPS (default 2000), MAXCYC (default 8 M)
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
SIM=$(realpath "${1:?sim}"); NH=${2:?harts}; N=${3:?iterations}; S0=${4:-1}
OUT=$(realpath -m "${OUT:-$HERE/build/fuzz_mh}")
mkdir -p "$OUT/tmp" "$OUT/fail"
one() {
  local seed=$1 P h args="" elfs=""
  RANDOM=$seed
  pick() { local a=("$@"); P=${a[$((RANDOM % ${#a[@]}))]}; }
  args="+stress-seed=$seed"
  pick 1 5 20 100 100 300;  args+=" +mem-lat=$P"
  pick 1 2 4 4 16;          args+=" +mem-ii=$P"
  pick 0 0 10 50;           args+=" +mem-jitter=$P"
  for b in no-nb no-pf no-inb no-ipf no-ldwake bp-1rd; do
    [ $((RANDOM % 5)) = 0 ] && args+=" +$b"
  done
  for h in $(seq 0 $((NH - 1))); do
    local s="$OUT/tmp/f${seed}_$h.S" e="$OUT/tmp/f${seed}_$h" ld="$OUT/tmp/f${seed}_$h.ld"
    local base; base=$(printf '0x%x' $((0x80000000 + h * 0x200000)))
    sed "s/\. = 0x80000000;/. = $base;/" "$HERE/sw/arch_test/link.ld" > "$ld"
    python3 "$HERE/scripts/fuzz_gen.py" $((seed * 16 + h)) "$s" "${NOPS:-2000}" mh || { echo "GENFAIL seed=$seed" >> "$OUT/results.txt"; return; }
    clang --target=riscv64-unknown-elf -march=rv64gc_zba_zbb_zbs -mabi=lp64d -mcmodel=medany -mno-relax \
      -static -nostdlib -nostartfiles -fuse-ld=lld -Wno-unused-command-line-argument \
      -T"$ld" "$s" -o "$e" 2> "$e.cc.log" || { echo "CCFAIL seed=$seed" >> "$OUT/results.txt"; return; }
    elfs+=" +elf-hart=$e"
  done
  local res rc
  res=$(timeout ${TMO:-1800} "$SIM" $elfs +quiet +uart-quiet +cosim +watchdog=200000 +max-cycles=${MAXCYC:-8000000} +progress=1000000 $args 2>&1); rc=$?
  if [[ $rc == 0 && $res != *MISMATCH* ]]; then
    echo "PASS seed=$seed $args :: $(grep -c 'lock-step:' <<< "$res") harts" >> "$OUT/results.txt"
    rm -f "$OUT"/tmp/f${seed}_*
  elif [[ $res == *TIMEOUT* && $res != *MISMATCH* ]]; then
    echo "SLOW seed=$seed $args" >> "$OUT/results.txt"
    rm -f "$OUT"/tmp/f${seed}_*
  elif [[ $rc == 124 ]] && [[ $res != *MISMATCH* ]] && grep -q 'Mcycles' <<< "$res"; then
    # wall-clock limit while still advancing (interrupt-heavy programs with
    # several Spike harts are slow): not a hang
    echo "SLOW seed=$seed $args :: wall-clock, $(grep -c 'Mcycles' <<< "$res") Mcycles" >> "$OUT/results.txt"
    rm -f "$OUT"/tmp/f${seed}_*
  elif [[ $rc == 124 ]]; then
    echo "HUNG seed=$seed $args" >> "$OUT/results.txt"; mv "$OUT"/tmp/f${seed}_* "$OUT/fail/" 2>/dev/null
  else
    echo "FAIL seed=$seed $args :: $(grep -m1 -E 'DEADLOCK|MISMATCH|FAIL|Error' <<< "$res" | cut -c1-200)" >> "$OUT/results.txt"
    mv "$OUT"/tmp/f${seed}_* "$OUT/fail/" 2>/dev/null
  fi
}
export -f one; export SIM NH OUT HERE
touch "$OUT/results.txt"   # (appends: CI campaigns call this repeatedly)
seq "$S0" $((S0 + N - 1)) | xargs -P "${JOBS:-2}" -I{} bash -c 'one {}'
echo "fuzz_mh ($NH harts): PASS=$(grep -c ^PASS "$OUT/results.txt") SLOW=$(grep -c ^SLOW "$OUT/results.txt") HUNG=$(grep -c ^HUNG "$OUT/results.txt") FAIL=$(grep -c ^FAIL "$OUT/results.txt") ($OUT/results.txt)"
