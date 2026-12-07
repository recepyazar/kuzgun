#!/usr/bin/env bash
# Replicates OpenRAM's `make sky130-install` (Makefile in tools/src/OpenRAM) without
# the network/skywater-pdk checkout requirement. Populates
# tools/src/OpenRAM/technology/sky130/{gds_lib,mag_lib,sp_lib,lvs_lib,calibre_lvs_lib,
# klayout_lvs_lib,maglef_lib} from tools/src/sky130_fd_bd_sram, plus the single std cell
# sky130_fd_sc_hd__dlxtn_1 extracted from our volare sky130A PDK.
set -euo pipefail
# Prerequisites (not created here): tools/src/OpenRAM (git, 1.2.50) and
# tools/src/sky130_fd_bd_sram (git), the venv tools/install/openram-venv, the
# sky130A PDK in tools/install/pdk, and links to magic / netgen / klayout
# (tools/install/gcroots/{magic-vlsi,netgen,klayout}/bin, e.g. the OpenLane 2
# nix-store paths) and ngspice (tools/install/ngspice-nix/bin).
K=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRAM_LIB_DIR=$K/src/sky130_fd_bd_sram
PDK=$K/install/pdk/sky130A
BASE=$K/src/OpenRAM/technology/sky130
EXTRA=$K/install/openram-extra
KLAYOUT=$K/install/gcroots/klayout/bin/klayout

# 1. extract dlxtn_1 (gds via klayout, spice via awk) if missing
if [ ! -f $EXTRA/sky130_fd_sc_hd__dlxtn_1.gds ]; then
  mkdir -p $EXTRA
  $KLAYOUT -b -rd src=$PDK/libs.ref/sky130_fd_sc_hd/gds/sky130_fd_sc_hd.gds \
    -rd cellname=sky130_fd_sc_hd__dlxtn_1 -rd dst=$EXTRA/sky130_fd_sc_hd__dlxtn_1.gds \
    -r $EXTRA/extract_cell.py
  awk '/^.subckt sky130_fd_sc_hd__dlxtn_1 /,/^.ends/' \
    $PDK/libs.ref/sky130_fd_sc_hd/spice/sky130_fd_sc_hd.spice > $EXTRA/sky130_fd_sc_hd__dlxtn_1.spice
fi

shopt -s nullglob
mkdir -p $BASE/{gds_lib,mag_lib,sp_lib,lvs_lib,calibre_lvs_lib,klayout_lvs_lib,maglef_lib}
# gds_lib
cp -a $SRAM_LIB_DIR/cells/*/*.gds $EXTRA/sky130_fd_sc_hd__dlxtn_1.gds $BASE/gds_lib/
# mag_lib + magicrc
cp -a $SRAM_LIB_DIR/cells/*/*.mag $BASE/mag_lib/
cp -f $PDK/libs.tech/magic/sky130A.magicrc $BASE/tech/.magicrc
cp -f $PDK/libs.tech/magic/sky130A.magicrc $BASE/mag_lib/.magicrc
# maglef_lib
for f in $SRAM_LIB_DIR/cells/*/*.maglef; do cp -a $f $BASE/maglef_lib/$(basename $f .maglef).mag; done
cp -f $PDK/libs.tech/magic/sky130A.magicrc $BASE/maglef_lib/.magicrc
# spice
ALL_SP=( $SRAM_LIB_DIR/cells/*/*.spice $EXTRA/sky130_fd_sc_hd__dlxtn_1.spice )
for f in "${ALL_SP[@]}"; do
  case $f in
    *.lvs.calibre.spice) cp -a $f $BASE/calibre_lvs_lib/$(basename $f .lvs.calibre.spice).sp ;;
    *.lvs.klayout.spice) cp -a $f $BASE/klayout_lvs_lib/$(basename $f .lvs.klayout.spice).sp ;;
    *.lvs.spice)         cp -a $f $BASE/lvs_lib/$(basename $f .lvs.spice).sp ;;
  esac
done
# sp_lib: everything except *.lvs.spice / *.lvs.calibre.spice (Makefile does NOT exclude
# *.lvs.klayout.spice here, so neither do we), then overwrite with *.base.spice
for f in "${ALL_SP[@]}"; do
  case $f in *.lvs.spice|*.lvs.calibre.spice|*.base.spice) continue;; esac
  cp -a $f $BASE/sp_lib/$(basename $f .spice).sp
done
for f in $SRAM_LIB_DIR/cells/*/*.base.spice; do cp -a $f $BASE/sp_lib/$(basename $f .base.spice).sp; done
for d in gds_lib mag_lib sp_lib lvs_lib calibre_lvs_lib klayout_lvs_lib maglef_lib; do
  echo "$d: $(ls $BASE/$d | wc -l) files"
done

# ---- Local fixes for our newer open_pdks (c6d73a3) vs OpenRAM's pinned 2022.07.29 PDK ----
# (a) open_pdks renamed sky130_fd_pr__special_pfet_pass -> sky130_fd_pr__special_pfet_latch;
#     magic now extracts "latch", the sky130_fd_bd_sram netlists still say "pass" -> LVS mismatch
#     in every bitcell. Rename in the installed copies (sources untouched).
sed -i 's/sky130_fd_pr__special_pfet_pass/sky130_fd_pr__special_pfet_latch/g' \
  $BASE/sp_lib/*.sp $BASE/lvs_lib/*.sp $BASE/klayout_lvs_lib/*.sp $BASE/calibre_lvs_lib/*.sp
# (b) magic extracts nfets with w<0.42 inside STDCELL/COREID areas as special_nfet_01v8;
#     OpenRAM 1.2.50 ptx.py supports spice["nmos_narrow"] but the sky130 tech config never sets it.
for t in $BASE/tech/tech_configs/tech_cypress_cell.py $BASE/tech/tech_configs/tech_custom_cell.py; do
  grep -q 'nmos_narrow' $t || sed -i '/^spice\["pmos"\] = /a spice["nmos_narrow"] = "sky130_fd_pr__special_nfet_01v8"  # local fix (tools/openram_install_sky130.sh)\nspice["nmos_narrow_max_width"] = 0.42' $t
done
echo "local PDK-compat fixes applied"
# (c) same narrow-nfet rule hits the 3 W=0.36 nfets of openram_write_driver (layout sits in a
#     STDCELL-marked area, so magic extracts sky130_fd_pr__special_nfet_01v8).
python3 - $BASE/sp_lib/sky130_fd_bd_sram__openram_write_driver.sp $BASE/lvs_lib/sky130_fd_bd_sram__openram_write_driver.sp <<'PY'
import re, sys
for fn in sys.argv[1:]:
    out = []
    for l in open(fn):
        m = re.search(r'\bW=([0-9.]+)', l)
        if ' sky130_fd_pr__nfet_01v8 ' in l and m and float(m.group(1)) < 0.42:
            l = l.replace(' sky130_fd_pr__nfet_01v8 ', ' sky130_fd_pr__special_nfet_01v8 ')
        out.append(l)
    open(fn, 'w').writelines(out)
PY
grep -c special_nfet_01v8 $BASE/lvs_lib/sky130_fd_bd_sram__openram_write_driver.sp
# (d) NOT applied (documented only): magic 8.3.489's "gds flatglob sky130_fd_bd_sram__sram_sp_cell"
#     also flattens sram_sp_cell_opt1/opt1a into the 1rw bitcell array, so magic DRC sees raw
#     foundry bitcell geometry (~1e6 errors) instead of the maglef abstracts. Removing that
#     flatglob makes DRC clean but breaks LVS (WL/VNB split nets in opt1), so 1rw (cypress
#     single-port cell) macros are not DRC+LVS clean with this toolchain. Use 1rw1r.
# (e) tech_custom_cell (1rw with OpenRAM's own sky130_custom_cell): bitcell_1port.port_types is
#     misordered upstream (wl=GROUND, gnd=OUTPUT) for port_order [bl,br,wl,vdd,gnd]; the timing
#     graph then cannot find the bitline ("Could not find bl net in timing paths") after DRC/LVS.
sed -i 's/^cell_properties.bitcell_1port.port_types = \["INPUT", "INPUT", "GROUND", "POWER", "OUTPUT"\]$/cell_properties.bitcell_1port.port_types = ["OUTPUT", "OUTPUT", "INPUT", "POWER", "GROUND"]  # local fix (tools\/openram_install_sky130.sh)/' \
  $BASE/tech/tech_configs/tech_custom_cell.py
#     ... and its storage nodes are named Q/Qbar (default expected Q/Q_bar).
grep -q 'bitcell_1port.storage_nets' $BASE/tech/tech_configs/tech_custom_cell.py || \
  sed -i '/^cell_properties.bitcell_1port.port_types = /a cell_properties.bitcell_1port.storage_nets = ["Q", "Qbar"]  # local fix (tools/openram_install_sky130.sh)' \
  $BASE/tech/tech_configs/tech_custom_cell.py
