# Results

All numbers are measured in simulation (Verilator); nothing here comes from silicon or an FPGA yet.


## Correctness (all three configurations)
| Suite | Result |
|---|---|
| riscv-tests rv64ui/um/ua/uf/ud/uc/uzba/uzbb/uzbs/mi/si, physical + virtual (323 tests) | 318 commit-for-commit identical to Spike; 5 benign differences (`marchid`=0 vs Spike's 5; a spurious SC failure in Spike in `lrsc` p/v; `misa` is read-only, Spike lets `ma_fetch` clear C; no PMP, `pmpaddr` needs one) |
| riscv-arch-test 3.10.0, rv64i_m I/M/A/C/F/D/B/Zifencei/privilege (221 tests, `scripts/build_arch_tests.py`) | all 221 commit-for-commit identical to Spike, signatures included |
| riscv-tests benchmarks + CoreMark | all pass (CoreMark CRCs match the reference values; CoreMark's own "Errors detected" line only reflects its ≥10 s rule for official runs) |
| riscv-tests benchmarks + CoreMark (`rv64gc` and `rv64gc_zba_zbb_zbs` builds) and the memory microbenchmarks | all pass; commit logs identical to Spike from the first to the last instruction (run with `+cosim-counters`) |
| ISA tests with every optional feature switched off (`+no-l2 +no-nb +no-pf +no-inb +no-ldwake +bp-1rd`) | same result (measured on the earlier 302-test set) |
| OpenSBI 1.5.1 + Linux 6.6 (`CONFIG_RISCV_ISA_ZBB=y`) | boots to user space `/init`, powers off via SBI SRST; `/proc/cpuinfo` shows `zba_zbb_zbs` and the kernel's Zbb string routines run on the core |

`ma_data` (p/v) is not applicable (N/A): Kuzgun traps misaligned loads and
stores, which the spec allows (OpenSBI emulates them for Linux), and Spike
traps the same way; the test assumes hardware support. Tests that do not
apply are listed with the reason in `scripts/na_tests.txt`, and
`lockstep_all.sh` reports them as N/A instead of TESTFAIL.  `rv64mi-p-breakpoint` is not built (debug triggers).

## Verification campaigns (2W)
Everything is checked commit-for-commit against Spike; timing knobs do not
change the architectural result, so any difference is a bug.

| Campaign | Runs | Result |
|---|---|---|
| `scripts/stress.sh`: per seed a random test (ISA / bench / membench) and a random memory system (`+mem-lat` 1..300, `+mem-ii` 1..16, `+mem-jitter` 0..200, `+mem-stall` 0..110/128, chicken bits, `+pf-dist`) | 300 | 300 identical |
| same with arch-test added and the X-randomised build (`make xrand`, state not set by reset differs per seed) | 400 | 400 identical |
| `make xrand`, CoreMark with several X seeds | | found the ITTAGE init sweep not running under reset (fixed): cycle counts now independent of the seed |
| `scripts/riscv_dv.py`: riscv-dv (pygen) random programs, M mode | 200 | 198 identical in the offline diff (2: riscv-dv writes `misa`, Spike drops B, Kuzgun's `misa` is read-only); 200 clean in lock-step |
| Lock-step co-simulation (`+cosim`, `scripts/lockstep_all.sh`): ISA / arch-test / bench / riscv-dv | 754 | no mismatch (`pmpaddr` fails on both: no PMP yet; `ma_data` p/v N/A) |
| Lock-step Linux boot (OpenSBI + Linux 6.6 to `/init` and power-off), default memory system | 1 | 39.26 M instructions, 15 726 traps (86 interrupts), 6.43 M stores identical to Spike, instruction by instruction |
| Lock-step Linux boot under random memory systems (`+mem-lat` / `+mem-ii` / jitter / stalls / `+no-l2` / `+bp-1rd`) | 4 | found an AMO applied twice when an interrupt arrived between its memory update and its commit (fixed); after the fix all 4 identical (88-104 interrupts each) |
| `scripts/fuzz.sh` + `fuzz_gen.py`: random programs (M / S / U, Sv39, timer interrupts every 1-20 ticks, aliasing loads / stores / AMO / LR-SC, FP, M, B, branches, loops, indirect jumps, CSRs, fences, traps) under random memory systems, in lock-step | 2000 | first 1000: 970 identical, 30 were generator bugs (fixed, those seeds then pass); second 1000: all identical (11.3 M instructions, 318 k traps, 159 k interrupts; 221 M / 99 M+VM / 325 S / 355 U programs) |
| Assertions (`KZ_ASSERT`, on in `make sim`): free-list conservation and committed-RAT uniqueness, no duplicate D$ / L2 MSHR line, fills only to waiting MSHRs, STQ counts, ROB count, no memory write while a completed AMO / IO op waits | all of the above + 300 fuzz seeds + a stressed lock-step Linux boot | none fired |
| `sw/directed/amo_irq.S` (AMO loop under a timer interrupt every mtime tick) | | fails on the unfixed core in every configuration, passes after the fix; 3 336 interrupts identical to Spike in lock-step |

**Lock-step co-simulation** (`tb/cosim_spike.cc`, `+cosim`): Spike is linked
into the testbench and replays every commit and trap of Kuzgun on its own
copy of memory, comparing pc, privilege, retire vs. trap, the register write
and trap cause / epc / tval on the spot; every write reaching the D$ / IO
port (STQ drain, AMO / SC) is matched against Spike's stores in order
(page offset, byte lanes, data).  Kuzgun's values are taken for
MMIO loads and for reads of counters, `mip` / `sip`, PMP registers and
`marchid` / `mimpid`; Spike never takes an interrupt by itself, it gets the
one Kuzgun takes and must take the same trap.  Legal implementation
differences are handled explicitly: `misa` writes are undone on Spike, Spike
keeps one open PMP entry, accesses to the debug-trigger CSRs Kuzgun lacks
trap on Spike too, `medeleg[0]` may differ.  Unlike the offline log diff
this covers interrupts and device input, so the whole Linux boot is checked.

pygen limits what riscv-dv can generate here: no directed instruction
streams, no sub programs, M-mode boot only (each of these hangs or fails in
the Python generator), ~2000 instructions per program.

## Performance (IPC, default memory system: 100-cycle DRAM, L2, non-blocking I$ and D$, prefetchers)

![IPC per benchmark for 1W, 2W and 4W](img/ipc.svg)

| Benchmark | 1W | 2W | 4W |
|---|---|---|---|
| CoreMark   | 0.94 | 1.57 | 2.01 |
| Dhrystone  | 0.95 | 1.65 | 1.75 |
| multiply   | 0.94 | 1.77 | 2.54 |
| qsort      | 0.78 | 1.19 | 1.42 |
| spmv       | 0.68 | 0.91 | 0.95 |
| median     | 0.64 | 0.85 | 0.92 |

2W CoreMark ≈ 3.86 CoreMark/MHz with `rv64gc`, **≈ 4.17 CoreMark/MHz with
`rv64gcb`** (cycle count from `rdcycle`, 3 iterations).  The gain over the
previous version of this table (1.46 on 2W CoreMark) is the early load
wakeup; the SRAM conversion itself is IPC-neutral (see *SRAM arrays*).

## SRAM arrays
Every cache and predictor array is a synchronous SRAM (read data the cycle
after the address) behind three generic wrappers in `rtl/kz_sram.sv`
(`kz_sram_sp` 1RW, `kz_sram_dp` 1R1W, `kz_sram_2r1w` = two 1R1W copies), so
targeting FPGA block RAM or ASIC macros only means replacing those modules.
Valid / dirty / replacement bits and anything needing a flash clear stay in
flops next to the arrays.  How the pipelines were arranged around them:

* **I$ + BTB**: read with the *next* fetch pc (the redirect / next-block /
  BTB-target mux), so a taken branch still costs no bubble; one data bank per
  fetch block; returning lines wait in a one-line fill buffer (which fetch
  also reads) until the array port is free.  The BTB hit/way travels with the
  instruction, so BTB training needs no read.
* **D$**: 1RW tags (+ a tag copy for store checks / prefetch), eight dword
  banks; the load reads the array from the virtual index in R, compares and
  forwards in A, **wakes its consumers in A** and writes back in M; stores
  co-issue with a read of another bank using a small way cache.
* **L2**: serial tag-then-data pipeline (P0 accept + tag read, P1 decide,
  P2 data access).
* **TAGE-SC-L / ITTAGE**: decode names the next branch one cycle ahead (from
  the fetch queue and the entries entering it) and the arrays are read with
  the next cycle's speculative history; commit re-reads through a second read
  port and updates one cycle later.  Arrays are initialised while reset is
  held.

Cost of the conversion (2W, IPC or kernel cycles; "D$ only" is the previous
commit, where only the D$ was on SRAMs):

| | D$ only | all arrays on SRAM | + single predictor read port (`+bp-1rd`) |
|---|---|---|---|
| CoreMark | 1.572 | 1.573 | 1.555 |
| Dhrystone | 1.654 | 1.653 | 1.547 |
| qsort | 1.192 | 1.191 | 1.188 |
| median | 0.852 | 0.846 | 0.836 |
| spmv | 0.910 | 0.910 | 0.910 |
| memcpy / rsort | 1.496 / 1.069 | 1.497 / 1.069 | – / 1.067 |
| sequential sum 2 MiB (kernel) | 921.6 K | 934.9 K* | |
| pointer chase 2 MiB (kernel) | 3.637 M | 3.670 M | |
| Linux kernel boot | 27.24 M | 27.35 M | |
| 5000 × `getppid()` | 1.125 M | 1.126 M | |

\* DRAM-bound kernels lose 1–1.5 %: a line from DRAM now goes through the L2
pipeline (tag read, decision) before its MSHR answers, one cycle more than
the flop L2.  With a single predictor read port, branch-dense loops need
close to two reads per cycle (prediction + commit-time re-read) and stall
decode (Dhrystone −6.4 %), which is why the predictor arrays have two read
ports.  Pipeline branch accuracy is unchanged (CoreMark 99.110 % vs
99.089 % with flop tables).

## Memory hierarchy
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
  | + next-line I-prefetch | 27.46 M | 1.171 M |
  | (then: selective CSR flush, SRAM D$, early load wakeup) | 27.24 M | 1.125 M |
  | all arrays on SRAM (**current default**) | **27.35 M** | **1.126 M** |
  | flush on every CSR write (`+csr-flush-all`, flop arrays) | 27.71 M | 1.419 M |

  The kernel boot is **1.90× faster** than with the original memory system.
  Non-blocking I$ + next-line prefetch gain 2.0 %; most of that is the
  prefetcher, the rest is starting the correct-path miss while a wrong-path
  fill is still in flight.
* A **fetch-directed I-prefetcher** (a run-ahead pointer following the
  BTB-predicted path up to 512 B ahead of fetch) was tried: it cut Linux I$
  misses by a quarter but the kernel boot time by only 0.4 % while adding
  5 % DRAM reads (the remaining fetch stalls mostly overlap backend stalls or
  happen on wrong paths).  It needed a second BTB and ITLB read port, so it
  was removed when the BTB moved to SRAM.
* `scripts/memsweep.sh` reproduces these tables; every run prints I$/D$/L2/
  DRAM/prefetch statistics.

## Where the cycles go (top-down commit-slot accounting)
Every cycle the simulator charges the `COMMIT_W` commit slots either to a
retiring instruction or to the reason the oldest non-retiring slot is stuck
(bad speculation after a flush, frontend, memory, execution latency,
serialising op, ...).  Idle cycles (WFI waiting for an interrupt) are
reported separately.  2W, default configuration, % of commit slots:

| Workload | Retire | Bad spec. | Frontend | Memory: D$ miss | Memory: load-to-use | Core: ALU/branch latency | Core: other |
|---|---|---|---|---|---|---|---|
| CoreMark  | 78.7 | 0.9  | 0.1 | 0.2  | 9.9  | 7.6  | 2.5 (1-branch/cycle rule 1.5) |
| Dhrystone | 82.7 | 0.7  | 0.3 | 0.5  | 12.0 | 1.8  | 2.0 (div 1.6) |
| memcpy    | 74.9 | 0.6  | 0.2 | 0.7  | 22.6 | 0.2  | 0.8 (div 0.8) |
| qsort     | 59.6 | 15.0 | 0.1 | 0.6  | 8.6  | 13.6 | 2.5 (in-order memQ 1.8) |
| median    | 42.3 | 15.5 | 2.5 | 4.0  | 13.1 | 13.8 | 8.8 (div 6.7) |
| spmv      | 45.5 | 4.6  | 0.4 | 25.7 | 4.9  | 3.1  | 15.5 (FPU 13.4) |
| Linux boot (busy cycles) | 57.1 | 2.2 | 1.2 | 6.5 | 21.7 | 5.4 | 5.9 (div 3.0) |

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
* **Loads wake their consumers early.**  Load-to-use was the largest item
  (a dependent op issued 4 cycles after the load).  The D$ read now starts
  in the operand-read stage from the virtual index and a load that has its
  data in the A stage wakes its consumers there, with the M-stage writeback
  guaranteed, so a dependent op issues 3 cycles after the load and nothing
  is ever replayed.  CoreMark 1.457 → 1.573 IPC (`+no-ldwake` switches it
  off); load-to-use is still the largest non-retire item.

## B extension speed-up (2W, same sources, `-march=rv64gc` → `rv64gc_zba_zbb_zbs`)
| Benchmark | Instructions | Cycles | Speed-up |
|---|---|---|---|
| CoreMark | 1 258 171 → 1 138 326 | 861 250 → 801 293 | **1.075** |
| rsort    | 365 780 → 316 602 | 363 214 → 343 298 | 1.058 |
| spmv     | 73 626 → 63 170 | 84 306 → 79 853 | 1.056 |
| median   | 11 544 → 11 520 | 13 500 → 13 281 | 1.016 |
| dhrystone, memcpy, multiply, qsort, towers | ≤ 0.4 % fewer | – | 1.000–1.002 |
| vvadd    | 7 377 → 7 359 | 8 105 → 8 219 | 0.986 (code layout) |

## Branch prediction accuracy vs. the reference
Conditional-branch accuracy on identical branch traces.  *Reference* is
André Seznec's CBP-2016 64 KB TAGE-SC-L (as distributed with CBP-2025),
run with immediate update.  *RTL ideal* is `kz_tage_sc_l.sv` in the same
immediate-update setting (`make bp`), *Pipeline* is the full 2W core.

| Workload | Reference | RTL ideal | Pipeline (2W) |
|---|---|---|---|
| CoreMark (189K br.) | 99.063 % | **99.107 %** | 99.110 % |
| Dhrystone | 99.865 % | 99.865 % | 99.856 % |
| median    | 89.015 % | 89.205 % | 88.88 % |
| spmv      | 85.091 % | 85.394 % | 85.49 % |
| qsort (random data) | 84.126 % | 84.079 % | 84.04 % |
| Linux boot (4.1M br.) | – | – | 99.28 % |

Returns (RAS, 16 entries) and the other indirect jumps (ITTAGE, BTB
fallback), 2W pipeline:

| Workload | Returns | Return accuracy | Other indirect | Accuracy |
|---|---|---|---|---|
| CoreMark | 4 540 | 99.98 % | 18 920 | 99.35 % |
| Dhrystone | 5 163 | 99.98 % | 5 172 | 98.47 % |
| Linux boot | 525 595 | 98.01 % | 297 282 | 97.47 % |

On the Linux boot returns are harder, most likely because traps and context
switches break the call / return pairing the RAS relies on (not measured
separately); the benchmarks miss only about one return each.
