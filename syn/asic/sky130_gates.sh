#!/usr/bin/env bash
# Map the elaborated netlist of syn/asic/elab.sh onto sky130_fd_sc_hd cells
# with the project-local Yosys (default ABC script: minutes instead of the
# hours OpenLane's timing-driven synthesis took on the flat design), and
# write an OpenLane initial state so the flow starts after synthesis.
# usage: syn/asic/elab.sh TINY && syn/asic/sky130_gates.sh [CFG=TINY]   (env: PDK_ROOT)
# output: build/openlane_<CFG>/src/kz_core_asic.gl.v, state_gl.json
#   then (OpenLane nix-shell, in build/openlane_<CFG>):
#   openlane --run-tag <tag> --from Checker.YosysUnmappedCells --with-initial-state state_gl.json config.json
set -euo pipefail
cd "$(dirname "$0")/../.."
CFG=${1:-TINY}
PDK_ROOT=${PDK_ROOT:-$PWD/tools/install/pdk}
LIB=$PDK_ROOT/sky130A/libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib
D=build/openlane_$CFG
IN=$D/src/kz_core_asic.v; OUT=$D/src/kz_core_asic.gl.v
tools/install/bin/yosys -q -l "$D/src/gates.log" -p "
  read_verilog $IN
  read_liberty -lib $LIB
  hierarchy -top kz_core_asic
  proc; opt -fast; techmap; opt -fast
  dfflibmap -liberty $LIB
  abc -liberty $LIB
  opt_clean -purge
  hilomap -singleton -hicell sky130_fd_sc_hd__conb_1 HI -locell sky130_fd_sc_hd__conb_1 LO
  setundef -zero
  splitnets -ports
  opt_clean -purge
  insbuf -buf sky130_fd_sc_hd__buf_2 A X     # no assign statements (OpenLane checks)
  tee -q -o $D/src/gates.stat stat -liberty $LIB
  write_verilog -noattr -noexpr -nohex -nodec $OUT
"
grep -E "Chip area|cells$" "$D/src/gates.stat" | tail -2
# initial state: the gate-level netlist plus the JSON header of the design
JH=$(ls -t "$D"/runs/*/01-yosys-jsonheader/kz_core_asic.h.json 2>/dev/null | head -1)
[ -n "$JH" ] && cp "$JH" "$D/src/kz_core_asic.h.json"
python3 - "$D" <<'PY'
import json, os, sys
d = os.path.abspath(sys.argv[1])
st = {k: None for k in ("nl", "pnl", "pnl-sdf-friendly", "pnl-npc", "def", "lef", "openroad-lef", "odb",
                        "sdc", "sdf", "spef", "lib", "spice", "mag", "gds", "mag_gds", "klayout_gds", "json_h", "vh")}
st["nl"] = os.path.join(d, "src", "kz_core_asic.gl.v")
jh = os.path.join(d, "src", "kz_core_asic.h.json")
st["json_h"] = jh if os.path.exists(jh) else None
st["metrics"] = {}
json.dump(st, open(os.path.join(d, "state_gl.json"), "w"), indent=2)
print("wrote", os.path.join(d, "state_gl.json"), "(json_h:", st["json_h"] is not None, ")")
PY
