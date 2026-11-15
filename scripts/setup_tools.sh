#!/usr/bin/env bash
# Build the project-local simulation tools into tools/install:
#   Verilator (pinned to the version the RTL was tested with), Spike and
#   Yosys (>= 0.67 has the slang SystemVerilog frontend built in), and for
#   verification: SymbiYosys and a Python venv with z3 (formal), pyvsc
#   (riscv-dv's Python generator).
# The Makefile and scripts pick them up from there before $PATH.
# usage: scripts/setup_tools.sh [verilator|spike|yosys|sby|venv ...]   (default: all)
# env: JOBS (default nproc)
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
SRC=$HERE/tools/src
PREFIX=$HERE/tools/install
JOBS=${JOBS:-$(nproc)}

VERILATOR_REPO=https://github.com/verilator/verilator
VERILATOR_REV=v5.028
SPIKE_REPO=https://github.com/riscv-software-src/riscv-isa-sim
SPIKE_REV=93a10ae685ac85bd3d8a62054f8f180a4f76fc82
YOSYS_REPO=https://github.com/YosysHQ/yosys
YOSYS_REV=v0.69
SBY_REPO=https://github.com/YosysHQ/sby
SBY_REV=79fc9eddca5e33a28cc2f2cd19c9825efd9a7255

fetch() {  # <repo> <rev> <dir>
  if [ ! -d "$3/.git" ]; then git clone --quiet "$1" "$3"; fi
  git -C "$3" fetch --quiet --tags origin
  git -C "$3" checkout --quiet --detach "$2"
}

build_verilator() {
  fetch "$VERILATOR_REPO" "$VERILATOR_REV" "$SRC/verilator"
  cd "$SRC/verilator"
  unset VERILATOR_ROOT
  autoconf
  ./configure --prefix="$PREFIX"
  make -j"$JOBS"
  make install
}

build_spike() {
  fetch "$SPIKE_REPO" "$SPIKE_REV" "$SRC/spike"
  mkdir -p "$SRC/spike/build"
  cd "$SRC/spike/build"
  ../configure --prefix="$PREFIX" --without-boost --without-boost-asio --without-boost-regex
  make -j"$JOBS"
  make install
}

build_yosys() {
  fetch "$YOSYS_REPO" "$YOSYS_REV" "$SRC/yosys"
  cd "$SRC/yosys"
  git submodule update --quiet --init --recursive
  cmake -B build . -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DYOSYS_ENABLE_UNIT_TESTS=OFF
  cmake --build build --parallel "$JOBS"
  cmake --install build --strip
}

build_sby() {
  fetch "$SBY_REPO" "$SBY_REV" "$SRC/sby"
  make -C "$SRC/sby" install PREFIX="$PREFIX"
}

build_venv() {   # z3 for sby (tools/install/venv/bin on PATH), pyvsc etc. for riscv-dv
  python3 -m venv "$PREFIX/venv"
  "$PREFIX/venv/bin/pip" install -q z3-solver PyYAML bitstring tabulate "pandas<=2.2.3" pyvsc pyucis pyboolector
}

mkdir -p "$SRC" "$PREFIX"
for t in "${@:-verilator spike yosys sby venv}"; do
  for x in $t; do "build_$x"; done
done
echo "installed in $PREFIX/bin:"
ls "$PREFIX/bin"
