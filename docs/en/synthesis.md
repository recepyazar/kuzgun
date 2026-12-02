# Synthesis

The RTL is written to be synthesisable: every cache and predictor array goes
through the SRAM wrappers in `rtl/kz_sram.sv`, so moving to FPGA block RAM or
to ASIC SRAM macros means replacing those modules only.  Simulation-only
parts (the DRAM model, plusargs, DPI calls) live in `kz_soc.sv` /
`kz_dram.sv` and the testbench.

## Area estimate with Yosys

`syn/area.sh` synthesises one module of a configuration with the
project-local Yosys (slang SystemVerilog frontend) for a Xilinx family and
prints per-module cell counts.  `syn/kz_sram_syn.sv` replaces the simulation
SRAM models with the usual byte-enable template so the tools infer block
RAM.

```sh
scripts/setup_tools.sh yosys
syn/area.sh 1W kz_core            # -> build/syn_1W/kz_core.{log,stat}
DEFS="-DKZ_BP_DIR=2" syn/area.sh 1W kz_core
```

Measured on the 1W preset (Xilinx UltraScale+, full `kz_core`, about 1 h 40 min
and 4.5 GB of memory):

| Resource | 1W `kz_core` |
|---|---|
| LUTs | ~213k |
| flip-flops | ~86k |
| block RAM | 73 (49 RAMB18 + 24 RAMB36) |
| DSP | 33 |

Largest blocks (cells): decode + TAGE-SC-L + ITTAGE 62k, ROB 58k, frontend
32k, LSU 30k, D$ 22k, FPU 22k.  The configuration knobs (no TAGE, no FPU,
smaller ROB and caches) are the way to a core that fits a mid-size FPGA.

## Formal

`formal/iq/iq.sby` (SymbiYosys + z3 / abc) proves the issue queue's
properties (no entry issued twice, issued entries valid and ready, entries
conserved, oldest-first select) unbounded for a small instance; see
[Verification](VERIFICATION.md).

```sh
scripts/setup_tools.sh sby venv
cd formal/iq && PATH=$PWD/../../tools/install/bin:$PWD/../../tools/install/venv/bin:$PATH sby -f iq.sby prove
```
