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

## sky130 estimate and OpenLane

`syn/asic/sky130_synth.sh` maps a configuration onto the sky130_fd_sc_hd
standard cells with the project-local Yosys; the SRAM wrappers stay black
boxes (they become SRAM macros or flops in the physical flow) and the script
lists their shapes.  The PDK comes from volare
(`tools/install/venv/bin/volare enable --pdk sky130 --pdk-root tools/install/pdk <version>`).

| Preset | Standard cells | Cell area (without SRAMs) | Largest block |
|---|---|---|---|
| `TINY` | ~241k | 2.1 mm² | ROB 58k cells (16 entries) |
| `MIN` | ~370k | 3.3 mm² | ROB 129k cells (32 entries) |

The ROB stores the whole uop per entry, so it is a quarter to a third of
the core; it is the first target for area.

For the physical flow, `syn/asic/elab.sh` elaborates a configuration to
plain Verilog with `syn/asic/kz_core_asic.sv` as the top (the core without
the simulation-only outputs) and `syn/asic/openlane_config.json` is the
OpenLane 2 configuration (installed through Nix).  A full TINY run is work
in progress: synthesis inside OpenLane with the arrays as flops is slow.

## Vivado

`syn/vivado/pack.sh` bundles the sources into `build/kuzgun_vivado.tar.gz`;
on a Vivado host `vivado -mode batch -source run.tcl -tclargs 2W
xcvu9p-flga2104-2L-e 20 ["KZ_BP_DIR=1 ..."]` runs out-of-context synthesis
and place & route of `kz_core` and writes the fmax, the worst paths (also
per unit) and the utilisation per module.

First run, 2W on the VU9P (VCU118): about 32 MHz, 271k LUTs, 99k
flip-flops, 126 block RAMs.  All worst paths are the decode-time TAGE-SC-L
loop (fetch queue → decode → prediction → next fetch address → predictor
array address in one cycle, 92 logic levels), marked in the
[pipeline diagram](PIPELINE.md); splitting that prediction over two cycles
is the main lever.

## Formal

`formal/iq/iq.sby` (SymbiYosys + z3 / abc) proves the issue queue's
properties (no entry issued twice, issued entries valid and ready, entries
conserved, oldest-first select) unbounded for a small instance; see
[Verification](VERIFICATION.md).

```sh
scripts/setup_tools.sh sby venv
cd formal/iq && PATH=$PWD/../../tools/install/bin:$PWD/../../tools/install/venv/bin:$PATH sby -f iq.sby prove
```
