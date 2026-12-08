# Multi-hart smoke test (any number of harts, also 1).  No shared data: the
# L1s are not coherent yet, so every hart only touches its own 4 KiB region
# and harts talk only through the CLINT.
#   1. private memory: fill an array of 256 dwords with i * (hart + 1), sum
#      it back and compare with the closed form
#   2. IPI ring: hart 0 sends a software interrupt (msip) to hart 1, ..., the
#      last hart sends one back to hart 0; each hart waits for its msip
#      (polling mip.MSIP under WFI), clears it, then passes it on
#   3. timer: each hart sets its own mtimecmp a few ticks ahead and takes the
#      machine timer interrupt (a real trap, interrupts enabled)
# Each hart writes the sifive,test0 device: 0x5555 = pass, (code << 16) |
# 0x3333 = fail (code = phase number).  The testbench ends the run when every
# hart has passed.  Build: scripts/build_directed.sh.
#define CLINT    0x2000000
#define MTIMECMP 0x4000
#define MTIME    0xbff8
#define TEST     0x100000
#define N        256
  .section .text.init
  .globl rvtest_entry_point
rvtest_entry_point:
  csrr  s0, mhartid
  la    t0, trap
  csrw  mtvec, t0
  li    s1, CLINT
  la    t0, nharts                # number of harts (built in: -DNHARTS=n)
  ld    s2, 0(t0)
  # private region: area + hart * 4096
  la    s3, area
  slli  t0, s0, 12
  add   s3, s3, t0

  # ---- 1. private memory
  addi  s4, s0, 1               # multiplier
  li    t1, 0                   # i
  mv    t2, s3
1:
  mul   t3, t1, s4
  sd    t3, 0(t2)
  addi  t2, t2, 8
  addi  t1, t1, 1
  li    t4, N
  blt   t1, t4, 1b
  li    t1, 0
  li    t5, 0                   # sum
  mv    t2, s3
2:
  ld    t3, 0(t2)
  add   t5, t5, t3
  addi  t2, t2, 8
  addi  t1, t1, 1
  li    t4, N
  blt   t1, t4, 2b
  li    t6, N * (N - 1) / 2
  mul   t6, t6, s4
  li    a0, 1
  bne   t5, t6, fail

  # ---- 2. IPI ring
  li    t0, 8                   # MSIE
  csrs  mie, t0
  addi  s5, s0, 1               # successor
  blt   s5, s2, 3f
  li    s5, 0
3:
  bnez  s0, wait_ipi
  call  send_ipi                # hart 0 starts the ring
wait_ipi:
  csrr  t0, mip
  andi  t0, t0, 8
  bnez  t0, 4f
  wfi
  j     wait_ipi
4:
  slli  t0, s0, 2               # clear own msip
  add   t0, t0, s1
  sw    zero, 0(t0)
5:
  csrr  t0, mip                 # wait until the clear is visible
  andi  t0, t0, 8
  bnez  t0, 5b
  bnez  s0, 6f
  j     timer                   # hart 0: the ring came back
6:
  call  send_ipi
  li    t0, 8
  csrc  mie, t0

  # ---- 3. timer interrupt
timer:
  li    t0, 8
  csrc  mie, t0
  li    s11, 0                  # set by the trap handler
  li    t0, MTIME
  add   t0, t0, s1
  ld    t1, 0(t0)
  addi  t1, t1, 3
  add   t1, t1, s0              # harts fire at different times
  slli  t2, s0, 3
  li    t3, MTIMECMP
  add   t2, t2, t3
  add   t2, t2, s1
  sd    t1, 0(t2)
  li    t0, 0x80                # MTIE
  csrs  mie, t0
  csrsi mstatus, 8              # MIE
7:
  beqz  s11, 7b
  csrci mstatus, 8
  li    a0, 3
  li    t0, 1
  bne   s11, t0, fail

  # ---- pass
  li    t0, TEST
  li    t1, 0x5555
  sw    t1, 0(t0)
8:
  j     8b

send_ipi:
  slli  t0, s5, 2
  add   t0, t0, s1
  li    t1, 1
  sw    t1, 0(t0)
  ret

fail:                           # a0 = phase
  slli  a0, a0, 16
  li    t1, 0x3333
  or    a0, a0, t1
  li    t0, TEST
  sw    a0, 0(t0)
9:
  j     9b

  .align 2
trap:
  csrr  t0, mcause
  li    t1, 0x8000000000000007  # machine timer
  bne   t0, t1, 10f
  slli  t2, s0, 3               # disable this hart's timer
  li    t3, MTIMECMP
  add   t2, t2, t3
  add   t2, t2, s1
  li    t3, -1
  sd    t3, 0(t2)
  addi  s11, s11, 1
  mret
10:
  li    a0, 4                   # unexpected trap
  j     fail

  .data
  .align 3
nharts:
  .dword NHARTS
  .align 12
area:
  .space 4096 * 8
