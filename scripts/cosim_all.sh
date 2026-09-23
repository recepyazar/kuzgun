#!/usr/bin/env bash
# Lock-step style co-simulation check: run each test on Kuzgun and Spike and
# compare commit logs (pc, instruction, rd writes).  Also reports whether
# each side passed.
# usage: scripts/cosim_all.sh <sim> <dir> [pattern]
SIM=${1:?sim}; DIR=${2:?dir}; PAT=${3:-*}
TMP=$(mktemp -d)
match=0; mism=0
for t in "$DIR"/$PAT; do
  [ -f "$t" ] || continue
  n=$(basename "$t")
  timeout 300 "$SIM" +elf="$t" +trace="$TMP/k" +max-cycles=5000000 +quiet +uart-quiet >/dev/null 2>&1; krc=$?
  timeout 120 spike --isa=${SPIKE_ISA:-rv64gcb_zicntr} -l --log-commits "$t" 2>"$TMP/s" >/dev/null; src=$?
  res=$(python3 "$(dirname "$0")/cosim_diff.py" "$TMP/k" "$TMP/s" 2>&1 | head -1)
  if [[ $res == OK* ]]; then match=$((match+1)); tag=MATCH; else mism=$((mism+1)); tag=MISMATCH; fi
  printf "%-28s kuzgun=%-4s spike=%-4s %s\n" "$n" "$([ $krc = 0 ] && echo pass || echo fail)" \
    "$([ $src = 0 ] && echo pass || echo fail)" "$tag"
done
echo "MATCH=$match MISMATCH=$mism"
rm -rf "$TMP"
