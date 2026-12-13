#!/usr/bin/env bash
# Configuration matrix: build every configuration listed in <list> (one per
# line: "<CFG> <DEFS...>", e.g. "2W -DKZ_BP_DIR=2 -DKZ_HAS_L2=0"; # comments)
# and run the lock-step regression on it (ISA, arch-test, bench, directed),
# a short fuzz campaign and CoreMark.  Correctness must not depend on the
# configuration, so every line must come out with MISMATCH=0.
# usage: scripts/cfg_matrix.sh <list> [out.log]
# env:   FUZZ (seeds per configuration, default 60), FUZZ_SEED (first seed, default 30000), BJOBS (parallel builds, default 2),
#        KEEP_FAILS (copy failing fuzz programs into this directory),
#        MEMBENCH=1 (also the memory microbenchmarks, long)
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
cd "$HERE"
LIST=${1:?config list}; LOG=${2:-build/cfg_matrix.log}
grep -vE '^\s*(#|$)' "$LIST" > build/.cfg_matrix.lst
: > "$LOG"
# builds (in parallel)
while read -r cfg defs; do echo "$cfg|$defs"; done < build/.cfg_matrix.lst |
  xargs -P "${BJOBS:-2}" -I{} bash -c 'IFS="|" read c d <<< "{}";
    make sim CFG=$c DEFS="$d" > build/make_$(printf "%s %s" "$c" "$d" | md5sum | cut -c1-8).log 2>&1 ||
    echo "BUILD FAILED: $c $d"' >> "$LOG"
while read -r cfg defs; do
  S=$(make -s simpath CFG=$cfg DEFS="$defs")
  echo "=== $cfg $defs" >> "$LOG"
  if [ ! -x "$S" ]; then echo "  no binary" >> "$LOG"; continue; fi
  # cycle limits per suite: the longest passing ISA / arch test takes ~60k
  # cycles, the longest directed test ~330k; a test that uses a disabled
  # extension loops on illegal-instruction traps (identical on Spike) and
  # must reach the limit long before the wall-clock timeout (else: HUNG)
  # without C every prebuilt test program (all built with C) only loops on
  # illegal-instruction traps up to its cycle limit: the ISA suite checks that
  # Spike agrees, the rest is skipped, and the fuzz programs are built
  # without C so that they run
  nc=0; march=rv64gc_zba_zbb_zbs
  case " $defs " in *" -DKZ_HAS_C=0 "*) nc=1; march=rv64g_zba_zbb_zbs ;; esac
  for d in build/isa build/isa_imac build/arch/elf build/bench_cs build/directed; do
    [ "$nc" = 1 ] && [ "$d" != build/isa ] && continue
    [ -d "$d" ] || continue
    case $d in
      */bench_cs) mc=20000000 tmo=1500 ;;
      */directed) mc=5000000 tmo=600 ;;
      *)          mc=2000000 tmo=600 ;;
    esac
    r=$(MAXCYC=$mc TMO=$tmo JOBS=3 scripts/lockstep_all.sh "$S" "$d" 2>&1)
    echo "  $(basename $d): $(tail -1 <<< "$r")" >> "$LOG"
    grep -E ' (MISMATCH|HUNG) ' <<< "$r" | head -20 | sed 's/^/      /' >> "$LOG"   # which tests
  done
  if [ "${MEMBENCH:-0}" = 1 ]; then
    echo "  membench: $(TMO=3000 MAXCYC=80000000 JOBS=3 scripts/lockstep_all.sh "$S" build/membench 2>&1 | tail -1)" >> "$LOG"
  fi
  tag=$(printf '%s %s' "$cfg" "$defs" | md5sum | cut -c1-8)
  rm -rf "build/fuzz_m_$tag"
  echo "  $(MARCH=$march OUT=build/fuzz_m_$tag JOBS=3 scripts/fuzz.sh "$S" "${FUZZ:-60}" "${FUZZ_SEED:-30000}" | tail -1)" >> "$LOG"
  grep ^FAIL "build/fuzz_m_$tag/results.txt" 2>/dev/null | head -5 | cut -c1-300 | sed 's/^/      /' >> "$LOG"
  if [ -n "${KEEP_FAILS:-}" ] && ls "build/fuzz_m_$tag/fail/"* >/dev/null 2>&1; then
    mkdir -p "$KEEP_FAILS/fuzz_m_$tag" && cp "build/fuzz_m_$tag/fail/"* "$KEEP_FAILS/fuzz_m_$tag/"
  fi
  [ "$nc" = 1 ] || echo "  coremark: $("$S" +elf=build/bench/coremark.riscv +uart-quiet +max-cycles=20000000 2>&1 | grep -oE 'IPC=[0-9.]+|accuracy=[0-9.]+%' | tr '\n' ' ')" >> "$LOG"
done < build/.cfg_matrix.lst
grep -c "MISMATCH=[1-9]" "$LOG" | sed 's/^/configurations with mismatches: /' >> "$LOG"
cat "$LOG"
