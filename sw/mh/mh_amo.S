# Atomics across harts (multicore M4).  NHARTS built in.
#   1. amoadd.d: every hart adds 1 to a shared counter K times
#   2. LR/SC spinlock guarding a plain load / add / store increment
#   3. amoswap.d spinlock (acquire / release ordering bits) guarding another
# After an amoadd barrier, hart 0 checks all three counters == K * NHARTS.
# Result per hart on the sifive,test0 device.  Build: scripts/build_mh.sh.
#define TEST    0x100000
#define K       100
  .section .text.init
  .globl rvtest_entry_point
rvtest_entry_point:
  csrr  s0, mhartid
  la    t0, nharts
  ld    s1, 0(t0)
  la    s2, shared            # +0 c1, +64 lock1, +128 c2, +192 lock2, +256 c3, +320 barrier

  # ---- 1. amoadd
  li    s3, K
  li    t1, 1
1:
  amoadd.d zero, t1, (s2)
  addi  s3, s3, -1
  bnez  s3, 1b

  # ---- 2. LR/SC lock around a plain increment of c2
  li    s3, K
2:
  addi  t2, s2, 64
3:
  lr.d.aq t0, (t2)            # acquire: wait until free, then take it
  bnez  t0, 3b
  li    t3, 1
  sc.d  t4, t3, (t2)
  bnez  t4, 3b
  ld    t5, 128(s2)
  addi  t5, t5, 1
  sd    t5, 128(s2)
  amoswap.d.rl zero, zero, (t2)   # release
  addi  s3, s3, -1
  bnez  s3, 2b

  # ---- 3. amoswap lock around a plain increment of c3
  li    s3, K
4:
  addi  t2, s2, 192
  li    t3, 1
5:
  amoswap.d.aq t0, t3, (t2)
  bnez  t0, 5b
  ld    t5, 256(s2)
  addi  t5, t5, 1
  sd    t5, 256(s2)
  fence rw, w
  sd    zero, 0(t2)            # release
  addi  s3, s3, -1
  bnez  s3, 4b

  # ---- barrier and check
  li    t1, 1
  addi  t2, s2, 320
  amoadd.d zero, t1, (t2)
6:
  ld    t0, 320(s2)
  bne   t0, s1, 6b
  fence rw, rw
  bnez  s0, pass
  li    t6, K
  mul   t6, t6, s1
  ld    t0, 0(s2)
  li    a0, 1
  bne   t0, t6, fail
  ld    t0, 128(s2)
  li    a0, 2
  bne   t0, t6, fail
  ld    t0, 256(s2)
  li    a0, 3
  bne   t0, t6, fail
pass:
  li    t0, TEST
  li    t1, 0x5555
  sw    t1, 0(t0)
7:
  j     7b
fail:
  slli  a0, a0, 16
  li    t1, 0x3333
  or    a0, a0, t1
  li    t0, TEST
  sw    a0, 0(t0)
8:
  j     8b

  .data
  .align 3
nharts:
  .dword NHARTS
  .align 6
shared:
  .space 384
