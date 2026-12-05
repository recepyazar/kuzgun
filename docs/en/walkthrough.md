# An instruction's journey

This page follows instructions through the pipeline stage by stage: what
each block does, what it reads and writes, what is latched at the end of the
cycle and when a stage has to wait.  It complements the
[pipeline diagram](PIPELINE.md) (one column per cycle) and the
[architecture](ARCHITECTURE.md) page (the structures and their sizes).
Numbers are for the default 2-wide configuration.

## The running example

```asm
loop:  ld    a5, 0(a0)       # load an element
       add   a6, a6, a5      # accumulate: needs the load's value
       sd    a6, 8(a0)       # store the running sum
       addi  a0, a0, 16      # next element
       bne   a0, a1, loop    # loop branch, taken until the end
```

Five instructions of four kinds: a load, an ALU op that depends on it, a
store, an independent ALU op and a conditional branch.  In the best case the
first `ld` enters fetch in cycle c0 and commits in c7; the `add` issues three
cycles after the `ld` (load-to-use), everything else flows behind them.

## Stage by stage

### F0: next PC (cycle c0)

*Block:* next-PC multiplexer in `rtl/kz_frontend.sv`.

The multiplexer picks the address of the next fetch block, in priority order:
a redirect from commit (trap, CSR, fence, xRET), a redirect from execute (a
mispredicted branch), a redirect from decode (decode's prediction disagrees
with the BTB's), the BTB's predicted target, or simply the next aligned block.
That address goes straight to the SRAM address ports of the I$ tags, the I$
data bank and the BTB, so their words are ready at the start of the next
cycle.

*Latched:* the fetch PC (`fpc`) and the SRAM output registers.

*Example:* in the steady state of the loop, the BTB has learned the `bne`; when
the block holding it is fetched, the BTB target (`loop`) becomes the next
fetch address in the same cycle, so a taken branch costs no bubble.

### F: fetch (cycle c1)

*Blocks:* I$ (16 KiB, 4-way), ITLB (8 entries), BTB (512 entries), RVC
pre-decoder, fetch queue, in `rtl/kz_frontend.sv`.

The ITLB translates the fetch PC; the I$ compares the four tags with the
physical address and selects the way.  The pre-decoder splits the 8-byte
block into instructions (2-byte compressed or 4-byte normal, including a
4-byte instruction that straddles two blocks).  The BTB word read in F0
gives the predicted-taken slots of this block; the earliest one at or after
the fetch offset steers the next fetch.  For a branch, the TAGE-SC-L and
ITTAGE "port A" array reads start here, so their words are ready for decode.

*Latched:* up to four instructions into the fetch queue (16 entries), each
with its PC, raw bits, BTB hit/way and predicted target.

*Waits when:* the I$ misses (fetch stops until the line arrives; up to eight
fills can be in flight, plus a next-line prefetcher), the ITLB misses (the
page-table walker runs through the D$), or the fetch queue has no room.

### D: decode and prediction (cycle c2)

*Blocks:* RVC expander and decoder ×2 (`kz_rvc_expand.sv`, `kz_decoder.sv`),
TAGE-SC-L (`kz_tage_sc_l.sv`), ITTAGE (`kz_ittage.sv`), RAS, in
`kz_decode.sv`.

Each slot expands a compressed instruction to its 32-bit form and decodes it
into a *uop*: functional unit, operation, source and destination registers,
immediate, and flags (illegal instruction, fault from fetch).  At most one
control-flow instruction per cycle uses the predictor port:

- **conditional branch** (`bne`): TAGE-SC-L decides taken / not taken from
  the words read in F;
- **return** (`ret`): the RAS supplies the target;
- **indirect jump or call** (`jalr`): ITTAGE supplies the target, the BTB is
  the fallback;
- **call**: the return address is pushed onto the RAS.

If this decision differs from the path the BTB steered fetch on, decode
flushes the fetch queue and redirects F0 (`dec_redirect`).  The speculative
branch history advances with the predicted outcome.

*Latched:* the decode register (`dr_uop`, two uops).

*Note:* this stage holds the critical path on the FPGA (31 ns on a VU9P):
fetch queue → decode → TAGE-SC-L decision → next fetch address → predictor
array address, all inside one cycle.

### N: rename and dispatch (cycle c3)

*Blocks:* rename (`kz_rename.sv`), ROB, integer and FP issue queues, memory
queue, in `kz_core.sv`.

Rename maps the architectural registers onto the unified physical register
file (128 entries, integer and FP together): each source reads the
speculative map table (RAT); each destination takes a new physical register
from the free list and remembers the previous mapping (`old_pdst`), which is
freed when the instruction commits.  Dependencies inside the same group (the
second slot reads what the first writes) are resolved directly.  A busy table
marks registers whose value is not written yet.

Dispatch writes the uop into the ROB (64 entries, in program order) and into
one queue: the integer IQ (ALU, branch, multiply, divide), the FP IQ (FPU)
or the in-order memory queue (loads and stores).  CSR instructions, fences,
`ecall` / `ebreak` and xRET only go into the ROB: they execute at its head.
Decode slots are accepted in order, as many as fit.

*Waits when:* the ROB, the free list or the target queue is full.

*Example:* `ld` and `add` rename in the same cycle; `add`'s source `a5` maps
to the physical register `ld` just took, marked busy.

### I: issue (cycle c4)

*Blocks:* issue queues (`kz_iq.sv`), memory queue (`kz_lsu.sv`).

Each IQ entry watches the wakeup buses; when all sources are ready it
requests a port and the select logic picks the oldest ready entry per port.
Integer port 0 runs ALU, branch, multiply and divide, port 1 ALU only; the FP
IQ has one port.  The memory queue issues in program order, one per cycle,
once the operands are ready.

**Wakeup** decides how soon a consumer can issue:

| Producer | Broadcasts its tag | Consumer issues |
|---|---|---|
| ALU, branch | in its issue cycle | next cycle (1-cycle latency) |
| multiply | 2 cycles before its result | back-to-back with the result |
| load (hit) | from the A stage, when the data is there | 3 cycles after the load issued |
| divide, FPU, load miss, CSR read | when it writes the register file | the cycle after |

*Latched:* the R-stage register of each port (`rv` / `ru`).

*Example:* `ld` issues from the memory queue in c4; `add` waits (`·` in the
cycle chart) until the load broadcasts from its A stage, then issues.

### R: register read (cycle c5)

*Blocks:* physical register file and bypass network (`kz_core.sv`), D$ array
read (`kz_dcache.sv`).

Each operand comes from the register file or, if a writeback bus carries it
this cycle, from that bus (full bypass from every unit).  For a load, the D$
tag and data arrays are read in this cycle with the virtual address bits
[11:3]: the index lies inside the 4 KiB page, so translation is not needed
yet.

*Latched:* the operands for X / A.

### X / A: execute and address (cycle c6)

*Blocks:* ALU (with Zba / Zbb / Zbs), branch unit, multiplier (3 stages),
divider (iterative), FPU (CVFPU) in `kz_exu.sv` / `kz_fpu.sv`; LSU A stage in
`kz_lsu.sv`; DTLB and page-table walker.

- **ALU ops** (`addi`, `add`) produce their result in one cycle and put it on
  their writeback bus; the register file is written at the end of the cycle,
  the ROB entry is marked done.
- **Branches** (`bne`) compute the outcome and the target.  A misprediction
  redirects fetch right away (`bk_redirect`); see *Misprediction* below.  The
  BTB is updated.
- **Loads** (`ld`) form the address, translate it in the DTLB, check
  permissions, compare the D$ tags read in R, and merge bytes from older
  stores still in the store queue (forwarding, byte by byte, youngest store
  wins).  With the data present, the load wakes its consumers.
- **Stores** (`sd`) compute the address, translate it and write address and
  data into the store queue.  For the pipeline the store is done here; the
  memory write happens after commit.

### M: memory (cycle c7)

*Block:* LSU M stage (`kz_lsu.sv`).

A load that hit writes back here (guaranteed, so the early wakeup in A never
has to be undone).  A load that missed allocates an MSHR in the D$ (or joins
the one already fetching that line) and parks in the load miss queue; the
loads behind it keep going.  IO accesses, LR / SC and AMOs execute here, but
only when they are the oldest instruction in the ROB.

### C: commit (from cycle c7)

*Block:* commit logic in `kz_core.sv`, CSR file in `kz_csr.sv`.

Up to two instructions leave the ROB per cycle, in program order, once they
are done (at most one control-flow instruction per cycle).  Commit:

- updates the retirement map table and frees the `old_pdst` registers;
- takes exceptions recorded in the ROB entry (page fault, illegal
  instruction, misaligned target...) and interrupts, at instruction
  boundaries: `xepc`, `xcause`, `xtval` are written and fetch restarts at the
  trap vector;
- executes CSR instructions, fences, `ecall`, xRET and WFI at the head;
- lets committed stores drain from the store queue into the D$ in order.

*Example:* `sd` commits, then its store-queue entry writes the D$ (or rides
along with a load that uses another data bank).

### U: predictor update (commit + 1)

Each committed branch trains its predictors: the TAGE-SC-L, SC and ITTAGE
tables are re-read with the committed history (exactly the history the
branch saw at prediction time) and written in the following cycle.

## Special paths

**Load miss.**  The MSHR sends the line request through the arbiter to the
L2 (16 MSHRs, 10-cycle hit) or on to DRAM (100 cycles by default).  The line
comes back on the fill bus; the parked load takes its dword, merges the
store-forwarding snapshot it took in A, and writes back on the memory
writeback port.  The line is installed in the D$ (a dirty victim goes to the
writeback buffer first).  Younger independent loads hit meanwhile.

**Store.**  Address and data enter the store queue in A; loads that follow
take bytes from it (forwarding).  After commit the store writes the D$ in
order; a store miss allocates an MSHR like a load.  `fence` waits until the
store queue is empty.

**Misprediction.**  The branch resolves in X and redirects fetch at once, so
the correct path is fetched while the branch is still in the ROB.  Decode
waits until the branch reaches the ROB head; commit then flushes the
backend and copies the retirement map table back into the speculative one,
and the speculative predictor history is restored from the committed copy.
Best case about 7 cycles from X to the correct path's X, plus the time the
branch waits for older instructions.  There are no checkpoints.

**Exceptions and interrupts.**  An exception is recorded in the ROB entry
when it is detected and taken only when that instruction reaches the head,
so it is precise.  Interrupts are taken between instructions at commit.
Atomics and IO accesses cannot be interrupted once they have started.

**CSR, fence.i, satp.**  They execute at the head; a CSR write that can
change how younger instructions behave (`satp`, `frm`, some `mstatus` bits)
flushes them.  `fence.i` writes back the D$ and invalidates the I$.

## Block reference

| Block | File | Stage | Role |
|---|---|---|---|
| Next-PC mux, I$, ITLB, BTB, pre-decode, fetch queue | `kz_frontend.sv` | F0, F | fetch blocks, predict taken branches early |
| RVC expander, decoder | `kz_rvc_expand.sv`, `kz_decoder.sv` | D | instructions → uops, illegal-instruction check |
| TAGE-SC-L, ITTAGE, bimodal, RAS | `kz_tage_sc_l.sv`, `kz_ittage.sv`, `kz_bimodal.sv`, `kz_decode.sv` | F (read), D (decide), U (train) | branch direction, indirect targets, returns |
| Rename | `kz_rename.sv` | N | RAT, free list, busy table |
| ROB, commit, traps, bypass, PRF | `kz_core.sv`, `kz_rob.sv` | N, R, C | program order, precise state |
| Issue queues | `kz_iq.sv` | I | wakeup, oldest-first select |
| ALU, branch, MUL, DIV | `kz_exu.sv` | X | integer execution |
| FPU | `kz_fpu.sv`, `third_party/cvfpu` | X+ | floating point |
| LSU | `kz_lsu.sv` | I, A, M | memory queue, store queue, forwarding, load miss queue, atomics |
| D$, DTLB, page-table walker | `kz_dcache.sv`, `kz_tlb.sv`, `kz_ptw.sv` | R, A, M | data cache, translation |
| D$ prefetcher | `kz_dpf.sv` | A | stride prefetch |
| CSR file | `kz_csr.sv` | C | privilege, traps, counters |
| L2, arbiter, DRAM model | `kz_l2.sv`, `kz_memsys.sv`, `kz_dram.sv` | — | shared cache and memory |
| SoC: CLINT, UART, boot ROM | `kz_soc.sv` | — | timer, console, chicken bits |
