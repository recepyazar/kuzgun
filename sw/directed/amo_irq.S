# AMOs under a stream of timer interrupts.
# The machine timer fires about every mtime tick; the main loop does
# amoadd.w / amoadd.d and checks that each returns the previous value, so an
# AMO whose memory update happens but which is then interrupted and executed
# again (applied twice) is caught at once.  Result in tohost: 1 = pass,
# (iteration + 2) << 1 | 1 = fail.
# Build: see scripts/build_directed.sh.  Run with a slow memory system to
# widen the window, e.g. +mem-lat=300 +mem-ii=16.
#define N 20000
  .section .text.init
  .globl rvtest_entry_point
rvtest_entry_point:
  la    t0, trap
  csrw  mtvec, t0
  li    s0, 0x2000000
  li    t1, 0x4000
  add   s1, s0, t1            # mtimecmp
  li    t1, 0xbff8
  add   s2, s0, t1            # mtime
  ld    t0, 0(s2)
  addi  t0, t0, 1
  sd    t0, 0(s1)
  li    t0, 0x80              # MTIE
  csrs  mie, t0
  csrsi mstatus, 8            # MIE
  la    s3, counter_w
  la    s6, counter_d
  li    s4, N
  li    s5, 0                 # expected old value
  li    s7, 0                 # interrupts taken
  li    t2, 1
loop:
  amoadd.w t3, t2, (s3)
  bne   t3, s5, fail
  amoadd.d t4, t2, (s6)
  bne   t4, s5, fail
  addi  s5, s5, 1
  blt   s5, s4, loop
  csrci mstatus, 8
  lw    t0, 0(s3)
  bne   t0, s4, fail
  ld    t0, 0(s6)
  bne   t0, s4, fail
  beqz  s7, fail              # the test is only meaningful if interrupts came
  li    a0, 1
  j     done
fail:
  addi  a0, s5, 2
  slli  a0, a0, 1
  ori   a0, a0, 1
done:
  la    t0, tohost
  sd    a0, 0(t0)
  j     done

  .align 4
trap:
  ld    a1, 0(s2)
  addi  a1, a1, 1
  sd    a1, 0(s1)             # next interrupt one tick from now
  addi  s7, s7, 1
  mret

  .data
  .align 6
counter_w: .word 0
  .align 6
counter_d: .dword 0
  .pushsection .tohost, "aw", @progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .globl fromhost
fromhost: .dword 0
  .popsection
