# Configuration
A preset (`make sim CFG=1W|2W|4W|MIN|TINY`, `rtl/kz_pkg.sv`) sets every knob; each
knob can also be overridden on its own with `DEFS="-DKZ_<KNOB>=<value>"`.
A variant builds into `build/obj_<CFG>_<hash>` (`make simpath DEFS=...`
prints the path).  Correctness does not depend on the configuration: every
variant runs the same lock-step regression against Spike.

| Knob | Values | Meaning |
|---|---|---|
| `FETCH_BYTES` `DEC_W` `COMMIT_W` `INT_PORTS` | preset | widths |
| `NUM_PREG` `ROB_SIZE` `IQ_INT` `IQ_FP` `MEMQ_SIZE` `STQ_SIZE` `FQ_SIZE` | preset | structure sizes |
| `BP_DIR` | 0 TAGE-SC-L, 1 bimodal (1024 counters), 2 static (backward taken) | direction predictor; 1 and 2 remove TAGE-SC-L |
| `HAS_ITTAGE` | 0 / 1 | indirect target predictor (0: BTB target, else fall-through) |
| `RAS_N` | 0 or a power of two | return address stack (0: returns use the BTB) |
| `BTB_ENTRIES` | 0 or a power of two (≥ 4) | fetch BTB (0: none; fetch runs sequentially, decode / execute redirect) |
| `TAGE_NT` `TAGE_LOGT` `TAGE_LOGB` | 1-12, log2 sizes | tagged tables, entries per table, bimodal entries of TAGE-SC-L |
| `IC_SETS` `IC_WAYS` | 2-64 sets (VIPT: index inside the page), power-of-two ways | I$ geometry (64 B lines) |
| `DC_SETS` `DC_WAYS` | 2-64 sets, ≥ 2 ways (pseudo-LRU tree) | D$ geometry |
| `ITLB_N` `DTLB_N` | ≥ 1 | TLB entries |
| `IC_MSHR` `DC_MSHR` `L2_MSHR` | 1-16 (I$), 2-16 | outstanding misses (≤ 16: 4-bit request id) |
| `HAS_L2` `L2_SETS` `L2_WAYS` | 0 / 1, powers of two | L2 present (0: no L2 logic, L1s on DRAM) and its geometry |
| `NUM_HARTS` | 1..16 (tested: 1, 2, 4) | cores; more than one builds the coherent caches (coherent L2, MESI L1 D$), see [Multicore](multicore.md) |
| `HAS_IPF` `HAS_DPF` `DC_PF_ENT` | 0 / 1, entries | I$ prefetcher, D$ stride prefetcher and its table |
| `HAS_M` `HAS_A` `HAS_F` `HAS_D` `HAS_C` | 0 / 1 (D needs F) | ISA extensions: a disabled one is not built and its instructions trap as illegal; `misa` reports the implemented set |
| `HAS_ZBA` `HAS_ZBB` `HAS_ZBS` | 0 / 1 | bit-manipulation extensions (`misa.B` when all three are present) |
| `HAS_S` `HAS_U` | 0 / 1 (S needs U) | supervisor mode with Sv39, user mode; CSRs and `mstatus` fields follow |
| `PMP_N` | 0..16 (presets: 16, MIN 8, TINY 0) | PMP entries; 0: no PMP, its CSRs read as 0 |

## Small presets

| Preset | Content | CoreMark IPC (`rv64imc` build) |
|---|---|---|
| `MIN` | smallest Linux-capable core: 1W widths, RV64IMAC, M/S/U + Sv39, bimodal predictor, small RAS / BTB, 4 KiB I$ / D$, no L2, no prefetchers, no FPU | 0.85 |
| `TINY` | RV64IMC, M mode only, static prediction, ROB 16, 2 KiB I$ / D$ | 0.71 |

Both are lock-step clean on the ISA, bench and directed tests (tests that
use a missing extension trap identically on Kuzgun and Spike).  CoreMark for
cores without F/D is built with `CM_FLAGS=-DHAS_FLOAT=0
MARCH=rv64imc_zicsr_zifencei scripts/build_bench.sh ...`.  Linux on `MIN`
needs a kernel and user space built without FP.

Run time: `+bp-static` (`mem_cfg.bp_static`) predicts branches statically
and ignores the indirect predictor in any build.

Memory-hierarchy variants verified the same way (ISA / arch / bench /
directed / membench / fuzz in lock-step): 2W with 32 x 8-way L1s and a
128 x 4-way L2 with 4 MSHRs (CoreMark IPC 1.572); 2W with 16 x 1-way I$,
16 x 2-way D$, 2 / 4-entry TLBs, one I$ MSHR, two D$ MSHRs, no L2 and no
prefetchers (IPC 1.155); the same on 1W with no branch predictor at all
(IPC 0.612).

2W CoreMark with different predictor configurations (all identical to Spike
in lock-step):

| Configuration | IPC | cond. accuracy |
|---|---|---|
| default (TAGE-SC-L, ITTAGE, RAS 16, BTB 512) | 1.573 | 99.11 % |
| `TAGE_NT=4 TAGE_LOGT=9 HAS_ITTAGE=0 RAS_N=8 BTB_ENTRIES=64` | 1.397 | 98.29 % |
| `BP_DIR=1` (bimodal) | 1.368 | 92.80 % |
| `BP_DIR=2` (static) | 1.183 | 83.71 % |
| `BP_DIR=2 HAS_ITTAGE=0 RAS_N=0 BTB_ENTRIES=0` (no predictor at all) | 0.980 | 83.71 % |
