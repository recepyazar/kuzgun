# source this: environment for OpenRAM (git checkout 1.2.50) + sky130A
K=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export OPENRAM_HOME=$K/src/OpenRAM/compiler
export OPENRAM_TECH=$K/src/OpenRAM/technology
export PDK_ROOT=$K/install/pdk
export PDK=sky130A
export PATH=$K/install/gcroots/magic-vlsi/bin:$K/install/gcroots/netgen/bin:$K/install/gcroots/klayout/bin:$K/install/ngspice-nix/bin:$K/install/openram-venv/bin:$PATH
OPENRAM_PY=$K/install/openram-venv/bin/python3
