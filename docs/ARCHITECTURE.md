# Kuzgun microarchitecture

Kuzgun is a superscalar out-of-order RV64GCB core (RV64IMAFDC + Zicsr +
Zifencei + B = Zba/Zbb/Zbs, M/S/U privilege, Sv39) written in synthesizable SystemVerilog and
verified against Spike.  Widths and structure sizes are parameters
(`rtl/kz_pkg.sv`, presets 1W / 2W / 4W).  Every cache and predictor array
is a synchronous SRAM behind a generic wrapper (`rtl/kz_sram.sv`, see
*SRAM arrays*).

## Configuration
A preset (`make sim CFG=1W|2W|4W`, `rtl/kz_pkg.sv`) sets every knob; each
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
| `HAS_IPF` `HAS_DPF` `DC_PF_ENT` | 0 / 1, entries | I$ prefetcher, D$ stride prefetcher and its table |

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

## Pipeline overview

(Block diagram and per-cycle stage chart: [PIPELINE.md](PIPELINE.md).)

```
 F  fetch      I$ / BTB SRAMs read with the next fetch pc; this cycle: ITLB,
               tag compare, RVC pre-decode of one aligned FETCH_BYTES block
               -> fetch queue; the BTB word picks the next fetch pc
 D  decode     RVC expansion, RV64GCB decode, TAGE-SC-L / ITTAGE / RAS
               (authoritative prediction from array words read one cycle
               earlier; redirects fetch on disagreement)
 N  rename     speculative RAT + retirement RAT, freelist FIFO, busy table
    dispatch   ROB, int IQ, FP IQ, in-order memory queue
 I  issue      oldest-first select; early tag broadcast for 1-cycle ops
 R  regread    unified PRF read + full bypass from all writeback buses
 X  execute    ALU (every int port), BRU (port 0), MUL (3 stages), DIV (iterative),
               LSU (A: AGU/DTLB/checks, M: D$ / forwarding / IO / AMO), FPU (fpnew)
 W  writeback  one bus per functional unit -> PRF, wakeup, ROB completion
 C  commit     up to COMMIT_W per cycle; CSR / fences / xRET / traps at head
```

### Configuration presets

| Parameter      | 1W | 2W (default) | 4W  |
|----------------|----|--------------|-----|
| FETCH_BYTES    | 8  | 8            | 16  |
| DEC_W          | 1  | 2            | 4   |
| COMMIT_W       | 1  | 2            | 4   |
| INT_PORTS      | 1  | 2            | 3   |
| NUM_PREG       | 96 | 128          | 192 |
| ROB_SIZE       | 32 | 64           | 128 |
| IQ_INT / IQ_FP | 8 / 8 | 16 / 12   | 32 / 16 |
| MEMQ / STQ     | 8 / 8 | 16 / 16   | 32 / 32 |
| FQ_SIZE        | 8  | 16           | 32  |

Select with `make sim CFG=1W|2W|4W`.

## Key design decisions

### Unified physical register file
Integer and FP architectural registers are renamed into one 64-bit PRF
(`x0` is hard-wired to physical register 0).  One tag space means a single
wakeup/bypass network serves integer, memory and FP pipelines, including the
mixed int/FP instructions (`fcvt`, `fmv`, `fcmp`, FP loads/stores).

### Recovery at commit, early frontend redirect
Branches are resolved on port 0.  A mispredicted branch immediately
redirects the frontend (the oldest such branch wins); decode stalls until the
branch reaches the ROB head, where the backend is flushed and the rename map
is restored from the retirement RAT (freelist head rewinds to the committed
head).  This removes rename checkpoints entirely, at the cost of waiting for
the branch to retire before younger correct-path instructions are renamed.

### Wakeup and bypass
Single-cycle ops (ALU/BRU) broadcast their destination tag in the issue
cycle, so a dependent op issues the next cycle and picks the value from the
X-stage bus in its R stage.  The multiplier broadcasts two cycles before its
result.  A load wakes its consumers from the LSU A stage once it has its
data there (see *Memory*): the M stage is then guaranteed to write it back in
the next cycle, so the wakeup is early but never speculative.  Loads that
miss, and the other variable-latency units (divider, FPU, CSR reads),
broadcast when they write the PRF.  No replay mechanism exists or is needed.

### Memory
* In-order memory queue: loads never bypass older stores with unknown
  addresses, so no memory-order violation detection is required.
* Store queue with byte-granular store-to-load forwarding (youngest writer
  per byte, merged with D$ data).
* IO (uncached) loads, LR/SC and AMOs execute non-speculatively at the ROB
  head with all older stores drained; interrupts are held off while such an
  operation is in flight.
* Load pipeline R -> A -> M: the D$ array read starts in R from the virtual
  index (bits [11:3] are inside the 4 KiB page); in A the response is
  compared with the translated address and merged with store-queue
  forwarding; a load that has its data wakes its consumers in A and writes
  back in M (load-to-use: a consumer issues 3 cycles after the load).  A load
  whose R-stage read lost arbitration re-reads the array in A or M.
* Non-blocking D$ (see *Memory hierarchy*); the shared Sv39 page-table
  walker reads through the D$ (coherent with dirty PTE writes).  A/D bits
  follow Svade (page fault when A=0 or D=0 on store).
* `fence.i` writes back the D$ and invalidates the I$.

## Memory hierarchy

```
  I$ 16 KiB 4-way, 8 fills in flight          D$ 16 KiB 4-way, 16 MSHRs
     + next-line prefetcher \                          /    + stride prefetcher
                      \---- arbiter (round robin) ----/
                                     |
                     L2 256 KiB 8-way, 16 MSHRs, 10-cycle hit
                                     |
                DRAM model: +mem-lat (default 100) cycles, 64 B / +mem-ii (4) cycles
```

**Line port** (`line_req_t` / `line_rsp_t`): a request is accepted when
`gnt` is high; reads return one response tagged with the request id, writes
are posted.  Every level applies requests in acceptance order, which is what
keeps a dirty-victim writeback ahead of a later read of the same line.

**I$** (`kz_frontend.sv`): 16 KiB 4-way, virtually indexed / physically
tagged (the index is inside the page).  The tag SRAM and the data banks (one
bank per fetch block of a line, all four ways side by side) are read with
the *next* fetch pc, i.e. the output of the redirect / next-block /
BTB-target multiplexer, so the words for the block at `fpc` are there at the
start of the cycle that fetches it and a taken branch costs no bubble.  The
tag compare against the ITLB's physical address, the way select and RVC
pre-decode happen in the fetch cycle.  Valid bits are flops, sampled with
the read.  Fetch is in order, so a missing line always stalls fetch; what the
I$ does in the background is what matters.  Up to eight line fills can be in
flight: a fill started on a wrong path keeps going and installs its line, but
it no longer holds up the miss of the correct path.  A returning line is
forwarded to fetch in the cycle it arrives and then sits in a one-line fill
buffer, which fetch also reads; the buffer is written to the arrays (tag +
all banks, one cycle) in a cycle where fetch is stalled anyway, or when the
next line arrives (then fetch may lose that cycle's read: *fetch cycles lost
to fill writes* in the statistics: 0.04 % of the cycles on Dhrystone, 0.5 % of the busy cycles of the Linux boot).  A tagged
next-line prefetcher asks for the next two lines of the page on every demand
miss, and for the line two ahead on the first fetch from a prefetched line;
its presence check reads a second copy of the tags, so it never takes the
array port from fetch.  Prefetches leave one fill slot free for demand
misses.  `fence.i` invalidates the array and marks fills in flight so they
are not installed.

(An earlier fetch-directed prefetcher needed a second BTB and ITLB read port
and gained only 0.4 % on the Linux boot; it was removed with the SRAM
conversion.)

**D$** (`kz_dcache.sv`): 16 KiB 4-way, 64 B lines, write-back and
write-allocate, tree-PLRU, VIPT-safe index.  Single-port SRAMs: the tags
(plus a second tag copy for store tag checks and prefetch presence checks)
and eight data banks, one per dword of the line, all ways side by side.  One
array operation per cycle, in fixed priority: line install, fence.i
writeback read, page-walker read, load re-read, a store that has waited too
long, the R-stage load read, a store write.  A store write also goes
alongside any read that uses a different bank: its way comes from a 2-entry
way cache filled by hits, so it needs no tag read.  A miss allocates an MSHR,
or matches the MSHR already fetching the line (secondary miss).  The line
returns into the MSHR buffer, is broadcast on the fill bus and installed one
line per cycle; the victim is chosen at install time and a dirty victim is
read out first (one extra cycle) into a 2-entry writeback buffer that has
priority over new reads.  A load also hits a line that sits in a filled MSHR
or arrives on the fill bus in that cycle.

**Non-blocking loads** (`kz_lsu.sv`): a plain cacheable load that misses
leaves the M stage and parks in the load miss queue (LMQ, MEMQ/2 entries)
with the MSHR id and its store-forwarding snapshot.  Loads behind it keep
executing (hit-under-miss, miss-under-miss).  A parked load takes its dword
from the fill bus, merges the snapshot on top (the snapshot holds every older
store still in the STQ; older stores that already drained are in the line)
and writes back on the memory writeback port, which has priority over the M
stage.  Parked loads have already passed translation and permission checks,
so they cannot fault; a pipeline flush simply drops them while their MSHRs
finish.  LR/SC/AMO and IO accesses still execute at the ROB head and never
park.

**Prefetcher** (`kz_dpf.sv`): a 16-entry PC-indexed stride table trained with
every load/store address leaving the A stage.  After the stride is confirmed
twice, each access advances a per-stream prefetch pointer while it is less
than `+pf-dist` steps (default 8; a step is a line for sub-line strides,
otherwise the stride) ahead of the access.  Prefetches stay inside the 4 KiB
page, never use the last two free MSHRs, and are dropped when the line is
present or already being fetched.

**L2** (`kz_l2.sv`): unified, non-inclusive, write-back, tree-PLRU,
16 MSHRs with request merging.  Single-port tag and data SRAMs accessed
serially, like most L2s: requests and the installation of lines back from
DRAM go in order through P0 (accept, tag read), P1 (compare; hit, merge,
miss or victim decision; tag write; MSHR allocation; DRAM FIFO push) and P2
(one data access: read a hit or a victim, or write a line; a dirty victim
takes a read and then a write).  A P1 tag write takes the tag port, so no
request enters in that cycle.  L1 writebacks are full lines, so a write miss
allocates without fetching.  Hits return 10 cycles after acceptance (the
pipeline is shorter than that); misses reach DRAM 4 cycles after acceptance
through an in-order request FIFO that also carries the writebacks, whose
slot is reserved in P1 and filled when the victim has been read, so a victim
always reaches DRAM before a later read of its line.  A filled MSHR answers
from its buffer as soon as its install has passed P1.  If a line was
allocated by an L1 writeback while its read miss was outstanding, the newer
array copy wins.

**Run-time knobs** (simulator plusargs, like chicken bits in a real core):
`+mem-lat=N`, `+mem-ii=N`, `+no-l2` (L1s talk to DRAM directly), `+no-nb`
(blocking loads), `+no-pf`, `+pf-dist=N`, `+no-inb` (blocking I$: one fill
at a time, no I-prefetch), `+no-ipf` (no I-prefetch), `+no-ldwake` (wake
load consumers at writeback only), `+bp-1rd` (predictor arrays with a single
read port, see below).  The testbench prints cache,
MSHR, LMQ, L2, DRAM and prefetch statistics at the end of every run.

### Privilege
M/S/U, `medeleg`/`mideleg`, vectored/direct `xtvec`, `mstatus` (MPRV, SUM,
MXR, TVM, TW, TSR, FS), counters (`cycle`, `time` from CLINT `mtime`,
`instret`), no PMP entries (reads as zero).

CSR instructions execute at the ROB head.  A CSR write flushes the younger
instructions only if it can change how they behave: `satp`, `frm`/`fcsr`, and
`mstatus`/`sstatus` writes that change VS, MPP, FS, XS, MPRV, SUM, MXR, TVM,
TW, TSR, UXL/SXL or SBE/MBE.  Interrupt enables, scratch/epc/cause/tval/tvec,
delegation, counters and `fflags` take effect at commit and do not flush;
unknown CSRs flush.  (`+csr-flush-all` flushes on every write.)

WFI waits at the ROB head until an interrupt is pending in `mip & mie`
(independent of the global enables) or 64 K cycles pass; a pending interrupt
is taken after the WFI retires, so `xepc` points past it.

## Branch prediction

Two levels:

1. **Fetch (BTB)**: 512 entries, 2-way, indexed by the aligned fetch block.
   Each way holds one branch (halfword slot), so two branches of a block
   coexist; the earliest predicted-taken slot at or after the fetch offset
   steers the next fetch address in the same cycle (zero bubbles).  Tag,
   slot and target are in a 1R1W SRAM read with the next fetch pc (like the
   I$); valid bits, 2-bit counters, the conditional flag and LRU are flops.
   The fetch-time hit and way travel with the instruction (fetch queue ->
   uop), so training writes the SRAM only to allocate or to change a
   target, and never needs a second read port.
2. **Decode (authoritative)**: at most one control-flow instruction per
   cycle uses the predictor port.
   * **TAGE-SC-L** (`rtl/kz_tage_sc_l.sv`), after Seznec's CBP-2016
     predictor: bimodal (8K) + 12 tagged tables of 2K entries, history
     lengths 6 .. 2000 bits; 2 history bits per branch (3 for indirect
     jumps) mixing direction and PC bits, 27-bit path history; 1-bit useful
     counters with TICK-driven reset; allocation of up to two entries above
     the provider, replacing only weak entries (OPTREMP);
     use-alt-on-newly-allocated table.  Statistical corrector: 3 bias
     tables, global (backward-taken) / path / local GEHL components,
     per-PC adaptive threshold, FirstH/SecondH chooser.  Loop predictor:
     32 entries, speculative iteration counters.
   * **ITTAGE** (`rtl/kz_ittage.sv`): 4 tagged tables with target-path
     history for indirect jumps and indirect calls; falls back to the BTB.
   * **RAS**: 16 entries for returns.

   If the decode prediction differs from the path the BTB steered, the
   fetch queue is flushed and fetch restarts at the decode target.

### Checkpoint-free predictor state
Each predictor keeps a *speculative* and a *committed* copy of all histories
(global/path/local history, folded histories, SC histories, loop iteration
counters, RAS).  Decode advances the speculative copy with predicted
outcomes; commit advances the committed copy with actual outcomes; any flush
copies committed -> speculative one cycle later.  Training re-reads the
tables at commit using the committed history, which is exactly the history
the branch saw at prediction time.

### Predictor arrays
The TAGE tagged tables (`{tag, ctr}`), the bimodal table (four counters per
word), the nine SC GEHL tables and the ITTAGE tables (`{tag, target, ctr}`)
are SRAMs with two read ports and one write port (`kz_sram_2r1w`, two 1R1W
copies sharing the write).  The TAGE useful bits are one 1R1W array per
table, read only for updates (see *Update*).  The small SC bias / threshold
tables, the loop predictor and the histories stay in flops.  The arrays are initialised one row per cycle while reset is
held (the testbench holds reset for 4096 cycles).

* **Prediction (port A).**  Decode names, one cycle ahead, the control-flow
  instruction it expects to look up next: the first branch / jump in the
  group that follows the slots it takes now, looking into the fetch queue
  and at the entries entering it in this cycle (a small raw-bit check; the
  full decode happens a cycle later).  The arrays are read with that pc and
  the speculative history *of the next cycle* (the one after this cycle's
  update) and the words are held until decode uses them.  The global GEHL
  table keeps the two counters that differ only in the TAGE-prediction index
  bit in one word, so it can be read before the TAGE result is known.
  Decode proceeds only if the held words belong to its pc (`p_ok`); when the
  guess was wrong it waits one cycle while the right words are read.  In
  practice the guess is always right (0 wait cycles on the benchmarks).
* **Update (port B).**  At commit the indices and tags are computed from
  the committed history and the tables are read; the next cycle (U stage)
  computes the reference update and writes the changed words, forwarding
  its writes to a back-to-back update of the same rows.  The useful bits
  are read in the same cycle and at the same index as the update read (with
  the same forwarding) and the provider's bit is written in U.  The global
  u reset clears one row of all twelve useful arrays per cycle, pausing in
  cycles with a U-stage useful write; while this sweep runs, rows not yet
  cleared read as 0, so the reset takes effect at once (a useful bit set in
  such a row during the sweep is lost).  Flop-side training (use-alt, SC
  bias / thresholds, loop predictor) happens in U too.
* `+bp-1rd` gives both reads to port A (a single-copy 1R1W array):
  committed branches wait in an 8-entry queue for a read cycle that decode
  does not need (or take it when the queue is half full) and the queue
  back-pressures commit.  Branch-dense loops need close to two reads per
  cycle, so this costs up to 8 % IPC (see README) - the reason for the
  second read port.
* After a flush the speculative state is restored one cycle later, as
  before; updates still queued or in U at that moment also update the
  speculative loop iteration counters, and a conditional branch waits for
  them.

The ideal-update harness (`make bp`: read, predict + commit, update, one
branch at a time) and the full pipeline give nearly the same accuracy
(CoreMark: 99.107 % vs 99.083 %).

## SRAM arrays

All arrays go through two generic wrappers in `rtl/kz_sram.sv`, so moving to
FPGA block RAM or to ASIC macros (OpenRAM, a foundry compiler) means
replacing those modules only:

* `kz_sram_sp` - single port (1RW): a read returns data the next cycle; a
  write updates the slices selected by `wmask`.
* `kz_sram_dp` - one read + one write port (1R1W), read-first.
* `kz_sram_2r1w` - two read ports + one write port, built from two
  `kz_sram_dp` copies that share the write.

No array is reset; valid bits, replacement state and anything that needs a
flash clear stay in flops next to it.

| Array | Rows x bits | Type | Accesses per cycle |
|---|---|---|---|
| I$ tags (+ copy for the prefetch check) | 64 x 176 (x2) | 1RW | fetch read or fill write |
| I$ data, 64/FETCH_BYTES banks | 64 x (4 x FETCH_BYTES x 8) each | 1RW | fetch reads one bank; fill writes all |
| BTB tag/slot/target | 256 x 2 ways (~86 bits each) | 1R1W | fetch read + training write |
| D$ tags (+ copy for store / prefetch checks) | 64 x 176 (x2) | 1RW | one op (see D$) |
| D$ data, 8 banks | 64 x 256 each | 1RW | one op per bank |
| L2 tags | 512 x 328 | 1RW | P0 read or P1 write |
| L2 data | 4096 x 512 | 1RW | P2 read or write |
| TAGE tagged tables (12) | 2048 x 17 each | 2R1W | predict read, update read, update write |
| TAGE bimodal | 2048 x 8 (4 counters) | 2R1W | same |
| TAGE useful bits (12) | 2048 x 1 each | 1R1W | update read, update write or reset sweep |
| SC GEHL tables (9) | 512..1024 x 6 or 12 | 2R1W | same |
| ITTAGE tables (4) | 256 x 77 each | 2R1W | same |

TLBs (8-entry fully associative CAMs), the loop predictor, the RAS and the
queues are flops.

## B extension (Zba + Zbb + Zbs)

All B instructions are single-cycle and live in `kz_alu`, so every integer
port executes them and they use the same early wakeup as ADD.  The ALU opcode
is 6 bits wide (`ALU_*` in `kz_pkg.sv`); the extra uop bit `zext_a`
zero-extends rs1 from 32 bits, which gives `add.uw`, `sh[123]add.uw` and
`slli.uw` without separate opcodes.  `*W` forms reuse the 64-bit datapath
and sign-extend bit 31 (`clzw`/`ctzw` pad the unused half with ones so the
64-bit count is correct).  `misa` reports B (`0x8000_0000_0014_112F`), and
the device tree announces `zba`, `zbb` and `zbs`, which Linux uses through
its Zbb string-function alternatives (`CONFIG_RISCV_ISA_ZBB`).

## Verification

* `scripts/cosim_all.sh`: runs every test on Kuzgun and on Spike
  (`--isa=rv64gcb_zicntr`) and compares the commit logs (pc, instruction
  bits, every x/f register write).  Kuzgun runs with `+cosim-counters`
  (simulation only: `cycle`/`mcycle` read as `instret`, which is what Spike
  does), so benchmarks that time themselves and print the result compare
  bit-exactly from the first to the last instruction.
  `cosim_diff.py --skip-counters` can instead ignore counter values.
* Top-down commit-slot accounting (printed after every run): each cycle's
  `COMMIT_W` slots are charged to retirement or to the stall reason of the
  oldest non-retiring slot (flush refill, I$/ITLB/other frontend, D$ miss,
  DTLB, load-to-use, memQ order, mul/div/FPU/ALU latency, serialising ops,
  traps, the one-branch-per-cycle commit rule); WFI idle is separate.
* `+uart-ts` stamps every UART line with the cycle count, for timing Linux
  between milestones (the boot contains fixed-time waits).
* `sw/membench` + `scripts/memsweep.sh`: memory-hierarchy microbenchmarks
  (streaming, pointer chasing, random updates; each checks its own result)
  and configuration sweeps over the run-time memory knobs.
* `scripts/regress.sh <CFG>`: ISA tests + co-simulation + benchmarks.
* `tools/bp_ref`: reference CBP-2016 64KB TAGE-SC-L driver;
  `tools/bp_ref/trace2br.py` extracts branch traces from commit logs;
  `make bp` builds the RTL predictor in an ideal-update harness for direct
  comparison.

## Known limitations

* The SRAM wrappers are behavioural models; timing closure would still
  need work on the critical loops that were kept single-cycle on purpose
  (next fetch pc from the I$/BTB words back to the SRAM address; the
  decode-time TAGE-SC-L evaluation from the held words).
* One memory port (one load or store per cycle through A/M), one
  branch unit.
* The DRAM model has a fixed latency and bandwidth (no banks, rows or
  refresh).
* Misaligned loads/stores trap (OpenSBI emulates them for Linux).
* No PMP entries, no debug mode, no Sstc/Svnapot/Svpbmt/Zbc/Zbkb/V.
