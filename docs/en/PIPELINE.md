# Kuzgun pipeline

Which block works in which cycle.  Derived from the RTL (`kz_frontend`,
`kz_decode`, `kz_core`, `kz_lsu`, `kz_dcache`, `kz_l2`); the default
configuration is 2W, the 1W/4W differences are at the end.  See
[ARCHITECTURE.md](ARCHITECTURE.md) for the structures themselves.

## Block diagram

![Kuzgun block diagram](img/pipeline_block.svg)

The three lanes are the in-order frontend (top, left to right), the
out-of-order backend (IQs → PRF → functional units → writeback buses → ROB)
and the memory hierarchy (D$ → arbiter → L2 → DRAM).  The small tag in each
block is the stage it works in.

- **Red dashed:** the three paths that redirect fetch:
  - `dec_redirect`: decode disagrees with the BTB path.
  - `bk_redirect`: branch resolved in X on port 0.
  - `fe_redirect`: commit, for trap / CSR / fence / xRET.
- **Green dotted:** updates leaving commit:
  - predictor training through port B, written in U;
  - store drain from the STQ into the D$.

## Cycle chart

Best case, empty pipeline.  Each column is a cycle; each entry is the stage
the instruction is in.  `·` marks a cycle spent waiting in the IQ, and
`bkl` marks decode blocked until the mispredict flush.

```
instruction                            c0   c1   c2   c3   c4   c5   c6   c7   c8   c9   c10  c11  c12  c13  c14  c15  c16  c17  c18  c19  c20  c21
add x5,x1,x2   ALU op                  F0   F    D    N    I    R    X    C
sub x6,x5,x3   dependent ALU           F0   F    D    N    ·    I    R    X    C
ld  x7,0(x3)   load hit                F0   F    D    N    I    R    A    M    C
add x8,x7,x1   load consumer                F0   F    D    N    ·    ·    I    R    X    C
ld  x9,0(x4)   load miss -> L2 hit (~) F0   F    D    N    I    R    A    M    arb  P0   L2   L2   L2   L2   L2   L2   L2   L2   L2   fill WB   C
beq (wrong)    mispredicted branch     F0   F    D    N    I    R    X->  C/fl
target         correct path                                          F0   F    bkl  D    N    I    R    X    C
```

- **ALU → dependent ALU, 1 cycle.**
  - ALU and BRU broadcast their destination tag in the issue cycle.
  - The dependent op issues the next cycle and gets the value in R from
    the X-stage bypass.
- **Load-to-use, 3 cycles.**
  - The D$ array read starts in R with the virtual index.
  - A does the tag compare and STQ byte forwarding, and wakes the consumer
    when the data is there (early load wakeup).
  - M always writes back the cycle after, so no replay is needed.
- **Mispredict, about 7 cycles from X to the correct path's X.**
  - Fetch is redirected in X (`bk_redirect`, `kz_core.sv:299`).
  - Decode waits until the branch reaches the ROB head; commit then
    flushes only the backend (`kz_core.sv:608`), since the frontend is
    already on the right path.
  - One cycle after the flush the speculative predictor history is
    restored from the committed copy (`flush_d`, `ready` low).  There are
    no checkpoints.
- **Load miss that hits in L2, about 13 extra cycles (approximate).**
  - A detects the miss; M allocates or merges an MSHR and parks the load
    in the LMQ.
  - L2 answers 10 cycles after accepting the request; the line appears on
    the fill bus and the LMQ writes the dword back.
  - Later loads keep executing meanwhile.
  - The arbiter and fill-bus cycles in the chart have not been checked
    cycle by cycle in simulation.

## Stages

| Stage | Cycle (ALU op) | Blocks / arrays used | Latched at the end of the cycle |
|---|---|---|---|
| **F0** | c0 | Next-PC mux (`fpc_d`: commit / X / decode redirect, BTB target, next block) drives the I$ tag, I$ data bank and BTB SRAM addresses; I$ valid flops sampled | SRAM output registers, `fpc` |
| **F** | c1 | ITLB (8-entry CAM), I$ tag compare + way select (or fill buffer / fill bus), RVC predecode, next pc from the BTB; on an I$ miss an MSHR (8) + next-line prefetch.  For a branch the TAGE-SC-L / ITTAGE port-A read starts here | Fetch queue entries (16), predictor words |
| **D** | c2 | RVC expand + decode ×DEC_W; TAGE-SC-L / ITTAGE / RAS decision from the words read the cycle before (`p_ok`); `dec_redirect` + FQ flush if it disagrees with the BTB path; speculative history advances | Decode register (`dr_uop` ×DEC_W) |
| **N** | c3 | Rename (speculative RAT, freelist FIFO, busy table), resource check (ROB / PRF / IQ / memQ space), dispatch; the accepted prefix is processed combinationally | ROB entry, Int/FP IQ or memQ entry, new RAT |
| **I** | c4 | IQ wakeup + oldest-first select (port 0: ALU/BRU/MUL/DIV, ports 1+: ALU); memQ issues in order; early tag broadcast for ALU/BRU | R-stage register (`rv`/`ru`) |
| **R** | c5 | Unified PRF read + bypass from every WB bus; for loads the D$ array read (VA [11:3], `dc_rq_r`) | X-stage operands |
| **X** | c6 | ALU (incl. B, 1 cycle), BRU (resolution → `bk_redirect`, BTB update), MUL 3 stages (wakeup 2 cycles early), DIV / FPU variable; result on the WB bus → PRF write, ROB done | PRF, ROB done bit |
| **A** | load: c6 | AGU, alignment, DTLB / PTW, permission check; D$ response + tag compare; STQ byte forwarding; stores are written into the STQ and complete here; consumer wakeup when the data is there | Merged dword (M register) |
| **M** | load: c7 | Load writeback; re-read if the R-stage read lost arbitration; miss → allocate / match an MSHR and park in the LMQ; IO, LR/SC, AMO at the ROB head | PRF, LMQ entry |
| **L2 / DRAM** | miss: c8+ | Arbiter (I$ / D$) → L2 P0 (accept, tag read) → P1 (compare, MSHR, tag write, DRAM FIFO) → P2 (data); hit +10 from accept, DRAM +`mem-lat` | D$ MSHR buffer → fill bus → install |
| **C** | c7 | ≤COMMIT_W retire, at most one control-flow op; retirement RAT, freelist; CSR / fence / xRET / trap at the head; mispredict → backend flush; committed stores drain from the STQ into the D$ | Retirement RAT, committed predictor history |
| **U** | C+1 | TAGE / SC / ITTAGE update: read with the committed history through port B at C, write in U (forwarding between back-to-back updates); useful bits, use-alt, SC bias, loop predictor | Predictor arrays |

## Configurations

The stage order and latencies are the same in all three presets; only
widths and sizes change (`rtl/kz_pkg.sv`).

| Parameter | 1W | **2W** | 4W |
|---|---|---|---|
| FETCH_BYTES | 8 | **8** | 16 |
| DEC_W / COMMIT_W | 1 / 1 | **2 / 2** | 4 / 4 |
| INT_PORTS | 1 | **2** | 3 |
| NUM_PREG | 96 | **128** | 192 |
| ROB_SIZE | 32 | **64** | 128 |
| IQ_INT / IQ_FP | 8 / 8 | **16 / 12** | 32 / 16 |
| MEMQ / STQ | 8 / 8 | **16 / 16** | 32 / 32 |
| FQ_SIZE | 8 | **16** | 32 |
| CoreMark IPC | 0.94 | **1.57** | 2.01 |
