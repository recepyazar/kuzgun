# Multicore

Kuzgun builds as an SoC with several cores (harts) that share memory through
**coherent caches**: every core keeps its own L1 I$ and D$, the L1 data
caches follow a MESI protocol, and a shared inclusive L2 with a precise
directory keeps them coherent.  Two harts boot SMP Linux in simulation.

```sh
make sim CFG=2W DEFS="-DKZ_NUM_HARTS=2"     # or 4; NUM_HARTS = 1 is the single-core SoC
```

With `NUM_HARTS = 1` nothing changes: the coherence logic is generated only
for `NUM_HARTS > 1`, and the single-core SoC stays cycle-identical.

## SoC

| Part | With several harts |
|---|---|
| Cores | `NUM_HARTS` copies of `kz_core`; `mhartid` = core number |
| L1 → L2 | each D$ on five channels A–E to the coherent L2 (`kz_l2c`); each I$ reads with `Get` through a small adapter |
| CLINT | per hart: `msip` at 0x0 + 4h, `mtimecmp` at 0x4000 + 8h, one shared `mtime` |
| IO | one access at a time, harts in round-robin order |
| Boot | all harts start in the boot ROM; one image (OpenSBI, Linux) or one image per hart (`+elf-hart=`) |

## Coherence protocol

The protocol is written down in `plans/tr/coherence_spec.md` (local) and was
proven on an abstract model before the RTL was written
([formal model](#verification)).

- **States**: MESI in the L1 D$ (`valid` + `perm_t` (E/M) + `dirty` (M)).
  Permissions use TileLink names: N (none), B (branch, shared), T (trunk,
  exclusive).
- **Channels** (TileLink-C style, valid / ready, `kz_pkg` `coh_*_t`):

  | Channel | Direction | Messages |
  |---|---|---|
  | A | L1 → L2 | `AcquireBlock` NtoB (read), NtoT (write), `AcquirePerm` BtoT (upgrade), `Get` (I$) |
  | B | L2 → L1 | `Probe` toB (downgrade), toN (invalidate) |
  | C | L1 → L2 | `ProbeAck` / `ProbeAckData`, `Release` / `ReleaseData` |
  | D | L2 → L1 | `Grant` / `GrantData`, `AccessAckData`, `ReleaseAck` |
  | E | L1 → L2 | `GrantAck` |

- **Priority** E > D > C > B > A: a channel may wait only on higher ones,
  so a stalled request never blocks a probe answer (deadlock freedom).
- **One transaction per line** at the L2; it ends with the `GrantAck`, so a
  probe never crosses a grant for the same line.

### L2 (`kz_l2c`)

An inclusive LLC with a precise directory per line (`sharers` bit vector,
`owner`).  Eight transaction slots work on different lines at the same time:

1. lookup; on a miss a victim way (never one another slot reserved)
2. victim with L1 copies: `Probe toN` to all of them (back-invalidation),
   write back if dirty
3. DRAM read (id = slot, several in flight)
4. probes the request needs: read → owner `toB`; write / upgrade → all
   other copies `toN`
5. `Grant` / `GrantData` (an upgrade whose copy is still valid gets no
   data), or `AccessAckData` for an I$ `Get`
6. the `GrantAck` (sink = slot) frees the slot

### D$ (`kz_dcache`, coherent mode)

- loads hit in S/E/M, stores write only lines with T; the way cache (stores
  write through it) learns only T lines and forgets a line a probe takes
- a store to an S line opens a **BtoT** MSHR (the copy stays; a probe toN on
  it marks the upgrade lost, and the grant then brings data)
- evictions send `Release` (clean) or `ReleaseData` (dirty); the line gets
  no new MSHR until the `ReleaseAck`
- a **probe unit** answers B: no copy if the line is being fetched or
  released, else a tag check and, for a dirty line, a whole-line read;
  stores and installs wait while it works
- a line acquired for a store is held up to 16 cycles or until the store
  writes it, and the store's tag check goes first for the way cache: a
  store and a hart polling its line would otherwise livelock
- `fence.i` needs no D$ writeback: an I$ `Get` probes the owner

### Atomics

LR / SC / AMO first make their line T with an **ownership request** (a store
with no bytes).  AMO and SC then **lock** the line in the D$ until their write:
probes to it wait and it is never a victim, so nothing comes between the
read and the write.  An LR's lock is **timed** (64 cycles), so that the SC of
a short LR/SC loop succeeds (forward progress), and a new lock is not
granted while a probe for that line waits (an LR spin loop cannot hold the
line).  A line that loses T or is evicted clears an LR reservation.

## Verification

| Level | What |
|---|---|
| Formal | `formal/coherence`: MESI + directory + channels; SWMR, data value, inclusion, bounded completion, I$ `Get`, LR/SC proven (PDR) for 2 and 3 cores; two-line model bounded (depth 40) |
| L2 unit | `tb/coh/tb_l2c.sv`: mock L1s with random traffic on lines colliding in a tiny L2; 2 / 3 / 4 harts; L2 mutants are caught |
| Directed | `sw/mh`: private memory + IPI ring + timers (`mh_basic`), shared counter / false sharing / cross reads (`mh_share`), cross-hart code modification (`mh_smc`), atomics (`mh_amo`) |
| Random | `sw/mh/stress.c` (read-read coherence, final values), `scripts/fuzz_mh.sh` (a random program per hart at once) |
| Lock-step | one Spike hart per core on a shared memory model; loads from shared data checked against a shadow of memory in performed-store order; an AMO's old value must be what memory held right before its own store (atomicity) |
| Linux | SMP Linux 6.6 + OpenSBI 1.5.1 on two harts, the whole boot in lock-step (8.6 M + 43.6 M commits, 8.8 M stores) |

All of these run in the nightly CI (`mh 2/4`, `fuzz-mh`, `linux-smp-boot`).

## Results

Per-hart IPC with one program copy per hart (no shared data):

| | 1 hart | 2 harts | 4 harts |
|---|---|---|---|
| CoreMark | 1.573 | 1.568 | 1.566 |
| STREAM (3 × 256 KiB) | 0.862 | 0.723 | 0.405 |

CoreMark fits in the L1s and scales linearly; STREAM shares the L2 / DRAM
path (64 B every 4 cycles) and saturates it at four harts.

Shared data (`sw/mh/share.c`, one copy per hart on the coherent build; the
slowest hart, cycles per operation of each hart):

| | 1 hart | 2 harts | 4 harts |
|---|---|---|---|
| `amoadd.d` on one word | 4.0 | 30.0 | 60.0 |
| spinlock (amoswap, test-and-test-and-set) + shared counter | 25.0 | 67.0 | 154.1 |
| false sharing: own dword, one line for all harts | 5.0 | 7.4 | 14.9 |
| the same, one line per hart | 5.0 | 5.0 | 5.0 |
| read-shared array sum (per element) | 2.01 | 3.02 | 2.05 |
| ping-pong hart 0 ↔ hart 1 (one round) | – | 89.0 | 75.4 |

A line moves from one L1 to another in about 45 cycles (Acquire, L2
lookup, probe, ProbeAckData, Grant); a ping-pong round is two such moves
plus the upgrade (BtoT) of the hart that read the line and now writes it.
Two D$ fixes came from these numbers: an AMO's ownership request and a
store to a line just acquired for it now go before the hart's own load
reads (an AMO used to lose its line about three times before it could
perform: 197.7 → 30.0 cycles on two harts, 395.5 → 60.0 on four; ping-pong
96.7 → 89.0).  A migratory-sharing grant (a Get answered with T when the
line is read and then written by one hart after another) was tried and
dropped: the spinlock improved by 7 %, but harts polling a flag took the
line from each other without writing it and ping-pong got 24 % slower.

Parallel processes under SMP Linux (`sw/linux/par.c`, built by
`scripts/build_utest.sh`: P processes run the same CPU-bound job, 1.6 M
cycles each on private data; wall time from `CLOCK_MONOTONIC`, throughput
relative to one process):

| kernel on | P = 1 | P = 2 | P = 4 |
|---|---|---|---|
| 1 hart | 16.0 ms (1.00×) | 30.9 ms (1.03×) | 59.6 ms (1.07×) |
| 2 harts | 16.3 ms (1.00×) | 18.0 ms (1.82×) | 39.6 ms (1.64×) |
| 4 harts | 16.3 ms (1.00×) | 17.6 ms (1.85×) | 20.3 ms (3.20×) |

The rest of the ideal speed-up goes to fork / exit / wait, the scheduler
placing the children, and the time slices (four processes on two harts
finish unevenly).  The kernel boot itself is serial and gets slower with
more harts (secondary CPU bring-up, coherence misses on kernel data): user
space at 31 M cycles on one hart, 44 M on two, 61 M on four.

SMP Linux on two harts: OpenSBI picks a boot hart and Linux starts the other
through SBI HSM (`smp: Brought up 1 node, 2 CPUs` at 22 M cycles), user space
at 44 M, power-off at 68 M cycles.  The whole boot runs in lock-step: every
commit of both harts matches Spike (300 loads / atomics took the other
hart's order and were accepted by the shared-memory check).  The busybox
self-test and the user-space tests (`utest`) pass on two CPUs as well
(144 M cycles).

The busybox self-test and `utest` pass on four harts in lock-step as well
(167 M commits).  Eight harts (`NUM_HARTS=8`) run the directed tests, the
coherence stress and the shared-data kernels in lock-step.

On four harts the kernel brings up all CPUs at 39 M cycles (`smp: Brought
up 1 node, 4 CPUs`), reaches user space at 61 M and powers off at 85 M
cycles (`sw/linux/kuzgun_smp4.dts`), in lock-step as well: 72.7 M commits
of the four harts and 12.8 M stores match Spike (440 loads took another
hart's order).

## Limits

- the L2 data array (256 KiB) and the tags are 1R1W SRAMs (`kz_sram_dp`);
  the valid bits and the small directory state (dirty, sharers, owner) are
  flops; the L2 has one bank
- the PLIC has an M and an S context per hart (UART receive and
  transmit interrupts; SMP Linux on two harts with the UART on the PLIC
  boots in lock-step, `sw/linux/kuzgun_smp2_plic.dts`), but only one
  device so far
- multi-hart builds are simulation-only so far (the ASIC top is single-core)
