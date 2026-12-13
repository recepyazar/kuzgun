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

### Caravel top

`rtl/kz_caravel.sv` is the chip top for the Caravel user area
(`user_project_wrapper` ports): one core (TINY for the chip), on-chip
program / data SRAM at 0x8000_0000 and a one-line boot RAM at 0x1000, both
written over Wishbone by the management SoC, which then sets `CTRL.run`;
a line controller serves the I$ / D$ refills and writebacks in eight
64-bit beats; CLINT; a 16550-subset UART on GPIO 16 (TX) / 17 (RX) with a
16-byte TX FIFO (a THR write waits while it is full, so `printf` without
polling loses nothing), 16x-oversampled RX and the interrupt on `meip`;
the sifive,test0 finisher as a status register and pin.

| Wishbone address | Register |
|---|---|
| 0x3000_0000 + n | program SRAM |
| 0x3010_0000 + n | boot RAM (64 bytes) |
| 0x3020_0000 | CTRL: bit 0 run (core out of reset) |
| 0x3020_0004 | STATUS: bit 0 finished, the finisher's word |
| 0x3020_0008 | RTC_DIV: cycles per `mtime` tick |

`make sim-caravel CFG=TINY` builds it under `tb/kz_caravel_sim.sv`, which
has `kz_soc`'s ports, so the usual testbench and plusargs work: the wrapper
plays the management SoC (copies the boot ROM and the program over
Wishbone, then sets run), decodes the UART TX pin into the console and
drives the RX pin from `+uart-rx`.  On TINY the ISA tests (82 OK, the rest
need A / S mode), CoreMark, Dhrystone and the other benchmarks run in
lock-step with Spike, and a UART echo test takes its input on the RX pin
and interrupt.

The program memory is built from the PDK's OpenRAM macro
`sky130_sram_2kbyte_1rw1r_32x512_8` (512 x 32 bits, 0.28 mm²), two side by
side per 64-bit word (`rtl/sim/` holds a Verilator model with the macro's
ports and timing: inputs registered at the clock edge, data valid in the
next cycle only).  The chip gets 16 KiB, eight macros (~2.3 mm² of the
~10 mm² user area); the caches stay flops, since their 16-row arrays fit no
macro.  Programs for it are built with `-Os`, packed sections
(`sw/common/chip.ld`) and a 2 KiB stack (`STKSHIFT=11`): CoreMark (11.2 KiB),
median, multiply, towers and vvadd fit and pass in lock-step on the 16 KiB
build (`make sim-caravel CFG=TINY DEFS=-DKZ_CV_MEM_KB=16`, nightly job
`caravel`); CoreMark takes 1.21 M cycles for two iterations (1.65
CoreMark/MHz).  The default simulation memory is 256 KiB, for the usual
test programs (the runtime's default stack is 128 KiB).

### Timing before placement

`syn/asic/caravel_synth.sh [CFG] [period ns]` synthesises `kz_caravel`
(Yosys, ABC with the period as delay target, flops for the caches, the
SRAM macros as black boxes with their liberty timing) and runs OpenROAD:
`repair_design -buffer_gain` (buffering and sizing, no placement yet, so no
wire delay) and STA, with the hierarchical net names on the paths.  TINY,
16 KiB: 3.0 mm² of cells after synthesis, ~3.9 mm² after buffering (6.2
mm² with the macros).  At 25 ns the worst path is 26.1 ns (-1.3 ns, ~38
MHz before wires): the LSU's address adder in the A stage (`u_lsu.au`,
rs1 + imm) feeds, in the same cycle, the D$ read request, its bank choice
and the decision whether a store rides along, and ends in the D$ data
bank flops (`u_dc.g_bank.u_data.mem`) and the LSU's M-stage registers; all
40 worst endpoints are there.  Placement and routing add wire delay, so
the chip clock will be lower; the next step is the physical flow.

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
