# Cross-hart code modification (multicore M3.4: I$ coherence).
# Hart 0 writes a tiny function "li a0, K; ret" into a code buffer for round
# k (K = 100 + k), fences, and publishes k in a flag.  Every other hart waits
# for the flag, executes fence.i and calls the buffer: its I$ refill (Get)
# must probe the dirty line out of hart 0's D$.  The caller checks a0 == K,
# acknowledges, and hart 0 starts the next round (ROUNDS rounds, the buffer
# is rewritten in place every time).  1 hart: hart 0 calls the code itself.
# Result per hart on the sifive,test0 device.  Build: scripts/build_mh.sh.
#define TEST    0x100000
#define ROUNDS  16
  .section .text.init
  .globl rvtest_entry_point
rvtest_entry_point:
  csrr  s0, mhartid
  la    t0, nharts
  ld    s1, 0(t0)
  la    s2, flags                  # +0: round published, +64 + 8h: hart h's ack
  la    s3, codebuf
  li    s4, 1                      # round
round:
  bnez  s0, follower
  # ---- hart 0: write "addi a0, x0, K" ; "ret" for this round
  addi  t0, s4, 100                # K
  slli  t0, t0, 20
  li    t1, 0x00000513             # addi a0, x0, 0
  or    t0, t0, t1
  sw    t0, 0(s3)
  li    t1, 0x00008067             # jalr x0, 0(ra)
  sw    t1, 4(s3)
  fence rw, rw
  sd    s4, 0(s2)                  # publish
  li    t2, 1                      # wait for every other hart's ack of round s4
1:
  bge   t2, s1, 3f
  slli  t3, t2, 3
  add   t3, t3, s2
2:
  ld    t4, 64(t3)
  bne   t4, s4, 2b
  addi  t2, t2, 1
  j     1b
3:
  fence.i                          # hart 0 runs it as well
  jalr  s3
  addi  t0, s4, 100
  li    a1, 2
  bne   a0, t0, fail
  j     next
follower:
4:
  ld    t0, 0(s2)
  bne   t0, s4, 4b
  fence rw, rw
  fence.i
  jalr  s3
  addi  t0, s4, 100
  li    a1, 1
  bne   a0, t0, fail
  slli  t3, s0, 3
  add   t3, t3, s2
  sd    s4, 64(t3)                 # ack
next:
  addi  s4, s4, 1
  li    t0, ROUNDS
  ble   s4, t0, round
  li    t0, TEST
  li    t1, 0x5555
  sw    t1, 0(t0)
5:
  j     5b
fail:                              # a1 = phase
  slli  a1, a1, 16
  li    t1, 0x3333
  or    a1, a1, t1
  li    t0, TEST
  sw    a1, 0(t0)
6:
  j     6b

  .data
  .align 3
nharts:
  .dword NHARTS
  .align 6
flags:
  .space 128
  .align 6
codebuf:
  .space 64
