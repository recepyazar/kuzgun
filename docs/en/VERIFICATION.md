# Kuzgun verification

How the core is checked, what each method found, and what is not covered
yet.  Commands are in the README (*Verification*); this file records the
reasoning and the coverage gaps.

## Methods

| Method | Tool | Checks |
|---|---|---|
| Directed ISA tests | riscv-tests (323, `scripts/build_isa_tests.sh`) | per-instruction behaviour, traps, CSRs, Sv39 |
| Architectural compliance | riscv-arch-test 3.10.0 (221, `scripts/build_arch_tests.py`) | ISA corner values; signature read back through the core |
| Random programs | riscv-dv pygen (`scripts/riscv_dv.py`) | random M-mode instruction mixes, illegal instructions, FP, AMO |
| Offline co-simulation | `scripts/cosim_all.sh` + `cosim_diff.py` | commit log vs. Spike after the run |
| Lock-step co-simulation | `+cosim` (`tb/cosim_spike.cc`) | every commit, trap and store vs. Spike as it happens; handles interrupts and devices, so Linux is checked |
| Timing stress | `+mem-lat/+mem-ii/+mem-jitter/+mem-stall`, chicken bits (`scripts/stress.sh`) | the same programs under many memory systems; any architectural difference is a bug |
| Reset / init state | `make xrand` (X randomised per seed) | arrays or flops read before they are written |
| Coverage | `make cov` + `scripts/coverage.sh` | RTL lines / toggles never exercised |
| System | OpenSBI + Linux boot (also in lock-step, also under stress) | everything together |
| Fuzzing | `scripts/fuzz.sh` + `fuzz_gen.py`, in lock-step | long random programs in M/S/U with Sv39 and frequent timer interrupts, aliasing memory ops, AMO, LR/SC, FP, traps, under random memory systems |
| Assertions | `KZ_ASSERT` (default build, ~11 % simulation time) | internal invariants: free list / RAT, MSHR uniqueness, queue bounds, locked-op ordering |
| Formal | SymbiYosys + z3 / abc (`formal/iq/iq.sby`) | issue queue: no entry issued on two ports, issued entries valid / ready / allowed, entries conserved, oldest-first select; proven unbounded (k-induction) for N=4, 2 ports; a mutation (select mask removed) fails at step 2. The real sizes (N=16 / 32) do not close: the model keeps the whole uop per entry (~90 k flops); z3 and abc pdr ran out of time (the select logic is the same loops for any N) |

Lock-step co-simulation takes Kuzgun's value for MMIO loads and for reads of
counters, `mip`/`sip`, PMP registers and `marchid`/`mimpid`; interrupts are
given to Spike only when Kuzgun takes them.  Legal implementation
differences: `misa` read-only (Spike's writes undone), no debug triggers
(accesses trap on both), `medeleg[0]`.  With `PMP_N = 0` Spike keeps one open
PMP entry and the PMP registers take Kuzgun's value; with PMP (the presets)
Spike has the same number of entries and they are compared.

## Bugs found

| Bug | Found by | Fix |
|---|---|---|
| ITTAGE init sweep never ran under reset (tables uninitialised in silicon) | `make xrand`: CoreMark cycles depended on the X seed | 3ede9b2 |
| AMO / IO op at the ROB head interruptible between completion and commit: executed twice | lock-step Linux boot under `+mem-lat=300 +mem-ii=16 +bp-1rd` | eb92c3d, test `sw/directed/amo_irq.S` |
| 22 `-v-` ISA tests failed on Spike and Kuzgun alike (lld placed kernel `.sbss` in the test data page) and checked nothing past that point; 21 rv64mi/si tests never built (LLVM weak/global) | reading the co-sim output (`spike-fail`) | de956c1 |

Lock-step results (2W): ISA 320 (+3 failing by design), arch-test 221,
bench 10, riscv-dv 200, directed 3, 2000 fuzz programs (after two generator
fixes), Linux boot with the default and four stressed memory systems.
1W and 4W: ISA, arch-test, bench and the AMO test.  Legal differences found
while bringing up the lock-step model and handled there: SC after a trap /
xRET (Kuzgun drops the reservation), PTE reads from unmapped memory (access
fault), self-modifying code without fence.i (both behaviours legal; the
generators avoid it).

## Coverage gaps (line coverage over ISA + arch-test + bench + membench)

Paths no test reached (2W, measured 2026-11-15):

* interrupts: machine / supervisor software (MSIP, SSIP) and external
  interrupts, their priority order (`kz_csr`)
* WFI in S/U mode with `mstatus.TW` set (illegal instruction) (`kz_core`)
* page-table walk: PTE address outside DRAM (access fault), misaligned
  superpage / reserved bits (page fault) (`kz_ptw`); 1 GiB pages in the TLB
  (`kz_tlb`)
* instruction page faults: U fetching from an S page and the reverse,
  invalid virtual address (`kz_frontend`)
* load permission with `mstatus.MXR` (`kz_lsu`)
* L2 victim writeback of dirty lines (`kz_l2`); the Linux boot does write
  back, but it is not in the coverage run

pygen (riscv-dv's Python generator) cannot produce S/U-mode, page-table or
interrupt programs (they hang), so these need directed tests.  Directed
tests written for them (`sw/directed`, run under `+cosim`):

* `vm_faults.S`: 1 GiB page, misaligned superpage, PTE outside memory,
  execute-only page with and without MXR, reserved PTE bits, S fetching from
  a U page and U fetching from an S page; 18 traps identical to Spike
* `irq_wfi.S`: MSIP, MSIP + MTIP priority, SSIP delegated to S, WFI with TW
  in S and WFI in U; 16 traps (11 interrupts) identical to Spike
* `amo_irq.S`: AMOs under a timer interrupt every mtime tick (the bug above)

Observation (not a bug): after M mode clears `msip` through the CLINT and
executes `mret`, the same MSIP is taken again a few times until the store
reaches the CLINT (posted IO store), which the specification allows.

## Continuous integration

GitHub Actions runs the same scripts (`scripts/ci/`); every job also runs
locally with `scripts/ci/run.sh <job>`.

* **Every push / pull request** (`.github/workflows/ci.yml`, ~1 h): 2W
  model, lock-step ISA (no TESTFAIL allowed;
  `ma_data` p/v are N/A), directed tests, bench and 30 fuzz seeds.
* **Every night** (`.github/workflows/nightly.yml`, 00:00 Türkiye): about
  30 jobs of up to 6 h each, with seeds derived from the date so every
  night tests new programs:
  * lock-step ISA + arch-test + bench + directed on 1W, 2W and 4W;
    membench on 2W
  * 6 fuzz and 3 memory-system stress shards of 5 h each, 1 X-randomised
    stress shard
  * the configuration matrix (`scripts/cfg/phase2.lst` + `phase3.lst`),
    one configuration per job; besides the default ISA tests (built for
    rv64gc + Zba/Zbb/Zbs) it runs them built for rv64imac (`build/isa_imac`,
    physical-memory tests only), so configurations without F / D / B are
    checked on code they can execute
  * Linux built from source (Linux 6.6 + OpenSBI 1.5.1, cached), its boot,
    the user-space tests and the busybox self-test
    (`sw/linux/bb_selftest.sh`), all in lock-step
* **Failures** open an issue labelled `nightly` (or add a comment to the
  open one) with the failing checks, the seeds and how to reproduce them;
  logs and failing programs stay in the run's artifacts for 14 days.

Pinned sources: `scripts/ci/fetch_sources.sh` (riscv-tests, riscv-arch-test
3.10.0, CoreMark, Linux, OpenSBI), `scripts/setup_tools.sh` (Verilator,
Spike).  CI builds the C++ model with `HOST_MARCH=x86-64-v2` instead of
`-march=native`.

## Commands
```sh
scripts/stress.sh build/obj_2W/Vkz_soc 300 1          # random config stress -> build/stress/
make xrand && XRAND=1 scripts/stress.sh build/xr_2W/Vkz_soc 300 1
python3 scripts/build_arch_tests.py <riscv-arch-test 3.x> build/arch
tools/install/venv/bin/python3 scripts/riscv_dv.py <riscv-dv> build/dv 100 1   # needs pyvsc
make cov && scripts/coverage.sh build/cov_2W/Vkz_soc build/cov build/isa build/arch/elf
scripts/lockstep_all.sh build/obj_2W/Vkz_soc build/isa  # lock-step co-sim per test
scripts/fuzz.sh build/obj_2W/Vkz_soc 100 1             # lock-step fuzzing -> build/fuzz/
scripts/build_utest.sh build/utest   # Linux user-space tests as an initrd
build/obj_2W/Vkz_soc +elf=<fw_payload.elf> +dtb=build/utest/utest.dtb +load=build/utest/utest.cpio@0x8f000000 +cosim
(cd formal/iq && PATH=$PWD/../../tools/install/bin:$PWD/../../tools/install/venv/bin:$PATH sby -f iq.sby prove)
build/obj_2W/Vkz_soc +elf=<fw_payload.elf> +dtb=sw/linux/kuzgun.dtb +max-cycles=200000000 +cosim
```
