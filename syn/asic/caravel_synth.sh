#!/usr/bin/env bash
# Tape-out T4: synthesise the Caravel top (rtl/kz_caravel.sv) for sky130 and
# time it before placement.
#   * Yosys: the caches and other kz_sram_* arrays are flops
#     (syn/kz_sram_syn.sv); the program-memory macros
#     (sky130_sram_2kbyte_1rw1r_32x512_8) are black boxes with the PDK's
#     timing model; ABC maps for a delay target (the clock period); the
#     netlist is flat, cells are renamed after the wires they drive, so the
#     paths read u_core.u_lsu....
#   * OpenROAD: buffers high fanout and resizes (repair_design with
#     -buffer_gain: plain repair_design left nets with fanout > 1000; no
#     placement, so no wire delay yet: the slack is still optimistic, the
#     post-route numbers come from OpenLane, T5), then reports the paths
# usage: syn/asic/caravel_synth.sh [CFG=TINY] [PERIOD_NS=25]
# env:   DEFS, MEM_KB (default 16), SKIP_SYNTH=1 (reuse the netlist)
# output: build/caravel_<CFG>/kz_caravel.{log,stat,v}, sta.tcl, sta.rpt
set -euo pipefail
cd "$(dirname "$0")/../.."
CFG=${1:-TINY}; PERIOD=${2:-25}
PDK_ROOT=${PDK_ROOT:-$PWD/tools/install/pdk}
L=$PDK_ROOT/sky130A/libs.ref
LIB=$L/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib
SLIB=$L/sky130_sram_macros/lib/sky130_sram_2kbyte_1rw1r_32x512_8_TT_1p8V_25C.lib
. syn/srcs.sh
SRCS=$(echo "$SYN_SRCS" | tr ' ' '\n' | grep -vE 'kz_soc.sv|kz_dram.sv|kz_memsys.sv|kz_l2.sv|kz_l2c.sv' | tr '\n' ' ')
OUT=${OUT:-build/caravel_$CFG}; mkdir -p "$OUT"
PS=$((PERIOD * 1000))
if [ "${SKIP_SYNTH:-0}" != 1 ]; then
  echo "synthesis ($CFG, ${PERIOD} ns) ..."
  tools/install/bin/yosys -q -l "$OUT/kz_caravel.log" -p "
    read_liberty -lib $SLIB
    read_slang -D KZ_CFG_$CFG ${DEFS:-} --unroll-limit=1000000 --top kz_caravel -G MEM_KB=${MEM_KB:-16} \
      $SYN_INC $SRCS rtl/kz_caravel.sv
    hierarchy -top kz_caravel
    synth -top kz_caravel -flatten
    dfflibmap -liberty $LIB
    abc -D $PS -liberty $LIB
    chformal -remove
    opt_clean
    rename -wire
    tee -q -o $OUT/kz_caravel.stat stat -liberty $LIB
    write_verilog -noattr $OUT/kz_caravel.v
  "
  echo "logic loops: $(grep -c 'found logic loop' "$OUT/kz_caravel.log" || true)"
fi
grep -E "Chip area|Number of cells" "$OUT/kz_caravel.stat" | tail -2
OR=$(ls /nix/store/*-openroad/bin/openroad 2>/dev/null | head -1 || true)
[ -n "$OR" ] || OR=$(command -v openroad)
{
  echo "read_lef $L/sky130_fd_sc_hd/techlef/sky130_fd_sc_hd__nom.tlef"
  echo "read_lef $L/sky130_fd_sc_hd/lef/sky130_fd_sc_hd.lef"
  echo "read_lef $L/sky130_sram_macros/lef/sky130_sram_2kbyte_1rw1r_32x512_8.lef"
  echo "read_liberty $LIB"
  echo "read_liberty $SLIB"
  echo "read_verilog $OUT/kz_caravel.v"
  echo "link_design kz_caravel"
  echo "create_clock -name clk -period $PERIOD [get_ports wb_clk_i]"
  echo "set_input_delay  [expr $PERIOD * 0.2] -clock clk [delete_from_list [all_inputs] [get_ports wb_clk_i]]"
  echo "set_output_delay [expr $PERIOD * 0.2] -clock clk [all_outputs]"
  echo "set_load 0.02 [all_outputs]"
  echo "set_driving_cell -lib_cell sky130_fd_sc_hd__buf_4 [all_inputs]"
  echo "set_max_fanout 16 [current_design]"
  echo 'puts "before repair:"; report_wns; report_tns'
  echo "repair_design -buffer_gain 4"
  echo "repair_design"
  echo 'puts "after repair_design:"; report_wns; report_tns'
  echo "report_design_area"
  echo "report_checks -path_delay max -group_count 1 -fields {fanout cap slew nets} -digits 2"
  echo "report_checks -path_delay max -group_count 40 -endpoint_count 1 -format end"
} > "$OUT/sta.tcl"
echo "OpenROAD (repair_design, STA) ..."
"$OR" -no_init -exit "$OUT/sta.tcl" > "$OUT/sta.rpt" 2>&1 || true
grep -E "^(before|after)|^tns|^wns|Design area|ERROR" "$OUT/sta.rpt" || true
