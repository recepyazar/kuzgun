#!/usr/bin/env bash
# Usage: tools/openram_gen.sh <name> <config.py> [extra sram_compiler args, e.g. -v]
# Generates an sky130 SRAM macro with OpenRAM and runs magic DRC + netgen LVS on the
# final macro (check_lvsdrc forced on). Outputs: build/openram/<name>/ (gds, lef, lib,
# sp, lvs.sp, v, html, log) plus run.log; OpenRAM temp/DRC/LVS reports in
# build/openram/<name>/tmp/ (kept). The config should define word_size, num_words,
# write_size (optional), num_rw_ports/num_r_ports/num_w_ports. tech_name, output path/
# name, use_nix=False, check_lvsdrc=True and route_supplies="ring" are appended here.
# Ports: use 1rw1r (dual-port foundry cell, like the PDK-shipped macros) or, for 1rw, add
#   tech_file = "tech_custom_cell"; num_spare_rows = 1; num_spare_cols = 1
# (the default 1rw "cypress" cell path is NOT DRC+LVS clean here, see openram_install_sky130.sh).
# Prereq (once): tools/openram_install_sky130.sh
set -euo pipefail
[ $# -ge 2 ] || { echo "usage: $0 <name> <config.py> [args]"; exit 2; }
NAME=$1; CFG=$(readlink -f "$2"); shift 2
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/openram_env.sh"
OUT=$HERE/../build/openram/$NAME
mkdir -p "$OUT/tmp"
export OPENRAM_TMP=$OUT/tmp
GEN=$OUT/${NAME}_config.py      # OpenRAM requires config module names to be valid python ids
cat "$CFG" > "$GEN"
cat >> "$GEN" <<PY

# ---- appended by tools/openram_gen.sh ----
tech_name = "sky130"
nominal_corner_only = True
use_nix = False            # tools come from PATH (tools/openram_env.sh)
check_lvsdrc = True        # final DRC (magic) + LVS (netgen) on the full macro
route_supplies = globals().get("route_supplies", "ring")
uniquify = True
analytical_delay = globals().get("analytical_delay", True)
output_name = "$NAME"
output_path = "$OUT"
PY
cd "$OUT"
START=$(date +%s)
set +e
"$OPENRAM_PY" "$HERE/openram_run.py" sram_compiler.py -k "$@" "$GEN" 2>&1 | tee "$OUT/run.log"
RC=${PIPESTATUS[0]}
set -e
echo "runtime_s=$(( $(date +%s) - START )) rc=$RC" | tee -a "$OUT/run.log"
echo "--- DRC/LVS summary ($NAME) ---"
grep -h "Total DRC errors found" "$OUT"/tmp/$NAME.drc.out 2>/dev/null || echo "DRC: no report"
grep -a -h "Final result" "$OUT"/tmp/$NAME.lvs.report 2>/dev/null || echo "LVS: no report"
grep -E "ERROR" "$OUT/run.log" | tail -5 || true
grep -m1 SIZE "$OUT/$NAME.lef" 2>/dev/null || true
ls "$OUT"/*.lib 2>/dev/null | head -1 | xargs -r grep -m1 " area" || true
# OpenRAM only WARNs on DRC errors; make the exit code reflect DRC/LVS status.
grep -q "Total DRC errors found: 0$" "$OUT"/tmp/$NAME.drc.out 2>/dev/null || { echo "FAIL: DRC"; [ $RC -eq 0 ] && RC=3; }
grep -aqE "Final result: (Circuits match|Netlists match)" "$OUT"/tmp/$NAME.lvs.report 2>/dev/null || { echo "FAIL: LVS"; [ $RC -eq 0 ] && RC=4; }
exit $RC
