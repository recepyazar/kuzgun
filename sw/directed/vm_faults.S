# Sv39 corner cases (meant for lock-step co-simulation: +cosim checks every
# trap's cause / epc / tval against Spike; the test itself only reaches them).
#   VA 0x80000000  1 GiB page, identity, S (code and data run from here)
#   VA 0x40000000  2 MiB leaf with a misaligned PPN      -> page fault
#   VA 0x40200000  non-leaf PTE pointing outside DRAM    -> access fault
#   VA 0x40400000  4 KiB execute-only page (S)           -> load PF unless MXR
#   VA 0x40401000  4 KiB user RWX page holding user code -> S fetch PF, U runs
#   VA 0x40402000  4 KiB leaf with reserved bits set     -> page fault
# All traps go to M mode, which logs the cause and either skips the
# instruction or, for fetch faults and ecalls, resumes at s11 in M mode.
#define PTE_V 0x01
#define PTE_R 0x02
#define PTE_W 0x04
#define PTE_X 0x08
#define PTE_U 0x10
#define PTE_A 0x40
#define PTE_D 0x80
#define LEAF (PTE_V | PTE_A | PTE_D)

  .section .text.init
  .globl rvtest_entry_point
rvtest_entry_point:
  la    t0, mtrap
  csrw  mtvec, t0
  la    s10, log
  # ---- page tables ----
  la    s0, pt_root
  la    s1, pt_l1
  la    s2, pt_l0
  # root[2]: 1 GiB identity page at 0x80000000, S, RWX
  li    t0, (0x80000000 >> 12) << 10
  ori   t0, t0, LEAF | PTE_R | PTE_W | PTE_X
  sd    t0, 16(s0)
  # root[1] -> pt_l1
  srli  t0, s1, 12
  slli  t0, t0, 10
  ori   t0, t0, PTE_V
  sd    t0, 8(s0)
  # pt_l1[0]: 2 MiB leaf, PPN not 2 MiB aligned
  li    t0, ((0x80000000 >> 12) + 1) << 10
  ori   t0, t0, LEAF | PTE_R | PTE_W
  sd    t0, 0(s1)
  # pt_l1[1]: non-leaf pointing to physical page 0 (no memory there)
  li    t0, PTE_V
  sd    t0, 8(s1)
  # pt_l1[2] -> pt_l0
  srli  t0, s2, 12
  slli  t0, t0, 10
  ori   t0, t0, PTE_V
  sd    t0, 16(s1)
  # pt_l0[0]: execute-only page (backed by data_x)
  la    t1, data_x
  srli  t0, t1, 12
  slli  t0, t0, 10
  ori   t0, t0, LEAF | PTE_X
  sd    t0, 0(s2)
  # pt_l0[1]: user RWX page holding user_code
  la    t1, user_page
  srli  t0, t1, 12
  slli  t0, t0, 10
  ori   t0, t0, LEAF | PTE_R | PTE_W | PTE_X | PTE_U
  sd    t0, 8(s2)
  # pt_l0[2]: reserved bits 60:54 set
  la    t1, data_x
  srli  t0, t1, 12
  slli  t0, t0, 10
  ori   t0, t0, LEAF | PTE_R | PTE_W
  li    t1, 1
  slli  t1, t1, 58
  or    t0, t0, t1
  sd    t0, 16(s2)
  # copy user_code into user_page
  la    t0, user_code
  la    t1, user_page
  la    t2, user_code_end
1:ld    t3, 0(t0)
  sd    t3, 0(t1)
  addi  t0, t0, 8
  addi  t1, t1, 8
  bltu  t0, t2, 1b
  fence.i
  # satp: Sv39, root
  srli  t0, s0, 12
  li    t1, 8
  slli  t1, t1, 60
  or    t0, t0, t1
  csrw  satp, t0
  sfence.vma

  # ---- 1: S-mode loads/stores through the four mappings ----
  la    s11, 2f
  la    t0, s_loads
  li    a7, 1                 # next mode: S
  j     enter
2:
  # ---- 2: the same with MXR set ----
  li    t0, 1 << 19
  csrs  mstatus, t0
  la    s11, 3f
  la    t0, s_loads
  li    a7, 1
  j     enter
3:
  li    t0, 1 << 19
  csrc  mstatus, t0
  # ---- 3: S-mode fetch from the user page ----
  la    s11, 4f
  li    t0, 0x40401000
  li    a7, 1
  j     enter
4:
  # ---- 4: U-mode code on the user page, which jumps into an S page ----
  la    s11, 5f
  li    t0, 0x40401000
  li    a7, 0
  j     enter
5:
  # ---- 5: S-mode fetch from the misaligned superpage ----
  la    s11, 6f
  li    t0, 0x40000000
  li    a7, 1
  j     enter
6:
  csrw  satp, zero
  sfence.vma
  li    a0, 1
  la    t0, tohost
  sd    a0, 0(t0)
7:j     7b

# enter mode a7 (0 = U, 1 = S) at t0; return to M mode at s11
enter:
  csrw  mepc, t0
  li    t1, 3 << 11
  csrc  mstatus, t1
  slli  t1, a7, 11
  csrs  mstatus, t1
  mret

s_loads:
  li    t0, 0x40000000
  ld    t1, 0(t0)             # misaligned superpage: load PF
  sd    t1, 8(t0)             # store PF
  li    t0, 0x40200000
  ld    t1, 0(t0)             # PTE outside memory: load access fault
  li    t0, 0x40400000
  ld    t1, 0(t0)             # execute-only: PF without MXR, ok with MXR
  sd    t1, 0(t0)             # store PF either way
  li    t0, 0x40402000
  lw    t1, 4(t0)             # reserved PTE bits: PF
  li    t0, 0x40401000
  ld    t1, 0(t0)             # user page from S without SUM: PF
  ecall

  .align 3
user_code:                    # copied to VA 0x40401000 (user page)
  li    t0, 0x40401000
  ld    t1, 0(t0)             # user load from its own page
  addi  t1, t1, 1
  sd    t1, 0x7f8(t0)         # (away from the code on this page)
  li    t0, 0x80000000
  jr    t0                    # fetch from an S page: instruction PF
  .align 3
user_code_end:

# ---- M-mode trap handler ----
  .align 4
mtrap:
  csrr  t5, mcause
  sd    t5, 0(s10)
  csrr  t6, mtval
  sd    t6, 8(s10)
  addi  s10, s10, 16
  li    t6, 8
  beq   t5, t6, resume        # ecall from U
  li    t6, 9
  beq   t5, t6, resume        # ecall from S
  li    t6, 12
  beq   t5, t6, resume        # instruction page fault
  li    t6, 1
  beq   t5, t6, resume        # instruction access fault
  # skip the faulting instruction (code is identity mapped)
  csrr  t5, mepc
  lhu   t6, 0(t5)
  andi  t6, t6, 3
  addi  t5, t5, 2
  li    t4, 3
  bne   t6, t4, 1f
  addi  t5, t5, 2
1:csrw  mepc, t5
  mret
resume:
  li    t5, 3 << 11
  csrs  mstatus, t5           # back to M
  csrw  mepc, s11
  mret

  .data
  .align 12
pt_root: .zero 4096
pt_l1:   .zero 4096
pt_l0:   .zero 4096
data_x:  .dword 0x1122334455667788
  .zero 4088
user_page: .zero 4096
log:     .zero 1024
  .pushsection .tohost, "aw", @progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .globl fromhost
fromhost: .dword 0
  .popsection
