# Kuzgun — RV64GCB out-of-order RISC-V core

[![CI](https://github.com/recepyazar/kuzgun/actions/workflows/ci.yml/badge.svg)](https://github.com/recepyazar/kuzgun/actions/workflows/ci.yml)
[![Nightly](https://github.com/recepyazar/kuzgun/actions/workflows/nightly.yml/badge.svg)](https://github.com/recepyazar/kuzgun/actions/workflows/nightly.yml)
[![Docs](https://github.com/recepyazar/kuzgun/actions/workflows/docs.yml/badge.svg)](https://recepyazar.github.io/kuzgun/)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

**Documentation: [recepyazar.github.io/kuzgun](https://recepyazar.github.io/kuzgun/en/)** ·
**Türkçe: [recepyazar.github.io/kuzgun/tr](https://recepyazar.github.io/kuzgun/tr/)**

Kuzgun is a superscalar out-of-order **RV64GCB** (RV64GC + Zba/Zbb/Zbs)
core in SystemVerilog.  It supports M/S/U privilege and Sv39 virtual memory
and **boots Linux** (OpenSBI 1.5.1 + Linux 6.6, busybox user space) in
simulation, also **SMP Linux on two cores** with coherent caches.  It simulates with Verilator alone and is verified in lock-step
against Spike.

![Kuzgun overview: fetch, decode and prediction, rename, issue, execute, commit; L1, L2, DRAM](docs/en/img/overview.svg)

## Highlights

- **Out-of-order core** in 1-, 2- and 4-wide presets: unified int/FP
  physical register file, early wakeup, 3-cycle load-to-use without replay,
  full bypass network.
- **Branch prediction**: a reference-grade TAGE-SC-L direction predictor,
  an ITTAGE indirect-target predictor, RAS and BTB.
- **Memory hierarchy**: non-blocking 16 KiB L1 I$ and D$ with prefetchers,
  a shared non-blocking 256 KiB L2 and a DRAM model with latency, bandwidth
  and stall knobs.  Every cache and predictor array sits on a synchronous
  SRAM wrapper.
- **Multicore**: 2–4 cores with coherent caches (MESI L1 D$, a shared
  inclusive L2 with a precise directory, TileLink-C style channels),
  atomics with forward-progress rules; the protocol is proven on a formal
  model and SMP Linux boots in lock-step on two harts.
- **FPU**: OpenHW/PULP [CVFPU (fpnew)](https://github.com/openhwgroup/cvfpu),
  vendored in `third_party/cvfpu`.
- **Configurable**: widths, sizes, the predictors and every ISA extension
  (M, A, F, D, C, Zba, Zbb, Zbs, S/U modes) are build knobs; `MIN` is the
  smallest Linux-capable core, `TINY` an M-mode-only core.
- **Verified**: lock-step co-simulation against Spike (every commit, trap,
  interrupt and store, including the whole Linux boot and busybox user
  space), riscv-tests, riscv-arch-test, riscv-dv, fuzzing, memory-system
  stress, assertions and a formal proof of the issue queue; a nightly CI
  campaign on GitHub.

## Results

![IPC per benchmark for 1W, 2W and 4W](docs/en/img/ipc.svg)

| (simulation, 100-cycle DRAM) | 1W | 2W | 4W |
|---|---|---|---|
| CoreMark IPC | 0.94 | 1.57 | 2.01 |
| Dhrystone IPC | 0.95 | 1.65 | 1.75 |
| CoreMark/MHz | | 3.86 (`rv64gc`), 4.17 (`rv64gcb`) | |
| Linux 6.6 kernel boot | | 27.40 M cycles | |

| Verification (2W) | Result |
|---|---|
| riscv-tests (323, physical + virtual memory) | identical to Spike except 5 documented, legal differences |
| riscv-arch-test 3.10.0 (221) | 221 / 221 identical to Spike, signatures included |
| Lock-step Linux boot + busybox self-test | 115 M instructions, 20 k traps identical to Spike |
| Lock-step fuzzing, memory-system stress | random programs and memory systems in the nightly CI |

Everything else (memory-hierarchy sweeps, top-down cycle accounting,
predictor accuracy against the reference, SRAM arrays, the bugs found):
[Results](https://recepyazar.github.io/kuzgun/en/results/) and
[Verification](https://recepyazar.github.io/kuzgun/en/VERIFICATION/).

## Quick start

Needs clang/lld with the RISC-V target (LLVM 18), g++, make, python3 and
dtc; Verilator 5.028 and Spike are built into the tree.

```sh
scripts/setup_tools.sh verilator spike   # once: project-local Verilator + Spike -> tools/install
scripts/ci/fetch_sources.sh              # pinned riscv-tests, riscv-arch-test, CoreMark -> tools/src
scripts/ci/build_tests.sh                # ISA, arch-test, benchmarks, directed tests -> build/
make sim                                 # 2W simulator -> build/obj_2W/Vkz_soc (CFG=1W|4W|MIN|TINY)

build/obj_2W/Vkz_soc +elf=build/bench/coremark.riscv        # run CoreMark
scripts/lockstep_all.sh build/obj_2W/Vkz_soc build/isa      # lock-step vs Spike: OK=320 TESTFAIL=1 N/A=2
scripts/ci/run.sh smoke                                     # the CI smoke set
```

Linux and an interactive busybox shell in simulation:
[Running Linux](https://recepyazar.github.io/kuzgun/en/linux/).
Two or four cores: `make sim CFG=2W DEFS="-DKZ_NUM_HARTS=2"`
([Multicore](https://recepyazar.github.io/kuzgun/en/multicore/)).
Build variants, e.g. `make sim CFG=2W DEFS="-DKZ_BP_DIR=1 -DKZ_HAS_F=0"`:
[Configuration](https://recepyazar.github.io/kuzgun/en/configuration/).

## Documentation

| Page | Content |
|---|---|
| [Getting started](https://recepyazar.github.io/kuzgun/en/getting-started/) | requirements, building, running programs |
| [Architecture](https://recepyazar.github.io/kuzgun/en/ARCHITECTURE/) | microarchitecture, branch prediction, memory hierarchy |
| [Pipeline](https://recepyazar.github.io/kuzgun/en/PIPELINE/) | cycle-by-cycle diagram: stages, pipeline registers, redirects |
| [An instruction's journey](https://recepyazar.github.io/kuzgun/en/walkthrough/) | stage by stage: what each block does to an instruction |
| [Configuration](https://recepyazar.github.io/kuzgun/en/configuration/) | presets and build knobs |
| [Multicore](https://recepyazar.github.io/kuzgun/en/multicore/) | coherent caches, atomics, verification, SMP Linux |
| [Verification](https://recepyazar.github.io/kuzgun/en/VERIFICATION/) | methods, campaigns, CI, coverage gaps |
| [Running Linux](https://recepyazar.github.io/kuzgun/en/linux/) | boot test, busybox, user-space tests |
| [Results](https://recepyazar.github.io/kuzgun/en/results/) | performance and accuracy tables |
| [Synthesis](https://recepyazar.github.io/kuzgun/en/synthesis/) | Yosys / sky130 / Vivado flows |
| [Reference](https://recepyazar.github.io/kuzgun/en/reference/) | simulator options, SoC memory map |

The sources are in `docs/en` and `docs/tr` (see [docs/README.md](docs/README.md)).

## Directory layout

```
rtl/            core RTL (kz_*.sv), L2, DRAM model
tb/             Verilator testbenches (SoC with Spike co-simulation, standalone predictor)
third_party/    CVFPU (fpnew) + needed common_cells
scripts/        build, regression, co-simulation, stress and fuzzing scripts; ci/ for GitHub Actions
sw/             bare-metal runtime, CoreMark port, memory microbenchmarks, directed tests, Linux bits
formal/         SymbiYosys proofs
syn/            synthesis flows (Yosys area, sky130 / OpenLane, Vivado)
tools/bp_ref/   reference TAGE-SC-L driver and trace converter
docs/           documentation site sources (en/, tr/)
```

## License

Kuzgun is licensed under the Apache License 2.0 ([LICENSE](LICENSE)).
`third_party/cvfpu` keeps its upstream licenses (Solderpad 0.51 /
Apache-2.0, see `README.license.md` there), with vendored OpenC910/OpenE906
units under their own licenses.  `tools/bp_ref/cbp2016_tage_sc_l.h` is
André Seznec's CBP-2016 predictor from the CBP-2025 framework.
