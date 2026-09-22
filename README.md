# Kuzgun — RV64GC out-of-order RISC-V core

Kuzgun is a superscalar out-of-order RV64GC core in SystemVerilog, built
around a reference-grade **TAGE-SC-L** direction predictor plus an
**ITTAGE** indirect-target predictor.  It supports M/S/U privilege and Sv39
virtual memory and **boots Linux** (OpenSBI 1.5.1 + Linux 6.6) in simulation.

* Widths are parameterized: 1-, 2- and 4-wide presets (`CFG=1W|2W|4W`)
* Unified int/FP physical register file, 64-entry ROB (2W), early wakeup,
  full bypass network
* FPU: OpenHW/PULP [CVFPU (fpnew)](https://github.com/openhwgroup/cvfpu),
  vendored in `third_party/cvfpu`
* Verified commit-for-commit against Spike on riscv-tests

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the microarchitecture.

## Results (simulation)

### Correctness (all three configurations)
| Suite | Result |
|---|---|
| riscv-tests rv64ui/um/ua/uf/ud/uc/mi/si, physical + virtual (222 tests) | 220 commit-for-commit identical to Spike; 2 benign differences (`marchid`=0 vs Spike's 5; one spurious SC failure in Spike) |
| riscv-tests benchmarks + CoreMark | all pass (CoreMark CRCs match the reference values) |
| OpenSBI 1.5.1 + Linux 6.6 | boots to user space `/init`, powers off via SBI SRST |

`ma_data` traps on misaligned accesses exactly like Spike does without
misaligned support; some `-v-` tests built with clang fail identically on
Spike and on Kuzgun (test-environment issue, not a core issue).

### Performance (IPC)
| Benchmark | 1W | 2W | 4W |
|---|---|---|---|
| CoreMark   | 0.92 | 1.46 | 1.82 |
| Dhrystone  | 0.94 | 1.44 | 1.51 |
| multiply   | 0.96 | 1.82 | 2.64 |
| qsort      | 0.78 | 1.13 | 1.31 |

2W CoreMark ≈ 3.5 CoreMark/MHz (cycle count from `rdcycle`).

### Branch prediction accuracy vs. the reference
Conditional-branch accuracy on identical branch traces.  *Reference* is
André Seznec's CBP-2016 64 KB TAGE-SC-L (as distributed with CBP-2025),
run with immediate update.  *RTL ideal* is `kz_tage_sc_l.sv` in the same
immediate-update setting (`make bp`), *Pipeline* is the full 2W core.

| Workload | Reference | RTL ideal | Pipeline (2W) |
|---|---|---|---|
| CoreMark (189K br.) | 99.063 % | **99.097 %** | 99.089 % |
| Dhrystone | 99.865 % | 99.863 % | 99.858 % |
| median    | 89.015 % | 89.205 % | 88.34 % |
| spmv      | 85.091 % | 85.298 % | 85.00 % |
| qsort (random data) | 84.126 % | 84.020 % | 84.01 % |
| Linux boot (6.0M br.) | – | – | 99.51 % |

## Directory layout
```
rtl/            core RTL (kz_*.sv)
tb/             Verilator testbenches (SoC, standalone predictor)
third_party/    CVFPU (fpnew) + needed common_cells
scripts/        build/run/regression/co-simulation scripts
sw/             bare-metal runtime (UART printf), CoreMark port, Linux bits
tools/bp_ref/   reference TAGE-SC-L driver and trace converter
docs/           architecture notes
```

## Requirements
* Verilator ≥ 5.0 (tested with 5.028)
* clang/lld with the RISC-V target (tested with LLVM 18) — no GCC RISC-V
  toolchain needed
* Spike (riscv-isa-sim) for co-simulation, dtc for device trees
* riscv-tests, CoreMark, OpenSBI and Linux sources (cloned separately)

## Quick start
```sh
make sim                 # 2-wide build -> build/obj_2W/Vkz_soc
make sim CFG=4W          # 4-wide build
make bp                  # standalone TAGE-SC-L harness
make bp_ref              # reference CBP-2016 TAGE-SC-L driver

# riscv-tests (clang-built)
scripts/build_isa_tests.sh <riscv-tests> build/isa
scripts/run_isa.sh build/obj_2W/Vkz_soc build/isa '*-p-*'

# co-simulation against Spike
scripts/cosim_all.sh build/obj_2W/Vkz_soc build/isa '*'

# benchmarks + CoreMark
scripts/build_bench.sh <riscv-tests> build/bench <coremark>
build/obj_2W/Vkz_soc +elf=build/bench/coremark.riscv

# full regression for one configuration
scripts/regress.sh 2W
```

### Simulator options
```
+elf=<file>          program to load (entry reached via the boot ROM at 0x1000)
+dtb=<file>          device tree placed at 0x1020 (a1 at entry)
+trace=<file>        Spike-compatible commit log
+max-cycles=<N>      simulation limit
+progress=<N>        print progress every N cycles
+uart-quiet          suppress UART output
```

### Predictor comparison
```sh
build/obj_2W/Vkz_soc +elf=prog.riscv +trace=prog.trace
python3 tools/bp_ref/trace2br.py prog.trace prog.br
tools/bp_ref/bp_ref prog.br            # reference TAGE-SC-L 64KB
build/bp/Vkz_tage_sc_l prog.br         # RTL predictor, ideal update
```

### Linux
`sw/linux/` holds the device tree, the kernel config fragment (applied on
top of `tinyconfig`) and a minimal libc-free `/init`.
```sh
scripts/build_linux.sh <linux-6.6 src> <opensbi-1.5.1 src> build_linux/work
build/obj_2W/Vkz_soc +elf=build_linux/work/fw_payload.elf +dtb=sw/linux/kuzgun.dtb \
    +max-cycles=200000000 +progress=20000000
```
Result on the 2W core: OpenSBI → Linux 6.6 → `/init` in user space →
power-off through SBI SRST in about 56 M cycles (52.5 M instructions,
IPC 0.94, conditional-branch accuracy 99.51 %, MPKI 0.56).  The console is
`hvc0` (SBI); the 16550 is also probed as `ttyS0` but has no interrupt line.

## SoC memory map
| Region | Base | Size |
|---|---|---|
| Boot ROM | 0x0000_1000 | 60 KiB |
| Test finisher (sifive,test0) | 0x0010_0000 | 4 KiB |
| CLINT | 0x0200_0000 | 768 KiB |
| PLIC (reserved) | 0x0C00_0000 | 64 MiB |
| UART 16550 | 0x1000_0000 | 4 KiB |
| DRAM | 0x8000_0000 | 256 MiB (model) |

## License notes
Kuzgun RTL is original work.  `third_party/cvfpu` keeps its upstream
licenses (Solderpad 0.51 / Apache-2.0, see `README.license.md` there), with
vendored OpenC910/OpenE906 units under their own licenses.  `tools/bp_ref/cbp2016_tage_sc_l.h` is
André Seznec's CBP-2016 predictor from the CBP-2025 framework.
