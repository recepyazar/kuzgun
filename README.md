# Kuzgun — RV64GCB out-of-order RISC-V core

Kuzgun is a superscalar out-of-order RV64GCB (RV64GC + Zba/Zbb/Zbs) core in
SystemVerilog, built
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
| riscv-tests rv64ui/um/ua/uf/ud/uc/uzba/uzbb/uzbs/mi/si, physical + virtual (302 tests) | 299 commit-for-commit identical to Spike; 3 benign differences (`marchid`=0 vs Spike's 5; a spurious SC failure in Spike in `lrsc` p/v) |
| riscv-tests benchmarks + CoreMark | all pass (CoreMark CRCs match the reference values) |
| riscv-tests benchmarks + CoreMark built with `-march=rv64gc_zba_zbb_zbs` | all pass; commit logs identical to Spike up to the final statistics print (cycle counts differ by nature) |
| OpenSBI 1.5.1 + Linux 6.6 (`CONFIG_RISCV_ISA_ZBB=y`) | boots to user space `/init`, powers off via SBI SRST; `/proc/cpuinfo` shows `zba_zbb_zbs` and the kernel's Zbb string routines run on the core |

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

2W CoreMark ≈ 3.57 CoreMark/MHz with `rv64gc`, **≈ 3.84 CoreMark/MHz with
`rv64gcb`** (cycle count from `rdcycle`, 3 iterations).

### B extension speed-up (2W, same sources, `-march=rv64gc` → `rv64gc_zba_zbb_zbs`)
| Benchmark | Instructions | Cycles | Speed-up |
|---|---|---|---|
| CoreMark | 1 258 171 → 1 138 326 | 861 250 → 801 293 | **1.075** |
| rsort    | 365 780 → 316 602 | 363 214 → 343 298 | 1.058 |
| spmv     | 73 626 → 63 170 | 84 306 → 79 853 | 1.056 |
| median   | 11 544 → 11 520 | 13 500 → 13 281 | 1.016 |
| dhrystone, memcpy, multiply, qsort, towers | ≤ 0.4 % fewer | – | 1.000–1.002 |
| vvadd    | 7 377 → 7 359 | 8 105 → 8 219 | 0.986 (code layout) |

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
* Spike (riscv-isa-sim) for co-simulation (run as `--isa=rv64gcb_zicntr`),
  dtc for device trees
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
MARCH=rv64gc_zba_zbb_zbs scripts/build_bench.sh <riscv-tests> build/bench_b <coremark>
build/obj_2W/Vkz_soc +elf=build/bench/coremark.riscv

# co-simulate a benchmark (counter reads differ by nature and are skipped)
build/obj_2W/Vkz_soc +elf=build/bench_b/coremark.riscv +trace=k.trace
spike --isa=rv64gcb_zicntr -l --log-commits build/bench_b/coremark.riscv 2> s.log
python3 scripts/cosim_diff.py k.trace s.log --skip-counters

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
top of `tinyconfig`), a minimal libc-free `/init` and `patches/`: a backport
of the upstream fix *RISC-V: Drop invalid test from CONFIG_AS_HAS_OPTION_ARCH*
(without it, LLVM 18 silently disables `CONFIG_RISCV_ISA_ZBB` on v6.6).  The
build script applies it idempotently and stops if Zbb did not get enabled.
```sh
scripts/build_linux.sh <linux-6.6 src> <opensbi-1.5.1 src> build_linux/work
build/obj_2W/Vkz_soc +elf=build_linux/work/fw_payload.elf +dtb=sw/linux/kuzgun.dtb \
    +max-cycles=200000000 +progress=20000000
```
Result on the 2W core: OpenSBI → Linux 6.6 → `/init` in user space →
power-off through SBI SRST in about 56 M cycles (52.4 M instructions,
IPC 0.94, conditional-branch accuracy 99.51 %, MPKI 0.56); full log in
[docs/linux_boot.log](docs/linux_boot.log).  The console is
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
