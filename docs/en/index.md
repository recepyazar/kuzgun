# Kuzgun

Kuzgun is a superscalar **out-of-order RV64GCB RISC-V core** written in
SystemVerilog.  It supports M/S/U privilege and Sv39 virtual memory and
**boots Linux** (OpenSBI 1.5.1 + Linux 6.6) in simulation.  The RTL is about
8k lines of plain SystemVerilog and simulates with Verilator alone.

![Kuzgun overview: fetch, decode and prediction, rename, issue, execute, commit; L1, L2, DRAM](img/overview.svg)

!!! note "Status"
    Kuzgun runs in simulation (Verilator).  It has been synthesised for area
    estimates, but it has not run on an FPGA or on silicon yet.

## Highlights

- **Out-of-order core**, widths as presets (1-, 2- and 4-wide): unified
  int/FP physical register file, early wakeup, 3-cycle load-to-use without
  replay, full bypass network.
- **Branch prediction**: a reference-grade TAGE-SC-L direction predictor,
  an ITTAGE indirect predictor, RAS and BTB, all removable.
- **Memory hierarchy**: non-blocking L1 I$ / D$ with prefetchers and a
  shared L2, every cache and predictor array on a synchronous SRAM wrapper.
- **Multicore**: 2–4 cores with coherent caches (MESI L1s, inclusive L2
  with a directory, atomics), SMP Linux on two harts; see
  [Multicore](multicore.md).
- **Configurable**: every structure, predictor and ISA extension (M, A, F,
  D, C, Zba, Zbb, Zbs, S/U modes) is a build knob; see
  [Configuration](configuration.md).
- **Verified hard**: lock-step co-simulation against Spike (including the
  whole Linux boot), riscv-tests, riscv-arch-test, riscv-dv, randomised
  memory-system stress, fuzzing, assertions and a formal proof of the issue
  queue; see [Verification](VERIFICATION.md).

| CoreMark IPC (simulation) | 1W | 2W | 4W |
|---|---|---|---|
| default memory system (100-cycle DRAM, L2, prefetchers) | 0.94 | 1.57 | 2.01 |

More numbers in [Results](results.md).

## Where to go next

| I want to... | Page |
|---|---|
| build the simulator and run programs | [Getting started](getting-started.md) |
| boot Linux, or type commands into it | [Running Linux](linux.md) |
| understand the microarchitecture | [Architecture](ARCHITECTURE.md), [Pipeline](PIPELINE.md), [An instruction's journey](walkthrough.md) |
| build a smaller or different core | [Configuration](configuration.md) |
| see how it is tested | [Verification](VERIFICATION.md) |
| estimate area / synthesise | [Synthesis](synthesis.md) |
| look up a simulator option or the memory map | [Reference](reference.md) |
