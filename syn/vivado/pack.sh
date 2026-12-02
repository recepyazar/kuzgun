#!/usr/bin/env bash
# Pack the sources for syn/vivado/run.tcl into build/kuzgun_vivado.tar.gz
# (RTL with the synthesis SRAM models, the FPU, run.tcl, filelist.txt).
# Copy it to the Vivado host, unpack, run:
#   vivado -mode batch -source run.tcl -tclargs 2W xcvu9p-flga2104-2L-e 20
# and bring back the reports/ directory.
set -euo pipefail
cd "$(dirname "$0")/../.."
. syn/srcs.sh
STAGE=build/kuzgun_vivado; rm -rf "$STAGE"; mkdir -p "$STAGE"
for f in $SYN_SRCS; do mkdir -p "$STAGE/$(dirname "$f")"; cp "$f" "$STAGE/$f"; done
cp -r third_party/cvfpu/common_cells/include "$STAGE/third_party/cvfpu/common_cells/"
cp syn/vivado/run.tcl "$STAGE/"
echo "$SYN_SRCS" | tr ' ' '\n' | grep . | grep -vE 'kz_soc.sv|kz_dram.sv' > "$STAGE/filelist.txt"   # SoC-level files use DPI
tar -C build -czf build/kuzgun_vivado.tar.gz kuzgun_vivado
echo "build/kuzgun_vivado.tar.gz ($(du -h build/kuzgun_vivado.tar.gz | cut -f1), $(wc -l < "$STAGE/filelist.txt") files)"
