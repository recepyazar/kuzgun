#!/usr/bin/env bash
# Pre-OpenLane estimate: synthesise a configuration onto the sky130_fd_sc_hd
# standard cells with the project-local Yosys.  SRAM wrappers stay black
# boxes (they become SRAM macros in the physical flow); the report lists the
# standard-cell area per module and every SRAM instance with its shape.
# usage: syn/asic/sky130_synth.sh [CFG=MIN] [TOP=kz_core]   (env: DEFS, PDK_ROOT)
# output: build/sky130_<CFG>/<TOP>.{log,stat,v}, srams.txt
set -euo pipefail
cd "$(dirname "$0")/../.."
CFG=${1:-MIN}; TOP=${2:-kz_core}
PDK_ROOT=${PDK_ROOT:-$PWD/tools/install/pdk}
LIB=$PDK_ROOT/sky130A/libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib
. syn/srcs.sh
SRCS=$(echo "$SYN_SRCS" | tr ' ' '\n' | grep -v 'syn/kz_sram_syn.sv' | tr '\n' ' ')
OUT=build/sky130_$CFG; mkdir -p "$OUT"
tools/install/bin/yosys -q -l "$OUT/$TOP.log" -p "
  read_slang -D KZ_CFG_$CFG ${DEFS:-} --keep-hierarchy --unroll-limit=1000000 --top $TOP \
    $SYN_INC $SRCS syn/asic/kz_sram_bb.sv
  hierarchy -top $TOP
  synth -top $TOP
  dfflibmap -liberty $LIB
  abc -liberty $LIB
  opt_clean
  tee -q -o $OUT/$TOP.stat stat -liberty $LIB
  write_verilog -noattr $OUT/$TOP.v
"
# SRAM instances: the black-box cell names carry the parameters
grep -oE 'kz_sram_(sp|dp|2r1w)[^ ]*' "$OUT/$TOP.stat" | sort | uniq -c > "$OUT/srams.txt" || true
grep -E "Chip area|Number of cells" "$OUT/$TOP.stat" | tail -2
echo "SRAM black boxes:"; cat "$OUT/srams.txt"
