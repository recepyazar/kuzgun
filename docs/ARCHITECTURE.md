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
* 16 KiB 4-way write-back D$, blocking; shared Sv39 page-table walker reads
  through the D$ (coherent with dirty PTE writes).  A/D bits follow Svade
  (page fault when A=0 or D=0 on store).
* `fence.i` writes back the D$ and invalidates the I$.

### Privilege
M/S/U, `medeleg`/`mideleg`, vectored/direct `xtvec`, `mstatus` (MPRV, SUM,
MXR, TVM, TW, TSR, FS), counters (`cycle`, `time` from CLINT `mtime`,
`instret`), no PMP entries (reads as zero), WFI as a hint.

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
  bits, every x/f register write).  `cosim_diff.py --skip-counters` ignores
  the values read from `cycle`/`instret`/`mcycle`, which legitimately differ.
* `scripts/regress.sh <CFG>`: ISA tests + co-simulation + benchmarks.
* `tools/bp_ref`: reference CBP-2016 64KB TAGE-SC-L driver;
  `tools/bp_ref/trace2br.py` extracts branch traces from commit logs;
  `make bp` builds the RTL predictor in an ideal-update harness for direct
  comparison.

## Known limitations

* Array lookups (I$, D$, BTB, TAGE tables, TLBs) are combinational reads of
  flop arrays; a physical implementation needs SRAMs and pipelined access
  (e.g. a 2-cycle TAGE).
* Blocking caches, one memory port, one branch unit.
* Misaligned loads/stores trap (OpenSBI emulates them for Linux).
* No PMP entries, no debug mode, no Sstc/Svnapot/Svpbmt/Zbc/Zbkb/V.
