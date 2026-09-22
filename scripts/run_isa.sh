#!/usr/bin/env bash
# Run all ISA tests in a directory; print a summary.
# usage: scripts/run_isa.sh <sim> <dir> [pattern]
SIM=${1:?sim}
DIR=${2:?dir}
PAT=${3:-*}
pass=0; fail=0; failed=()
for t in "$DIR"/$PAT; do
  [ -f "$t" ] || continue
  if timeout 120 "$SIM" +elf="$t" +max-cycles=3000000 +quiet > /dev/null 2>&1; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); failed+=("$(basename "$t")")
  fi
done
echo "PASS=$pass FAIL=$fail"
for f in "${failed[@]}"; do echo "  FAIL: $f"; done
