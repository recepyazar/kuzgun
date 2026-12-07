# Shared-memory coherence test (multicore M3), plain loads / stores and
# fences only (atomics are M4).  Any number of harts, NHARTS built in.
#   1. ring ping-pong: a shared counter and a shared turn variable; hart h
#      waits until turn == h (spinning on a cached copy that another hart's
#      write must invalidate), increments the counter, passes the turn on;
#      ROUNDS rounds; hart 0 checks counter == ROUNDS * NHARTS at the end
#   2. false sharing: every hart increments its own dword INC times; all the
#      dwords are in ONE line, so the line moves between the harts in M and
#      no store may be lost; each hart checks its own dword
#   3. cross reads: each hart fills its own 4 KiB array, a barrier (turn
#      ring), then every hart reads and checks every other hart's array
#      (dirty lines come out of other D$s with ProbeAckData)
# Result per hart on the sifive,test0 device (pass 0x5555, fail
# (phase << 16) | 0x3333).  Build: scripts/build_mh.sh.
#define TEST    0x100000
#define ROUNDS  64
#define INC     200
#define AW      512                    // dwords per hart array (4 KiB)
  .section .text.init
  .globl rvtest_entry_point
rvtest_entry_point:
  csrr  s0, mhartid
  la    t0, nharts
  ld    s1, 0(t0)                     # number of harts
  la    s2, shared

  # ---- 1. ring ping-pong (turn at shared+0, counter at shared+64)
  li    s3, 0                         # rounds done
1:
  ld    t0, 0(s2)                     # wait for my turn
  bne   t0, s0, 1b
  fence rw, rw
  ld    t1, 64(s2)
  addi  t1, t1, 1
  sd    t1, 64(s2)
  fence rw, rw
  addi  t2, s0, 1                     # pass the turn on
  blt   t2, s1, 2f
  li    t2, 0
2:
  sd    t2, 0(s2)
  addi  s3, s3, 1
  li    t3, ROUNDS
  blt   s3, t3, 1b
  bnez  s0, fs                        # hart 0 checks once the last round is in
3:
  ld    t0, 0(s2)
  bnez  t0, 3b
  fence rw, rw
  ld    t1, 64(s2)
  li    t2, ROUNDS
  mul   t2, t2, s1
  li    a0, 1
  bne   t1, t2, fail

  # ---- 2. false sharing: my dword at shared+128 + 8 * hart (one line)
fs:
  slli  t0, s0, 3
  addi  t0, t0, 128
  add   s4, s2, t0
  li    s3, 0
4:
  ld    t1, 0(s4)
  addi  t1, t1, 1
  sd    t1, 0(s4)
  addi  s3, s3, 1
  li    t3, INC
  blt   s3, t3, 4b
  fence rw, rw
  ld    t1, 0(s4)
  li    a0, 2
  li    t3, INC
  bne   t1, t3, fail

  # ---- 3. cross reads: array of hart h at arrays + h * 4096, value i * 16 + h
  la    s5, arrays
  slli  t0, s0, 12
  add   s6, s5, t0
  li    t1, 0
5:
  slli  t2, t1, 4
  add   t2, t2, s0
  slli  t3, t1, 3
  add   t3, t3, s6
  sd    t2, 0(t3)
  addi  t1, t1, 1
  li    t4, AW
  blt   t1, t4, 5b
  fence rw, rw
  # barrier: a second turn ring (shared+192), everybody passes once, then
  # waits until the turn has gone round (turn2 counts up to NHARTS)
6:
  ld    t0, 192(s2)
  bne   t0, s0, 6b
  fence rw, rw
  addi  t0, s0, 1
  sd    t0, 192(s2)
7:
  ld    t0, 192(s2)
  bne   t0, s1, 7b
  fence rw, rw
  li    s7, 0                         # hart whose array is checked
8:
  slli  t0, s7, 12
  add   s6, s5, t0
  li    t1, 0
9:
  slli  t3, t1, 3
  add   t3, t3, s6
  ld    t2, 0(t3)
  slli  t4, t1, 4
  add   t4, t4, s7
  li    a0, 3
  bne   t2, t4, fail
  addi  t1, t1, 1
  li    t4, AW
  blt   t1, t4, 9b
  addi  s7, s7, 1
  blt   s7, s1, 8b

  li    t0, TEST
  li    t1, 0x5555
  sw    t1, 0(t0)
10:
  j     10b

fail:
  slli  a0, a0, 16
  li    t1, 0x3333
  or    a0, a0, t1
  li    t0, TEST
  sw    a0, 0(t0)
11:
  j     11b

  .data
  .align 3
nharts:
  .dword NHARTS
  .align 6
shared:
  .space 256
  .align 12
arrays:
  .space 4096 * 8
