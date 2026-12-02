# Running Linux

Kuzgun boots OpenSBI 1.5.1 and Linux 6.6 in simulation.  Three ways to run it:

| What | Command line additions | Ends |
|---|---|---|
| Boot test (non-interactive `/init`) | `+dtb=sw/linux/kuzgun.dtb` | powers off by itself |
| User-space stress tests | `+dtb=build/utest/utest.dtb +load=build/utest/utest.cpio@0x8f000000` | prints `[utest] ALL PASS`, powers off |
| Interactive shell | `+dtb=build/utest/kush.dtb +load=build/utest/kush.cpio@0x8f000000 +uart-rx +fast-idle` | `poweroff` or Ctrl-C |

## Boot test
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
The kernel boot (`Linux version` → `Run /init`) takes 27.35 M cycles; the
whole run is 54.8 M cycles, of which 20.4 M are idle in WFI (mostly the
0.2 s sleep before power-off), so the busy IPC is 1.14 (39.3 M instructions).
Full log with UART cycle stamps, cache statistics and the top-down breakdown
in [docs/linux_boot.log](linux_boot.log).  The console is
`hvc0` (SBI); the 16550 is also probed as `ttyS0` but has no interrupt line.

## Interactive shell

The testbench can feed your terminal to the simulated UART (`+uart-rx`), and
`sw/linux/kush.c` is a tiny libc-free shell that runs as `/init` from an
external initrd, so the kernel does not have to be rebuilt.

```sh
scripts/build_utest.sh build/utest       # utest + kush initrds and device trees
build/obj_2W/Vkz_soc +elf=build_linux/fw_payload.elf +dtb=build/utest/kush.dtb \
    +load=build/utest/kush.cpio@0x8f000000 +max-cycles=2000000000 +uart-rx +fast-idle
```

Wait for the `kuzgun#` prompt (the boot takes a few minutes of simulation
time), then type, for example:

```text
kuzgun# uname
Linux (none) 6.6.0-dirty #3 ... riscv64
kuzgun# cat /proc/cpuinfo
kuzgun# primes 2000
kuzgun# utest
kuzgun# poweroff
```

Commands: `help`, `echo`, `uname`, `ls [dir]`, `cat <file>`, `primes [n]`,
`utest`, `cycles`, `poweroff`.

* `+uart-rx`: the 16550 model gets a one-byte receive register filled from
  standard input (Enter is sent as CR).  OpenSBI and the `hvc0` console poll
  it; there is no UART interrupt.
* `+fast-idle`: while the core waits in WFI with nothing to do, the CLINT's
  `mtime` jumps to `mtimecmp` (at most 1 s ahead).  Software only sees time
  passing faster; a typed command answers in a few seconds of wall time
  instead of minutes.  Lock-step co-simulation is unaffected (time reads
  come from Kuzgun).
* Characters typed before the prompt appears may be lost; your terminal
  echoes the line and Linux echoes it again.

## User-space stress tests

`sw/linux/utest.c` checks itself and prints PASS / FAIL per test: fork /
wait4, pipe ping-pong, FP state across context switches, anonymous mmap page
faults, a SIGSEGV handler returning through the vDSO, AMO and LR/SC in a
shared mapping, execve, brk and nanosleep.  Run it as `/init` (utest
initrd) or from the shell (`utest`).

## Lock-step against Spike

Add `+cosim` to any of the command lines above: Spike, linked into the
testbench, replays every instruction, trap, interrupt and store and the run
stops at the first difference.  The whole boot (39 M instructions, 15 k
traps, ~90 interrupts, 6.4 M stores) and the user-space tests are identical
to Spike, also under randomised memory systems (`+mem-lat`, `+mem-jitter`,
`+mem-stall`, ...).
