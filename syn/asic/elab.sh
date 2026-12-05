#!/usr/bin/env bash
# Elaborate a configuration to plain Verilog for OpenLane (its Yosys reads
# Verilog-2005; the SystemVerilog front end here is the project-local Yosys
# with slang).  Top: syn/asic/kz_core_asic.sv; SRAMs: the synthesis models
# (mapped to flops + muxes here, before OpenLane).
# usage: syn/asic/elab.sh [CFG=TINY]   (env: DEFS)
# output: build/openlane_<CFG>/src/kz_core_asic.v
set -euo pipefail
cd "$(dirname "$0")/../.."
CFG=${1:-TINY}
. syn/srcs.sh
SRCS=$(echo "$SYN_SRCS" | tr ' ' '\n' | grep -vE 'kz_soc.sv|kz_dram.sv' | tr '\n' ' ')
OUT=build/openlane_$CFG/src; mkdir -p "$OUT"
tools/install/bin/yosys -q -l "$OUT/elab.log" -p "
  read_slang -D KZ_CFG_$CFG ${DEFS:-} --unroll-limit=1000000 --top kz_core_asic \
    $SYN_INC $SRCS syn/asic/kz_core_asic.sv
  hierarchy -top kz_core_asic
  proc; flatten; opt_clean
  # arrays -> flops + muxes here: OpenLane's memory passes on the
  # flattened design took hours (opt_mem_priority)
  memory -nomap; memory_map; opt -fast
  # coarse cells -> gates too: OpenLane's synthesis always runs \`share\`,
  # which spent hours on the shifters / multipliers of the flat design
  techmap; opt -fast
  bwmuxmap; bmuxmap; demuxmap; opt_clean   # cell types older Yosys (OpenLane) does not know
  write_verilog -noattr $OUT/kz_core_asic.v
"
echo "$OUT/kz_core_asic.v: $(wc -l < "$OUT/kz_core_asic.v") lines, $(grep -c '^\s*\(input\|output\)' "$OUT/kz_core_asic.v") port declarations"
