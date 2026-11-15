# Software interrupts, interrupt priority and WFI permission (meant for
# lock-step co-simulation, which checks every trap against Spike).
#   1. MSIP through the CLINT, taken in M mode
#   2. MSIP and MTIP pending together, enabled at once: MSIP is taken first
#   3. SSIP set by M mode, delegated, taken in S mode
#   4. WFI in S mode with mstatus.TW = 1: illegal instruction
#   5. WFI in U mode: illegal instruction
#define CLINT 0x2000000
  .section .text.init
  .globl rvtest_entry_point
rvtest_entry_point:
  la    t0, mtrap
  csrw  mtvec, t0
  la    t0, strap
  csrw  stvec, t0
  la    s10, log
  li    s0, CLINT             # msip
  li    t0, 0x4000
  add   s1, s0, t0            # mtimecmp
  li    t0, 0xbff8
  add   s2, s0, t0            # mtime
  li    t0, -1
  sd    t0, 0(s1)             # no timer interrupt yet

  # ---- 1: MSIP ----
  li    t0, 1 << 3            # MSIE
  csrs  mie, t0
  csrsi mstatus, 8            # MIE
  li    t0, 1
  sw    t0, 0(s0)             # raise msip
1:lw    t1, 0(s0)
  bnez  t1, 1b                # the handler clears it
  csrci mstatus, 8

  # ---- 2: MSIP + MTIP pending, then enabled together ----
  li    t0, 1
  sw    t0, 0(s0)
  sd    zero, 0(s1)           # mtimecmp = 0: MTIP
  li    t0, (1 << 3) | (1 << 7)
  csrs  mie, t0
  fence
2:csrr  t1, mip
  andi  t1, t1, 0x88
  li    t2, 0x88
  bne   t1, t2, 2b            # wait until both are pending
  csrsi mstatus, 8            # both enabled now: MSIP (3) must come first
  nop
  nop
3:csrr  t1, mip
  andi  t1, t1, 0x88
  bnez  t1, 3b
  csrci mstatus, 8
  li    t0, (1 << 3) | (1 << 7)
  csrc  mie, t0

  # ---- 3: SSIP delegated to S ----
  li    t0, 1 << 1
  csrs  mideleg, t0
  csrs  mie, t0               # SSIE
  la    s11, 4f
  la    t0, s_ssip
  li    a7, 1
  j     enter
4:
  # ---- 4: WFI in S with TW ----
  li    t0, 1 << 21           # TW
  csrs  mstatus, t0
  la    s11, 5f
  la    t0, s_wfi
  li    a7, 1
  j     enter
5:
  li    t0, 1 << 21
  csrc  mstatus, t0
  # ---- 5: WFI in U ----
  la    s11, 6f
  la    t0, s_wfi
  li    a7, 0
  j     enter
6:
  li    a0, 1
  la    t0, tohost
  sd    a0, 0(t0)
7:j     7b

enter:                        # mode a7 (0 U, 1 S) at t0, back to M at s11
  csrw  mepc, t0
  li    t1, 3 << 11
  csrc  mstatus, t1
  slli  t1, a7, 11
  csrs  mstatus, t1
  mret

s_ssip:
  csrsi sstatus, 2            # SIE
  csrsi sip, 2                # S software interrupt from S itself
  nop
  nop
  csrr  t1, sip
  ecall
s_wfi:
  wfi
  ecall

  .align 4
mtrap:
  csrr  t5, mcause
  sd    t5, 0(s10)
  addi  s10, s10, 8
  bltz  t5, m_irq
  li    t6, 8
  beq   t5, t6, resume
  li    t6, 9
  beq   t5, t6, resume
  csrr  t5, mepc              # skip the instruction (illegal WFI)
  addi  t5, t5, 4
  csrw  mepc, t5
  mret
m_irq:
  slli  t5, t5, 1
  srli  t5, t5, 1
  li    t6, 3
  bne   t5, t6, 1f
  sw    zero, 0(s0)           # clear msip
  mret
1:li    t6, -1
  sd    t6, 0(s1)             # timer off
  mret
resume:
  li    t5, 3 << 11
  csrs  mstatus, t5
  csrw  mepc, s11
  mret

  .align 4
strap:
  csrr  t5, scause
  sd    t5, 0(s10)
  addi  s10, s10, 8
  csrci sip, 2                # clear SSIP
  sret

  .data
  .align 6
log: .zero 512
  .pushsection .tohost, "aw", @progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .globl fromhost
fromhost: .dword 0
  .popsection
