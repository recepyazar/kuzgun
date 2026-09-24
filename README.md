# Kuzgun — RV64GCB out-of-order RISC-V core

Kuzgun is a superscalar out-of-order RV64GCB (RV64GC + Zba/Zbb/Zbs) core in
SystemVerilog, built
around a reference-grade **TAGE-SC-L** direction predictor plus an
**ITTAGE** indirect-target predictor.  It supports M/S/U privilege and Sv39
virtual memory and **boots Linux** (OpenSBI 1.5.1 + Linux 6.6) in simulation.

* Widths are parameterized: 1-, 2- and 4-wide presets (`CFG=1W|2W|4W`)
* Unified int/FP physical register file, 64-entry ROB (2W), early wakeup,
  full bypass network
* Memory hierarchy: non-blocking 16 KiB I$ (8 fills in flight, next-line
  prefetch, optional fetch-directed prefetch) + non-blocking 16 KiB D$ (16 MSHRs, hit-under-miss /
  miss-under-miss, stride prefetcher) + 256 KiB shared non-blocking L2, in
  front of a 100-cycle DRAM model; every feature can be switched off at run
  time for ablation studies
* FPU: OpenHW/PULP [CVFPU (fpnew)](https://github.com/openhwgroup/cvfpu),
  vendored in `third_party/cvfpu`
* Verified commit-for-commit against Spike on riscv-tests

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the microarchitecture.

## Results (simulation)

### Correctness (all three configurations)
| Suite | Result |
|---|---|
| riscv-tests rv64ui/um/ua/uf/ud/uc/uzba/uzbb/uzbs/mi/si, physical + virtual (302 tests) | 299 commit-for-commit identical to Spike; 3 benign differences (`marchid`=0 vs Spike's 5; a spurious SC failure in Spike in `lrsc` p/v) |
| riscv-tests benchmarks + CoreMark | all pass (CoreMark CRCs match the reference values; CoreMark's own "Errors detected" line only reflects its ≥10 s rule for official runs) |
| riscv-tests benchmarks + CoreMark (`rv64gc` and `rv64gc_zba_zbb_zbs` builds) and the memory microbenchmarks | all pass; commit logs identical to Spike from the first to the last instruction (run with `+cosim-counters`) |
| ISA tests with every memory-hierarchy feature switched off (`+no-l2 +no-nb +no-pf +no-inb`) | same 299 / 302 result |
| OpenSBI 1.5.1 + Linux 6.6 (`CONFIG_RISCV_ISA_ZBB=y`) | boots to user space `/init`, powers off via SBI SRST; `/proc/cpuinfo` shows `zba_zbb_zbs` and the kernel's Zbb string routines run on the core |

`ma_data` traps on misaligned accesses exactly like Spike does without
misaligned support; some `-v-` tests built with clang fail identically on
Spike and on Kuzgun (test-environment issue, not a core issue).

### Performance (IPC, default memory system: 100-cycle DRAM, L2, non-blocking I$ and D$, prefetchers)
| Benchmark | 1W | 2W | 4W |
|---|---|---|---|
| CoreMark   | 0.91 | 1.46 | 1.82 |
| Dhrystone  | 0.93 | 1.42 | 1.50 |
| multiply   | 0.94 | 1.76 | 2.52 |
| qsort      | 0.78 | 1.13 | 1.32 |
| spmv       | 0.68 | 0.86 | 0.91 |
| median     | 0.63 | 0.82 | 0.89 |

2W CoreMark ≈ 3.57 CoreMark/MHz with `rv64gc`, **≈ 3.84 CoreMark/MHz with
`rv64gcb`** (cycle count from `rdcycle`, 3 iterations).  Earlier versions of
this table used an idealised 14-cycle memory without an L2.

### Memory hierarchy
**Why it was needed.**  With the original memory system (blocking D$, no L2)
the IPC of data-walking code collapses as DRAM latency grows (2W):

| IPC | 14 cycles | 100 cycles | 200 cycles |
|---|---|---|---|
| CoreMark | 1.46 | 1.44 | 1.42 |
| qsort    | 1.13 | 1.02 | 0.92 |
| rsort    | 1.04 | 0.76 | 0.58 |
| memcpy   | 1.16 | 0.75 | 0.49 |
| vvadd    | 0.92 | 0.45 | 0.28 |
| spmv     | 0.89 | 0.35 | 0.20 |

CoreMark and Dhrystone are cache resident (CoreMark performs 205 DRAM reads
in total), so they barely notice.

**Ablation** (2W, 100-cycle DRAM, 16 B/cycle).  Speed-up over the original
memory system (blocking I$ and D$, no L2, no prefetch); *kernel* rows time
only the measured loop of `sw/membench/membench.c`, the others the whole
program.  L2, NB (non-blocking loads) and PF (D$ prefetcher) are switched on
one at a time, then all three, then the non-blocking I$ with its next-line
prefetcher on top:

| Program | Metric | L2 | NB | PF | D side (all three) | + I$ | IPC before → after |
|---|---|---|---|---|---|---|---|
| CoreMark   | program | 1.00× | 1.00× | 1.00× | 1.00× | 1.01× | 1.44 → 1.46 |
| Dhrystone  | program | 1.00× | 1.00× | 1.00× | 1.00× | 1.02× | 1.39 → 1.42 |
| memcpy     | program | 1.33× | 1.10× | 1.60× | 1.62× | **1.63×** | 0.75 → 1.23 |
| rsort      | program | 1.21× | 1.01× | 1.12× | 1.33× | **1.33×** | 0.78 → 1.04 |
| spmv       | program | 1.30× | 1.13× | 1.58× | 1.99× | **2.01×** | 0.43 → 0.86 |
| vvadd      | program | 0.97× | 1.02× | 1.49× | 1.49× | **1.73×** | 0.49 → 0.84 |
| median     | program | 0.97× | 1.00× | 1.27× | 1.28× | **1.41×** | 0.58 → 0.82 |
| towers     | program | 0.99× | 1.00× | 1.02× | 1.02× | **1.14×** | 0.72 → 0.82 |
| qsort      | program | 1.00× | 1.00× | 1.10× | 1.10× | 1.11× | 1.02 → 1.13 |
| multiply   | program | 0.99× | 1.00× | 1.04× | 1.04× | 1.09× | 1.61 → 1.76 |
| stream triad, 96 KiB (L2 resident) | kernel | 3.05× | 1.62× | 4.05× | 4.28× | **4.29×** | |
| stream triad, 3 MiB   | kernel | 0.96× | 1.66× | 4.24× | 4.36× | **4.36×** | |
| sequential sum, 2 MiB | kernel | 0.95× | 1.98× | 7.38× | 7.69× | **7.69×** | |
| pointer chase, 128 KiB | kernel | 6.62× | 1.00× | 1.00× | 6.62× | **6.62×** | |
| pointer chase, 2 MiB   | kernel | 0.95× | 1.00× | 1.00× | 0.95× | 0.95× | |
| random update (GUPS), 2 MiB | kernel | 1.00× | 1.34× | 1.73× | 1.82× | **1.82×** | |

* The **D$ prefetcher** is the largest single win for anything that walks
  arrays; **non-blocking loads** matter for independent random misses (GUPS)
  and when the prefetcher cannot keep up; the **L2** wins whenever the working
  set fits in 256 KiB and costs ~5 % (its tag lookup) on pure DRAM-latency
  chains that miss it (2 MiB pointer chase).
* The **non-blocking I$** matters where instruction misses are a visible
  share of the run: short programs whose cold code misses dominate (vvadd,
  median, towers) and Linux.
* **Linux** (2W).  The boot contains fixed-time waits (timers, the
  0.2 s sleep in `/init`), so total cycles are not a performance measure;
  the runs are timed between UART milestones instead (`+uart-ts`):

  | Configuration | Kernel boot (`Linux version` → `Run /init`) | 5000 × `getppid()` |
  |---|---|---|
  | original memory system, flush on every CSR write | 52.06 M cycles | 1.435 M |
  | L2 + non-blocking D$ + D-prefetch, blocking I$ (`+no-inb`) | 28.01 M | 1.174 M |
  | + non-blocking I$, no I-prefetch (`+no-ipf`) | 27.89 M | 1.171 M |
  | + next-line I-prefetch (**default**) | **27.46 M** | **1.171 M** |
  | + fetch-directed I-prefetch (`+fdip`) | 27.36 M | 1.171 M |
  | default, but flush on every CSR write (`+csr-flush-all`) | 27.71 M | 1.419 M |

  The kernel boot is **1.90× faster** than with the original memory system.
  Non-blocking I$ + next-line prefetch gain 2.0 %; most of that is the
  prefetcher, the rest is starting the correct-path miss while a wrong-path
  fill is still in flight.
* A **fetch-directed I-prefetcher** (`+fdip`: a run-ahead pointer that
  follows the BTB-predicted path up to 512 B ahead of fetch) lowers the
  Linux I$ MPKI from 1.18 to 0.91 but the kernel boot time by only 0.4 %
  while adding 5 % DRAM reads: the remaining fetch stalls mostly overlap
  backend stalls or happen on wrong paths.  Walking a whole line per cycle
  or running 1 KiB ahead did not help (1 KiB was worse from cache
  pollution).  It is off by default and kept for larger code footprints.
* `scripts/memsweep.sh` reproduces these tables; every run prints I$/D$/L2/
  DRAM/prefetch statistics.

### Where the cycles go (top-down commit-slot accounting)
Every cycle the simulator charges the `COMMIT_W` commit slots either to a
retiring instruction or to the reason the oldest non-retiring slot is stuck
(bad speculation after a flush, frontend, memory, execution latency,
serialising op, ...).  Idle cycles (WFI waiting for an interrupt) are
reported separately.  2W, default configuration, % of commit slots:

| Workload | Retire | Bad spec. | Frontend | Memory: D$ miss | Memory: load-to-use | Core: ALU/branch latency | Core: other |
|---|---|---|---|---|---|---|---|
| CoreMark  | 72.8 | 0.9  | 0.1 | 0.2  | 10.0 | 12.5 | 2.3 (1-branch/cycle rule 1.4) |
| Dhrystone | 71.2 | 0.6  | 0.3 | 0.5  | 21.8 | 3.0  | 1.7 (div 1.4) |
| memcpy    | 61.5 | 0.4  | 0.2 | 0.5  | 36.4 | 0.2  | 0.7 |
| qsort     | 56.7 | 14.2 | 0.1 | 0.6  | 7.8  | 18.2 | 0.7 |
| median    | 41.1 | 15.1 | 2.4 | 3.9  | 10.3 | 18.6 | 6.7 (div 6.5) |
| spmv      | 43.2 | 4.4  | 0.4 | 24.3 | 5.4  | 4.8  | 17.2 (FPU 15.2) |
| Linux boot (busy cycles) | 56.3 | 2.1 | 1.1 | 6.5 | 20.8 | 7.3 | 5.2 (div 3.0) |

(Smaller categories such as the in-order memQ, DTLB and serialising ops are
printed by the simulator but omitted here.)  What this led to:

* **CSR writes no longer flush the pipeline unless they must.**  The first
  Linux breakdown charged 7.3 % of all slots to refills after non-branch
  flushes and 20 % of the dispatched uops were thrown away: every CSR write
  flushed, and Linux writes `sstatus.SIE` (interrupt enable, around every
  spinlock) and `sscratch` (every trap) constantly.  Now only `satp`,
  `frm`/`fcsr` and `mstatus`/`sstatus` writes that change a bit younger
  instructions depend on (SUM, MXR, MPRV, MPP, FS, TVM, TW, TSR, ...) flush;
  other-flush refills dropped to 1.5 % and a syscall round trip from 284 to
  234 cycles (`+csr-flush-all` restores the old behaviour).
* **WFI waits for an interrupt** (pending in `mip & mie`, or a 64 K-cycle
  timeout) instead of retiring as a NOP, so the Linux idle loop no longer
  spins and its cycles are reported as idle.
* The largest remaining item is **load-to-use latency**: a dependent op
  issues 4 cycles after the load issues (memQ → operand read → AGU/DTLB →
  D$ → late wakeup).  Speculative wakeup of load consumers would take it to
  3 cycles.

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
| median    | 89.015 % | 89.205 % | 88.91 % |
| spmv      | 85.091 % | 85.298 % | 85.14 % |
| qsort (random data) | 84.126 % | 84.020 % | 84.06 % |
| Linux boot (6.0M br.) | – | – | 99.51 % |

## Directory layout
```
rtl/            core RTL (kz_*.sv), L2, DRAM model
tb/             Verilator testbenches (SoC, standalone predictor)
third_party/    CVFPU (fpnew) + needed common_cells
scripts/        build/run/regression/co-simulation scripts
sw/             bare-metal runtime (UART printf), CoreMark port, memory
                microbenchmarks (sw/membench), Linux bits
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

# memory-hierarchy microbenchmarks and sweeps
scripts/build_membench.sh build/membench
scripts/memsweep.sh build/obj_2W/Vkz_soc "+no-l2 +no-nb +no-pf;+pf-dist=8" build/membench/*.riscv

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
+mem-lat=<N>         DRAM latency in cycles (default 100)
+mem-ii=<N>          cycles per 64 B DRAM transfer (default 4, i.e. 16 B/cycle)
+no-l2 +no-nb +no-pf disable the L2 / non-blocking loads / D$ prefetcher
+pf-dist=<N>         prefetch distance (default 8 lines)
+no-inb +no-ipf      blocking I$ (one fill, no I-prefetch) / no I-prefetch
+fdip                enable the fetch-directed (BTB run-ahead) I-prefetcher
+cosim-counters      cycle/mcycle read as instret (Spike behaviour) for co-simulation
+uart-ts             prefix every UART output line with the current cycle
+csr-flush-all       flush the pipeline on every CSR write (original behaviour)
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
Result on the 2W core with the default memory system (100-cycle DRAM):
OpenSBI → Linux 6.6 → `/init` in user space → power-off through SBI SRST.
The kernel boot (`Linux version` → `Run /init`) takes 27.5 M cycles; the
whole run is 55.1 M cycles, of which 20.3 M are idle in WFI (mostly the
0.2 s sleep before power-off), so the busy IPC is 1.13 (39.2 M instructions).
Full log with UART cycle stamps, cache statistics and the top-down breakdown
in [docs/linux_boot.log](docs/linux_boot.log).  The console is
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
