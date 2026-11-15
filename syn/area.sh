#!/usr/bin/env bash
# Area estimate with the project-local Yosys: synthesise one module of a
# configuration for a Xilinx family and print the per-module cell counts.
# usage: syn/area.sh [CFG=1W] [TOP=kz_core] [FAMILY=xcup]   (env: DEFS="-D X=1 ...")
# output: build/syn_<CFG>/<TOP>.{log,stat}
set -euo pipefail
cd "$(dirname "$0")/.."
CFG=${1:-1W}; TOP=${2:-kz_core}; FAMILY=${3:-xcup}
. syn/srcs.sh
OUT=build/syn_$CFG; mkdir -p "$OUT"
tools/install/bin/yosys -q -l "$OUT/$TOP.log" -p "
  read_slang -D KZ_CFG_$CFG ${DEFS:-} --keep-hierarchy --unroll-limit=1000000 --top $TOP $SYN_INC $SYN_SRCS
  synth_xilinx -family $FAMILY -top $TOP
  tee -q -o $OUT/$TOP.stat stat
"
grep -A40 "design hierarchy" "$OUT/$TOP.stat" | head -60
