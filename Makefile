# Kuzgun build: Verilator simulation model + tests
# Project-local tools (scripts/setup_tools.sh) take precedence over $PATH
TOOLS_BIN := $(CURDIR)/tools/install/bin
VERILATOR ?= $(if $(wildcard $(TOOLS_BIN)/verilator),$(TOOLS_BIN)/verilator,verilator)
BUILD     ?= build
# Core configuration preset: 1W, 2W (default) or 4W (see rtl/kz_pkg.sv)
CFG       ?= 2W
# Knob overrides (rtl/kz_pkg.sv), e.g. DEFS="-DKZ_BP_DIR=2 -DKZ_BTB_ENTRIES=0".
# A variant gets its own build directory obj_<CFG>_<hash of DEFS>.
DEFS      ?=
# Host CPU for the C++ model (CI uses a portable x86-64 level)
HOST_MARCH ?= native
# Parallel C++ compile jobs of one Verilator build
VJOBS     ?= 2
CFG_TAG   := $(CFG)$(if $(strip $(DEFS)),_$(shell printf '%s' '$(strip $(DEFS))' | md5sum | cut -c1-8))
FPU       := third_party/cvfpu

FPU_SRCS := \
  $(FPU)/common_cells/src/cf_math_pkg.sv \
  $(FPU)/src/fpnew_pkg.sv \
  $(FPU)/common_cells/src/lzc.sv \
  $(FPU)/common_cells/src/rr_arb_tree.sv \
  $(FPU)/src/fpnew_cast_multi.sv \
  $(FPU)/src/fpnew_classifier.sv \
  $(wildcard $(FPU)/vendor/opene906/E906_RTL_FACTORY/gen_rtl/clk/rtl/*.v) \
  $(wildcard $(FPU)/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fdsu/rtl/*.v) \
  $(wildcard $(FPU)/vendor/opene906/E906_RTL_FACTORY/gen_rtl/fpu/rtl/*.v) \
  $(wildcard $(FPU)/vendor/openc910/C910_RTL_FACTORY/gen_rtl/vfdsu/rtl/*.v) \
  $(FPU)/src/fpnew_divsqrt_th_32.sv \
  $(FPU)/src/fpnew_divsqrt_th_64_multi.sv \
  $(FPU)/src/fpnew_divsqrt_multi.sv \
  $(FPU)/vendor/cvw/fma/fmalza.sv \
  $(FPU)/src/fpnew_fma.sv \
  $(FPU)/src/fpnew_fma_multi.sv \
  $(FPU)/src/fpnew_noncomp.sv \
  $(FPU)/src/fpnew_opgroup_block.sv \
  $(FPU)/src/fpnew_opgroup_fmt_slice.sv \
  $(FPU)/src/fpnew_opgroup_multifmt_slice.sv \
  $(FPU)/src/fpnew_rounding.sv \
  $(FPU)/src/fpnew_top.sv

RTL_SRCS := \
  rtl/kz_pkg.sv rtl/kz_sram.sv rtl/kz_rvc_expand.sv rtl/kz_decoder.sv rtl/kz_tage_sc_l.sv rtl/kz_ittage.sv rtl/kz_bimodal.sv \
  rtl/kz_tlb.sv rtl/kz_ptw.sv rtl/kz_dcache.sv rtl/kz_frontend.sv rtl/kz_decode.sv \
  rtl/kz_rename.sv rtl/kz_iq.sv rtl/kz_rob.sv rtl/kz_exu.sv rtl/kz_dpf.sv rtl/kz_lsu.sv rtl/kz_csr.sv \
  rtl/kz_fpu.sv rtl/kz_core.sv rtl/kz_l2.sv rtl/kz_l2c.sv rtl/kz_dram.sv rtl/kz_memsys.sv rtl/kz_soc.sv

# tb/cosim_spike.cc links Spike (scripts/setup_tools.sh) for +cosim
SPIKE_INC  := $(CURDIR)/tools/install/include
SPIKE_LIBS := -L$(CURDIR)/tools/install/lib -lriscv -lsoftfloat -ldisasm -lfesvr -Wl,-rpath,$(CURDIR)/tools/install/lib
TB_SRCS    := $(CURDIR)/tb/tb_main.cpp $(CURDIR)/tb/cosim_spike.cc

VFLAGS := --cc --exe --build -j $(VJOBS) --top-module kz_soc -O3 --x-assign fast --x-initial fast \
  -Wno-fatal -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-DECLFILENAME \
  -Wno-PINCONNECTEMPTY -Wno-UNOPTFLAT -Wno-CASEINCOMPLETE -Wno-LATCH -Wno-MULTIDRIVEN \
  -Wno-TIMESCALEMOD -Wno-SELRANGE -Wno-ALWCOMBORDER -Wno-BLKANDNBLK -Wno-UNSIGNED -Wno-CMPCONST \
  +incdir+$(FPU)/common_cells/include -DKZ_TRACE -DKZ_ASSERT --assert -DKZ_CFG_$(CFG) $(DEFS) \
  -CFLAGS "-O2 -march=$(HOST_MARCH) -std=c++20 -I$(SPIKE_INC)" -LDFLAGS "$(SPIKE_LIBS)" --Mdir $(BUILD)/obj_$(CFG_TAG)

SIM := $(BUILD)/obj_$(CFG_TAG)/Vkz_soc
DBG := $(BUILD)/dbg_$(CFG_TAG)/Vkz_soc

.PHONY: sim clean simpath
simpath:   # print the simulator path of this CFG / DEFS
	@echo $(SIM)
sim: $(SIM)

$(SIM): $(RTL_SRCS) $(FPU_SRCS) tb/tb_main.cpp tb/cosim_spike.cc tb/cosim_spike.h
	@mkdir -p $(BUILD)
	$(VERILATOR) $(VFLAGS) $(FPU_SRCS) $(RTL_SRCS) $(TB_SRCS) -o Vkz_soc

# Caravel top (rtl/kz_caravel.sv) under tb/kz_caravel_sim.sv, which has kz_soc's
# ports: the same testbench and plusargs (make sim-caravel CFG=TINY)
CV := $(BUILD)/cv_$(CFG_TAG)/Vkz_soc
.PHONY: sim-caravel cvpath
cvpath:
	@echo $(CV)
sim-caravel: $(CV)
$(CV): $(RTL_SRCS) $(FPU_SRCS) rtl/sim/sky130_sram_2kbyte_1rw1r_32x512_8.sv rtl/kz_caravel.sv tb/kz_caravel_sim.sv tb/tb_main.cpp tb/cosim_spike.cc tb/cosim_spike.h
	@mkdir -p $(BUILD)
	$(VERILATOR) $(subst --top-module kz_soc,--top-module kz_caravel_sim --prefix Vkz_soc,$(subst $(BUILD)/obj_,$(BUILD)/cv_,$(VFLAGS))) \
	  $(FPU_SRCS) $(RTL_SRCS) rtl/sim/sky130_sram_2kbyte_1rw1r_32x512_8.sv rtl/kz_caravel.sv tb/kz_caravel_sim.sv $(TB_SRCS) -o Vkz_soc

# Verification builds
#   cov:   line + toggle coverage (run, then scripts/coverage.sh)
#   xrand: undriven / uninitialised state randomised; run with
#          +verilator+rand+reset+2 +verilator+seed+<N> so every seed starts
#          the arrays and flops without a reset from different values
COV   := $(BUILD)/cov_$(CFG_TAG)/Vkz_soc
XRAND := $(BUILD)/xr_$(CFG_TAG)/Vkz_soc
.PHONY: cov xrand
cov: $(COV)
xrand: $(XRAND)
$(COV): $(RTL_SRCS) $(FPU_SRCS) tb/tb_main.cpp tb/cosim_spike.cc tb/cosim_spike.h
	@mkdir -p $(BUILD)
	$(VERILATOR) $(subst $(BUILD)/obj_,$(BUILD)/cov_,$(VFLAGS)) --coverage-line --coverage-toggle \
	  $(FPU_SRCS) $(RTL_SRCS) $(TB_SRCS) -o Vkz_soc
$(XRAND): $(RTL_SRCS) $(FPU_SRCS) tb/tb_main.cpp tb/cosim_spike.cc tb/cosim_spike.h
	@mkdir -p $(BUILD)
	$(VERILATOR) $(subst --x-initial fast,--x-initial unique,$(subst --x-assign fast,--x-assign unique,$(subst $(BUILD)/obj_,$(BUILD)/xr_,$(VFLAGS)))) \
	  $(FPU_SRCS) $(RTL_SRCS) $(TB_SRCS) -o Vkz_soc

clean:
	rm -rf $(BUILD)

dbg: $(DBG)
$(DBG): $(RTL_SRCS) $(FPU_SRCS) tb/tb_main.cpp tb/cosim_spike.cc tb/cosim_spike.h
	@mkdir -p $(BUILD)
	$(VERILATOR) $(subst $(BUILD)/obj_,$(BUILD)/dbg_,$(VFLAGS)) -DKZ_DEBUG $(FPU_SRCS) $(RTL_SRCS) $(TB_SRCS) -o Vkz_soc

# Standalone predictor harness (RTL TAGE-SC-L on a branch trace)
BP := $(BUILD)/bp/Vkz_tage_sc_l
bp: $(BP)
$(BP): rtl/kz_sram.sv rtl/kz_tage_sc_l.sv tb/tb_bp.cpp
	@mkdir -p $(BUILD)
	$(VERILATOR) --cc --exe --build -j $(VJOBS) --top-module kz_tage_sc_l -O3 -Wno-fatal -Wno-WIDTH \
	  -CFLAGS "-O2" --Mdir $(BUILD)/bp rtl/kz_sram.sv rtl/kz_tage_sc_l.sv $(CURDIR)/tb/tb_bp.cpp -o Vkz_tage_sc_l

# Reference CBP-2016 TAGE-SC-L driver
tools/bp_ref/bp_ref: tools/bp_ref/bp_ref.cc tools/bp_ref/cbp2016_tage_sc_l.h
	g++ -O2 -std=c++17 -w $< -o $@
bp_ref: tools/bp_ref/bp_ref
