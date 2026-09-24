# Kuzgun microarchitecture

Kuzgun is a superscalar out-of-order RV64GCB core (RV64IMAFDC + Zicsr +
Zifencei + B = Zba/Zbb/Zbs, M/S/U privilege, Sv39) written in synthesizable SystemVerilog and
verified against Spike.  Widths and structure sizes are parameters
(`rtl/kz_pkg.sv`, presets 1W / 2W / 4W).

## Pipeline overview

```
 F  fetch      fpc -> ITLB -> I$ (16 KiB, 4-way) + BTB (2-way, block indexed)
               RVC pre-decode of one aligned FETCH_BYTES block -> fetch queue
 D  decode     RVC expansion, RV64GCB decode, TAGE-SC-L / ITTAGE / RAS
               (authoritative prediction; redirects fetch on disagreement)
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
result.  Variable-latency units (divider, loads, FPU, CSR reads) broadcast
when they write the PRF.  No speculative wakeup / replay is needed.

### Memory
* In-order memory queue: loads never bypass older stores with unknown
  addresses, so no memory-order violation detection is required.
* Store queue with byte-granular store-to-load forwarding (youngest writer
  per byte, merged with D$ data).
* IO (uncached) loads, LR/SC and AMOs execute non-speculatively at the ROB
  head with all older stores drained; interrupts are held off while such an
  operation is in flight.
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

**I$** (`kz_frontend.sv`): 16 KiB 4-way, physically indexed.  Fetch is in
order, so a missing line always stalls fetch; what the I$ does in the
background is what matters.  Up to eight line fills can be in flight: a fill
started on a wrong path keeps going and installs its line, but it no longer
holds up the miss of the correct path.  A fill is forwarded to fetch in the
cycle it arrives.  A tagged next-line prefetcher asks for the next two lines
of the page on every demand miss, and for the line two ahead on the first
fetch from a prefetched line; prefetches leave one fill slot free for demand
misses.  `fence.i` invalidates the array and marks fills in flight so they
are not installed.

An optional fetch-directed prefetcher (`+fdip`) keeps a run-ahead pointer
that follows the BTB-predicted path, one fetch block per cycle, up to 512 B
ahead of fetch.  It uses a second BTB read and a second ITLB lookup port
(it stops at an ITLB miss rather than walking page tables), and every line
on that path that is neither cached nor in flight goes into the I-prefetch
queue.  It resynchronises on every redirect and when fetch catches up.  On
the Linux boot it cuts I$ misses by a quarter but changes run time by only
~0.1 % while adding 5 % DRAM reads, so it is off by default (see README).

**D$** (`kz_dcache.sv`): physically indexed/tagged, write-back and
write-allocate, tree-PLRU.  A miss allocates an MSHR, or matches the MSHR
already fetching the line (secondary miss).  The line returns into the MSHR
buffer, is broadcast on the fill bus and installed into the array one line per
cycle; the victim is chosen at install time and a dirty victim goes into a
2-entry writeback buffer that has priority over new reads.  A load also hits
a line that sits in a filled MSHR or arrives on the fill bus in that cycle.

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
16 MSHRs with request merging.  L1 writebacks are full lines, so a write miss
allocates without fetching.  Hits return 10 cycles after acceptance; misses
spend 4 cycles in the tag pipeline before the request goes to DRAM through an
in-order request FIFO (writebacks included).  If a line was allocated by an
L1 writeback while its read miss was outstanding, the newer array copy wins.

**Run-time knobs** (simulator plusargs, like chicken bits in a real core):
`+mem-lat=N`, `+mem-ii=N`, `+no-l2` (L1s talk to DRAM directly), `+no-nb`
(blocking loads), `+no-pf`, `+pf-dist=N`, `+no-inb` (blocking I$: one fill
at a time, no I-prefetch), `+no-ipf` (no I-prefetch), `+fdip` (enable the
fetch-directed I-prefetcher).  The testbench prints cache,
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
   steers the next fetch address in the same cycle (zero bubbles).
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
copies committed -> speculative.  Training re-reads the tables at commit
using the committed history, which is exactly the history the branch saw at
prediction time.

The ideal-update harness (`make bp`) and the full pipeline give nearly the
same accuracy (CoreMark: 99.097 % vs 99.089 %), so the scheme costs
practically nothing.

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

* Array lookups (I$, D$, BTB, TAGE tables, TLBs) are combinational reads of
  flop arrays; a physical implementation needs SRAMs and pipelined access
  (e.g. a 2-cycle TAGE).
* One memory port (one load or store per cycle through A/M), one
  branch unit.
* The DRAM model has a fixed latency and bandwidth (no banks, rows or
  refresh).
* Misaligned loads/stores trap (OpenSBI emulates them for Linux).
* No PMP entries, no debug mode, no Sstc/Svnapot/Svpbmt/Zbc/Zbkb/V.
