#!/usr/bin/env bash
# One CI job.  Every job writes build/ci/<job>/summary.md (a few markdown
# lines for the run summary / nightly issue), keeps the logs and failing
# programs under build/ci/<job>/, and exits non-zero on any failure.
# Runs the same locally (after scripts/setup_tools.sh, scripts/ci/fetch_sources.sh,
# scripts/ci/build_tests.sh).
#
# usage: scripts/ci/run.sh <job> [args]
#   smoke                       lock-step ISA + directed + bench, 30 fuzz seeds (2W)
#   lockstep <CFG>              lock-step ISA, arch-test, bench, directed on CFG (1W/2W/4W)
#   membench <CFG>              lock-step memory microbenchmarks
#   dir <CFG> <dir>             lock-step over any test directory
#   fuzz <shard> <minutes>      lock-step fuzzing until the time is up
#   stress <shard> <minutes>    random memory-system stress until the time is up
#   xrand <shard> <minutes>     stress on the X-randomised build
#   cfgmatrix <list> <i> <n>    configurations i, i+n, i+2n, ... of <list> (scripts/cfg_matrix.sh)
#   linux-boot                  lock-step Linux boot (needs build_linux/fw_payload.elf)
#   linux-utest                 lock-step user-space tests (sw/linux/utest.c)
#   linux-busybox               busybox self-test (sw/linux/bb_selftest.sh), lock-step
# env: JOBS (parallel simulations, default nproc), SEED_BASE (default: days since
#      1970 * 100000, so every night runs new seeds), FW (Linux image)
set -uo pipefail
HERE=$(cd "$(dirname "$0")/../.." && pwd)
cd "$HERE"
JOB=${1:?job}; shift
NAME=$(echo "$JOB $*" | sed 's/ *$//' | tr ' /' '-_')
OUTD=$HERE/build/ci/$NAME
rm -rf "$OUTD"; mkdir -p "$OUTD"
export JOBS=${JOBS:-$(nproc)}
SEED_BASE=${SEED_BASE:-$(( $(date -u +%s) / 86400 * 100000 ))}
FW=${FW:-$HERE/build_linux/fw_payload.elf}
SUM=$OUTD/summary.md
fail=0
note() { echo "$*" | tee -a "$SUM"; }
bad()  { note "- :x: $*"; fail=1; }
good() { note "- :white_check_mark: $*"; }
sim()  { make -s simpath CFG="$1"; }

# lock-step over a test dir; <expected TESTFAIL names, space separated>
ls_dir() {   # <sim> <label> <dir> [expected testfails]
  local s=$1 label=$2 dir=$3 exp=" ${4:-} " log=$OUTD/$2.log
  scripts/lockstep_all.sh "$s" "$dir" > "$log" 2>&1
  local line; line=$(tail -1 "$log")
  local unexpected
  unexpected=$(awk '$2=="TESTFAIL"{print $1}' "$log" | while read -r t; do [[ $exp == *" $t "* ]] || echo "$t"; done | xargs)
  if [[ $line != *"MISMATCH=0 HUNG=0"* || -n $unexpected ]]; then
    bad "$label: $line ${unexpected:+(unexpected TESTFAIL: $unexpected)}"
    grep -E ' (MISMATCH|HUNG) ' "$log" | head -5 | sed 's/^/      /' | tee -a "$SUM"
  else
    good "$label: $line"
  fi
}
ISA_TESTFAIL=""   # (pmpaddr passes since the PMP; ma_data p/v are N/A)

# run a campaign script in chunks until <minutes> are used up
campaign() {   # <minutes> <chunk> <command (gets: iterations first-seed)>
  local mins=$1 chunk=$2; shift 2
  local end=$(( $(date +%s) + mins * 60 )) seed=$SEED_BASE
  while [ "$(date +%s)" -lt "$end" ]; do
    "$@" "$chunk" "$seed" >> "$OUTD/campaign.log" 2>&1
    seed=$((seed + chunk))
  done
}

case $JOB in
  smoke)
    S=$(sim 2W)
    MAXCYC=2000000 ls_dir "$S" isa build/isa "$ISA_TESTFAIL"
    MAXCYC=5000000 ls_dir "$S" directed build/directed
    TMO=900 ls_dir "$S" bench build/bench_cs
    OUT=$OUTD/fuzz scripts/fuzz.sh "$S" 30 "$SEED_BASE" > "$OUTD/fuzz.log" 2>&1
    r=$(tail -1 "$OUTD/fuzz.log")
    [[ $r == *"FAIL=0"* ]] && good "$r" || bad "$r"
    ;;
  lockstep)
    S=$(sim "$1")
    MAXCYC=2000000 ls_dir "$S" isa build/isa "$ISA_TESTFAIL"
    MAXCYC=2000000 TMO=900 ls_dir "$S" arch build/arch/elf
    TMO=1200 ls_dir "$S" bench build/bench_cs
    MAXCYC=5000000 ls_dir "$S" directed build/directed
    ;;
  dir)
    ls_dir "$(sim "$1")" "$(basename "$2")" "$2"
    ;;
  membench)
    TMO=3000 MAXCYC=40000000 ls_dir "$(sim "$1")" membench build/membench
    ;;
  fuzz)
    S=$(realpath "$(sim 2W)")
    SEED_BASE=$((SEED_BASE + $1 * 10000))
    export OUT=$OUTD/fuzz
    campaign "$2" 40 scripts/fuzz.sh "$S"
    p=$(grep -c ^PASS "$OUT/results.txt"); sl=$(grep -c ^SLOW "$OUT/results.txt"); f=$(grep -c ^FAIL "$OUT/results.txt")
    hg=$(grep -c ^HUNG "$OUT/results.txt")
    r="fuzz shard $1: PASS=$p SLOW=$sl HUNG=$hg FAIL=$f (seeds from $SEED_BASE)"
    [ "$f" = 0 ] && good "$r" || { bad "$r"; grep ^FAIL "$OUT/results.txt" | head -5 | cut -c1-300 | sed 's/^/      /' | tee -a "$SUM"; }
    ;;
  stress|xrand)
    if [ "$JOB" = xrand ]; then S=$(realpath "$(make -s simpath CFG=2W | sed 's#/obj_#/xr_#')"); export XRAND=1
    else S=$(realpath "$(sim 2W)"); fi
    SEED_BASE=$((SEED_BASE + $1 * 10000 + 5000))
    export OUT=$OUTD/stress
    campaign "$2" 20 scripts/stress.sh "$S"
    p=$(grep -c ^PASS "$OUT/results.txt"); f=$(grep -c ^FAIL "$OUT/results.txt")
    r="$JOB shard $1: PASS=$p FAIL=$f (seeds from $SEED_BASE)"
    [ "$f" = 0 ] && good "$r" || { bad "$r"; head -5 "$OUT/fail.txt" | sed 's/^/      /' | tee -a "$SUM"; }
    ;;
  cfgmatrix)
    list=$1 i=$2 n=$3
    grep -v '^\s*#' "$list" | grep -v '^\s*$' | awk -v i="$i" -v n="$n" '(NR - 1) % n == i' > "$OUTD/configs.lst"
    note "configurations: $(wc -l < "$OUTD/configs.lst") of $list"
    KEEP_FAILS=$OUTD FUZZ=${FUZZ:-40} FUZZ_SEED=$SEED_BASE BJOBS=2 scripts/cfg_matrix.sh "$OUTD/configs.lst" "$OUTD/matrix.log" > "$OUTD/matrix.out" 2>&1
    cur=""
    while IFS= read -r l; do
      case $l in
        "=== "*) cur=${l#=== } ;;
        "BUILD FAILED"*) bad "$l" ;;
        *"no binary"*|*MISMATCH=[1-9]*|*HUNG=[1-9]*|*" FAIL="[1-9]*) bad "$cur: ${l## }" ;;
      esac
    done < "$OUTD/matrix.log"
    [ $fail = 0 ] && good "all configurations lock-step clean"
    ;;
  # Caravel chip top (TINY, 16 KiB of SRAM macros): the chip benchmark set
  # (-Os, packed, 2 KiB stack) must pass; the ISA suite must agree with
  # Spike (TINY has no A / S mode: those tests fail on both)
  caravel)
    S=$(make -s cvpath CFG=TINY DEFS=-DKZ_CV_MEM_KB=16)
    MAXCYC=20000000 TMO=1200 ls_dir "$S" bench_chip build/bench_chip
    MAXCYC=2000000 scripts/lockstep_all.sh "$S" build/isa_imac > "$OUTD/isa_imac.log" 2>&1
    r=$(tail -1 "$OUTD/isa_imac.log")
    [[ $r == *"MISMATCH=0 HUNG=0"* ]] && good "caravel isa_imac (lock-step): $r" || bad "caravel isa_imac: $r"
    ;;
  linux-boot)
    S=$(sim 2W)
    timeout 20000 "$S" +elf="$FW" +dtb=sw/linux/kuzgun.dtb +cosim +max-cycles=400000000 > "$OUTD/boot.log" 2>&1
    rc=$?
    if grep -q "matched Spike" "$OUTD/boot.log" && grep -q ": PASS" "$OUTD/boot.log"; then
      good "Linux boot lock-step: $(grep -o '[0-9]* commits, [0-9]* traps ([0-9]* interrupts)' "$OUTD/boot.log")"
    else bad "Linux boot lock-step (rc=$rc): $(grep -m1 -E 'MISMATCH|TIMEOUT|FAIL|panic' "$OUTD/boot.log" | cut -c1-200)"; fi
    ;;
  linux-utest|linux-busybox)
    S=$(sim 2W)
    if [ "$JOB" = linux-utest ]; then
      scripts/build_utest.sh build/utest > "$OUTD/build.log" 2>&1; img=build/utest/utest; want="ALL PASS"
    else
      scripts/build_busybox.sh build/busybox > "$OUTD/build.log" 2>&1 || { bad "busybox build"; tail -20 "$OUTD/build.log"; }
      img=build/busybox/busybox_test; want="BBTEST: PASS"
    fi
    timeout 20000 "$S" +elf="$FW" +dtb="$img.dtb" +load="$img.cpio@0x8f000000" +fast-idle +cosim \
      +max-cycles=4000000000 > "$OUTD/run.log" 2>&1
    rc=$?
    if grep -q "$want" "$OUTD/run.log" && grep -q "matched Spike" "$OUTD/run.log"; then
      good "$JOB lock-step: $(grep -E 'ALL PASS|BBTEST' "$OUTD/run.log" | tail -1), $(grep -o '[0-9]* commits, [0-9]* traps ([0-9]* interrupts)' "$OUTD/run.log")"
    else
      bad "$JOB (rc=$rc): $(grep -m1 -E 'MISMATCH|FAIL|TIMEOUT|panic' "$OUTD/run.log" | cut -c1-200)"
    fi
    ;;
  # ---- multicore (NUM_HARTS = n, coherent caches)
  mh)
    n=$1; S=$(make -s simpath CFG=2W DEFS="-DKZ_NUM_HARTS=$n"); B=build/mh_bench$n
    for t in mh_basic mh_share mh_smc mh_amo; do
      out=$(timeout 3600 "$S" +elf="build/mh/${t}_h$n" +cosim +max-cycles=20000000 2>&1)
      if [[ $out == *": PASS"* && $out != *MISMATCH* ]]; then good "$t ($n harts, lock-step): $(grep -o 'loads that took.*' <<< "$out")"
      else bad "$t ($n harts): $(grep -m1 -E 'MISMATCH|FAIL|TIMEOUT' <<< "$out" | cut -c1-200)"; fi
    done
    for b in stress share coremark; do
      elfs=""; for h in $(seq 0 $((n - 1))); do elfs+=" +elf-hart=$B/${b}_$h"; done
      out=$(timeout 7200 "$S" $elfs +cosim +uart-quiet +max-cycles=80000000 2>&1)
      if [[ $out == *": PASS"* && $out != *MISMATCH* ]]; then good "$b copies ($n harts, lock-step): $(grep -m1 'all harts' <<< "$out" | sed 's/.*all harts: //')"
      else bad "$b copies ($n harts): $(grep -m1 -E 'MISMATCH|FAIL|TIMEOUT|word' <<< "$out" | cut -c1-200)"; fi
    done
    ;;
  fuzz-mh)
    n=$1; S=$(realpath "$(make -s simpath CFG=2W DEFS="-DKZ_NUM_HARTS=$n")")
    SEED_BASE=$((SEED_BASE + $2 * 10000 + 7000))
    export OUT=$OUTD/fuzz_mh
    campaign "$3" 10 scripts/fuzz_mh.sh "$S" "$n"
    p=$(grep -c ^PASS "$OUT/results.txt"); sl=$(grep -c ^SLOW "$OUT/results.txt"); f=$(grep -c ^FAIL "$OUT/results.txt")
    hg=$(grep -c ^HUNG "$OUT/results.txt")
    r="multi-hart fuzz ($n harts) shard $2: PASS=$p SLOW=$sl HUNG=$hg FAIL=$f (seeds from $SEED_BASE)"
    [ "$f$hg" = 00 ] && good "$r" || { bad "$r"; grep -E '^(FAIL|HUNG)' "$OUT/results.txt" | head -5 | cut -c1-300 | sed 's/^/      /' | tee -a "$SUM"; }
    ;;
  linux-smp-boot)
    S=$(make -s simpath CFG=2W DEFS="-DKZ_NUM_HARTS=2")
    timeout 20000 "$S" +elf="${FW_SMP:-$HERE/build_linux_smp/fw_payload.elf}" +dtb=sw/linux/kuzgun_smp2.dtb +cosim +finish-any \
      +max-cycles=600000000 > "$OUTD/boot.log" 2>&1
    rc=$?
    if grep -q "Brought up 1 node, 2 CPUs" "$OUTD/boot.log" && grep -q ": PASS" "$OUTD/boot.log" && ! grep -q MISMATCH "$OUTD/boot.log"; then
      good "SMP Linux boot (2 harts, lock-step): $(grep -o 'loads that took.*' "$OUTD/boot.log")"
    else bad "SMP Linux boot (rc=$rc): $(grep -m1 -E 'MISMATCH|TIMEOUT|FAIL|panic' "$OUTD/boot.log" | cut -c1-200)"; fi
    ;;
  *) echo "unknown job: $JOB"; exit 2 ;;
esac
exit $fail
