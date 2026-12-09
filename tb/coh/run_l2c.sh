#!/usr/bin/env bash
# Build and run the kz_l2c unit testbench (mock L1s, random traffic).
# usage: tb/coh/run_l2c.sh [harts=2] [seed=1] [cycles=200000]
set -e
HERE=$(cd "$(dirname "$0")/../.." && pwd)
N=${1:-2}; SEED=${2:-1}; CYC=${3:-200000}
OUT=$HERE/build/tb_l2c_$N
V=$HERE/tools/install/bin/verilator
[ -x "$OUT/Vtb_l2c" ] && [ "$OUT/Vtb_l2c" -nt "$HERE/rtl/kz_l2c.sv" ] && [ "$OUT/Vtb_l2c" -nt "$HERE/tb/coh/tb_l2c.sv" ] || \
  $V --binary -j 4 -Wno-fatal -Wno-WIDTH -Wno-UNOPTFLAT -Wno-MULTIDRIVEN -DKZ_ASSERT -DTB_N=$N -DKZ_NUM_HARTS=$N \
     --top-module tb_l2c -Mdir "$OUT" -o Vtb_l2c \
     "$HERE/rtl/kz_pkg.sv" "$HERE/rtl/kz_sram.sv" "$HERE/rtl/kz_l2c.sv" "$HERE/tb/coh/tb_l2c.sv" > "$OUT.build.log" 2>&1 || { tail -30 "$OUT.build.log"; exit 1; }
"$OUT/Vtb_l2c" +seed=$SEED +cycles=$CYC
