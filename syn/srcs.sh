# Source list for synthesis: the simulation file list with the synthesis SRAMs.
# usage: . syn/srcs.sh   (sets SYN_SRCS, SYN_INC)
_mk() { make -s -p -n sim -C "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null | sed -n "s/^$1 := //p" | head -1; }
SYN_SRCS="$(_mk FPU_SRCS) $(_mk RTL_SRCS | tr ' ' '\n' | grep -v 'rtl/kz_sram.sv' | tr '\n' ' ') syn/kz_sram_syn.sv"
SYN_INC="+incdir+third_party/cvfpu/common_cells/include"
