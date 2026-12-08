# Running Linux

Kuzgun boots OpenSBI 1.5.1 and Linux 6.6 in simulation.  Four ways to run it:

| What | Command line additions | Ends |
|---|---|---|
| Boot test (non-interactive `/init`) | `+dtb=sw/linux/kuzgun.dtb` | powers off by itself |
| User-space stress tests | `+dtb=build/utest/utest.dtb +load=build/utest/utest.cpio@0x8f000000` | prints `[utest] ALL PASS`, powers off |
| busybox shell | `+dtb=build/busybox/busybox.dtb +load=build/busybox/busybox.cpio@0x8f000000 +uart-rx +fast-idle` | `poweroff` |
| busybox shell on `ttyS0` (UART interrupts through the PLIC) | `+dtb=build/busybox/busybox_plic.dtb +load=build/busybox/busybox_plic.cpio@0x8f000000 +uart-rx +fast-idle` | `poweroff` |
| busybox self-test | `+dtb=build/busybox/busybox_test.dtb +load=build/busybox/busybox_test.cpio@0x8f000000 +fast-idle` | prints `BBTEST: PASS`, powers off |
| Minimal shell (kush) | `+dtb=build/utest/kush.dtb +load=build/utest/kush.cpio@0x8f000000 +uart-rx +fast-idle` | `poweroff` or Ctrl-C |

The kernel and OpenSBI sources are pinned in `scripts/ci/fetch_sources.sh`:

```sh
scripts/ci/fetch_sources.sh linux                                  # Linux 6.6, OpenSBI 1.5.1 -> tools/src
scripts/build_linux.sh tools/src/linux tools/src/opensbi build_linux   # -> build_linux/fw_payload.elf
```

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
The kernel boot (`Linux version` → `Run /init`) takes 27.40 M cycles; the
whole run is 54.8 M cycles, of which 20.4 M are idle in WFI (mostly the
0.2 s sleep before power-off), so the busy IPC is 1.14 (39.3 M instructions).
Full log with UART cycle stamps, cache statistics and the top-down breakdown
in [docs/linux_boot.log](linux_boot.log).  The console is
`hvc0` (SBI); the 16550 is also probed as `ttyS0`.  With
`sw/linux/kuzgun_plic.dts` (and `kuzgun_smp2_plic.dts` /
`kuzgun_smp4_plic.dts`) the device tree describes the PLIC and the UART's
interrupt line, and the console is `ttyS0` driven by interrupts (the
`busybox_plic` initrd runs its shell there).

## busybox

`scripts/build_busybox.sh` builds a static busybox 1.37 with clang, musl
1.2.5 and compiler-rt (no GCC cross toolchain; sources are downloaded once
and checked against their SHA-256) and packs two external initrds, so the
kernel does not have to be rebuilt:

* `busybox.cpio`: busybox `init` mounts `/proc`, `/sys` and a RAM `/tmp`
  and starts a login shell on `hvc0`; `kush` and
  `utest` are in `/bin` as well;
* `busybox_test.cpio`: runs `sw/linux/bb_selftest.sh` instead of a shell
  (pipes, gzip, tar, awk, md5sum, signals, background jobs and `utest`),
  prints `BBTEST: PASS` or `FAIL` and powers off.  The nightly CI runs it in
  lock-step against Spike.

```sh
scripts/build_busybox.sh build/busybox
build/obj_2W/Vkz_soc +elf=build_linux/fw_payload.elf +dtb=build/busybox/busybox.dtb \
    +load=build/busybox/busybox.cpio@0x8f000000 +max-cycles=3000000000 +uart-rx +fast-idle
```

```text
kuzgun:~# uname -a
kuzgun:~# cat /proc/cpuinfo
kuzgun:~# echo merhaba > /tmp/x; ls -l /tmp
kuzgun:~# ps; free
kuzgun:~# poweroff
```

busybox is built with `-DBB_GLOBAL_CONST=` (documented in busybox's
`include/libbb.h`): with clang, busybox's const `ptr_to_globals` trick made
awk use the old NULL pointer after assigning it.

## Minimal shell (kush)

The testbench can feed your terminal to the simulated UART (`+uart-rx`), and
`sw/linux/kush.c` is a tiny libc-free shell that runs as `/init` from an
external initrd; it is useful when busybox is not built.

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

Commands: `help`, `echo` (with `>` / `>>`), `pwd`, `cd`, `ls [dir]`,
`cat`, `mkdir`, `rmdir`, `rm`, `touch`, `mv`, `cp`, `uname`, `primes [n]`,
`utest`, `cycles`, `poweroff`.

* `+uart-rx`: the 16550 model gets a one-byte receive register filled from
  standard input (Enter is sent as CR).  OpenSBI and the `hvc0` console poll
  it; with the PLIC device trees the `ttyS0` driver takes it on the receive
  interrupt.  Characters that arrive before a driver reads them overwrite
  each other (one-byte register).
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
