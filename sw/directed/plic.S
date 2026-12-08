# PLIC + UART interrupts (self-checking; result in tohost).
# Source 1 is the UART; its THR-empty interrupt (IER bit 1) is raised by
# software, so no input is needed.  Hart 0, context 0 (M) and 1 (S).
#   1. M: priority 1, enabled, threshold 0 -> machine external interrupt;
#      the handler claims (id 1), reads IIR (0xC2, clears THRE), turns the
#      UART interrupt off and completes
#   2. threshold 1 masks the priority-1 source (pending, MEIP stays 0);
#      threshold 0 lets it through
#   3. S: SEI delegated, context 1 enabled -> supervisor external interrupt
#      handled in S mode the same way, then ecall back to M
# A build without a PLIC (pending register reads 0) fails at check 1.
#define PLIC      0x0c000000
#define PRIO1     (PLIC + 0x4)
#define PENDING   (PLIC + 0x1000)
#define EN_M      (PLIC + 0x2000)
#define EN_S      (PLIC + 0x2080)
#define THR_M     (PLIC + 0x200000)
#define CLAIM_M   (PLIC + 0x200004)
#define THR_S     (PLIC + 0x201000)
#define CLAIM_S   (PLIC + 0x201004)
#define UART      0x10000000

  .section .text.init
  .globl rvtest_entry_point
rvtest_entry_point:
  li    s1, 0                    # external interrupts taken
  li    s2, 0                    # last claimed id
  li    s3, 0                    # last IIR seen by a handler
  la    t0, mtrap
  csrw  mtvec, t0
  # PLIC: source 1 priority 1, enabled for context 0, threshold 0
  li    t0, PRIO1
  li    t1, 1
  sw    t1, 0(t0)
  li    t0, EN_M
  li    t1, 2
  sw    t1, 0(t0)
  li    t0, THR_M
  sw    zero, 0(t0)
  # ---- 1. M-mode external interrupt
  li    t0, UART
  li    t1, 2
  sb    t1, 1(t0)                # IER: THR empty
  li    a0, 1
  li    t0, PENDING
  li    t2, 100
1:lw    t1, 0(t0)
  andi  t1, t1, 2
  bnez  t1, 2f
  addi  t2, t2, -1
  bnez  t2, 1b
  j     fail                     # source 1 never pended
2:li    t0, 1 << 11
  csrs  mie, t0
  csrsi mstatus, 8
  li    t2, 100                  # the interrupt arrives within a few instructions
3:addi  t2, t2, -1
  bnez  t2, 3b
  csrci mstatus, 8
  li    a0, 2
  li    t0, 1
  bne   s1, t0, fail
  li    a0, 3
  bne   s2, t0, fail             # claimed id 1
  li    a0, 4
  li    t0, 0xc2
  bne   s3, t0, fail             # IIR: THR empty
  li    a0, 5
  li    t0, PENDING
  lw    t1, 0(t0)
  bnez  t1, fail                 # nothing pending any more
  # ---- 2. threshold
  li    t0, THR_M
  li    t1, 1
  sw    t1, 0(t0)
  li    t0, UART
  li    t1, 2
  sb    t1, 1(t0)                # THRE again (pends: source line high)
  li    t0, PENDING
  li    t2, 100
1:lw    t1, 0(t0)
  andi  t1, t1, 2
  bnez  t1, 2f
  addi  t2, t2, -1
  bnez  t2, 1b
  li    a0, 6
  j     fail
2:csrsi mstatus, 8
  li    t2, 50
3:addi  t2, t2, -1
  bnez  t2, 3b
  csrci mstatus, 8
  li    a0, 7
  li    t0, 1
  bne   s1, t0, fail             # masked by the threshold
  csrr  t1, mip
  srli  t1, t1, 11
  andi  t1, t1, 1
  li    a0, 8
  bnez  t1, fail                 # MEIP low
  li    t0, THR_M
  sw    zero, 0(t0)
  csrsi mstatus, 8
  li    t2, 100
3:addi  t2, t2, -1
  bnez  t2, 3b
  csrci mstatus, 8
  li    a0, 9
  li    t0, 2
  bne   s1, t0, fail
  # ---- 3. S-mode external interrupt through context 1
  li    t0, 1 << 11
  csrc  mie, t0
  li    t0, EN_M
  sw    zero, 0(t0)
  li    t0, EN_S
  li    t1, 2
  sw    t1, 0(t0)
  li    t0, THR_S
  sw    zero, 0(t0)
  li    t0, 1 << 9
  csrs  mideleg, t0
  csrs  mie, t0                  # SEIE
  la    t0, strap
  csrw  stvec, t0
  la    t0, smode
  csrw  mepc, t0
  li    t0, 3 << 11
  csrc  mstatus, t0
  li    t0, 1 << 11              # MPP = S
  csrs  mstatus, t0
  mret
smode:
  csrsi sstatus, 2               # SIE
  li    t0, UART
  li    t1, 2
  sb    t1, 1(t0)                # IER: THR empty
  li    t2, 200
3:addi  t2, t2, -1
  bnez  t2, 3b
  csrci sstatus, 2
  ecall                          # back to M (cause 9)

check_s:                         # M mode
  li    a0, 10
  li    t0, 3
  bne   s1, t0, fail
  li    a0, 11
  li    t0, 1
  bne   s2, t0, fail
  li    a0, 12
  li    t0, 0xc2
  bne   s3, t0, fail
  li    a0, 0
  j     done
fail:
done:
  slli  a0, a0, 1
  ori   a0, a0, 1
  la    t0, tohost
1:sd    a0, 0(t0)
  j     1b

  .align 2
mtrap:
  csrr  t5, mcause
  li    t6, 9                    # ecall from S: the S part is over
  beq   t5, t6, from_s
  li    t6, (1 << 63) | 11       # machine external interrupt
  bne   t5, t6, bad
  li    t5, CLAIM_M
  lw    s2, 0(t5)
  li    t6, UART
  lbu   s3, 2(t6)                # IIR (clears THRE)
  sb    zero, 1(t6)              # IER off
  sw    s2, 0(t5)                # complete
  addi  s1, s1, 1
  mret
bad:
  li    a0, 13
  j     fail
from_s:
  li    t6, 3 << 11              # stay in M after the check
  csrs  mstatus, t6
  la    t6, check_s
  csrw  mepc, t6
  mret

  .align 2
strap:
  csrr  t5, scause
  li    t6, (1 << 63) | 9        # supervisor external interrupt
  bne   t5, t6, sbad
  li    t5, CLAIM_S
  lw    s2, 0(t5)
  li    t6, UART
  lbu   s3, 2(t6)
  sb    zero, 1(t6)
  sw    s2, 0(t5)
  addi  s1, s1, 1
  sret
sbad:
  li    a0, 14
  ecall

  .data
  .pushsection .tohost, "aw", @progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .popsection
