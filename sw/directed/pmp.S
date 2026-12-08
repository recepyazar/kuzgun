# PMP: allowed and denied accesses (self-checking; result in tohost).
# Needs PMP entries; a build without PMP (pmpaddr0 reads back 0) passes at
# once.  Run with +cosim: Spike gets the same number of PMP entries.
#   entry 0  OFF (its pmpaddr is the bottom of entry 1)
#   entry 1  TOR   [rw_lo, rw_hi)                   R W  one writable buffer
#   entry 2  NA4   mlock, locked (L), no permissions:  M mode denied too
#   entry 3  NAPOT 0x80000000..0x8001ffff           R X  code and data
# S mode then:
#   1. loads / stores to the buffer pass
#   2. a store to read-only data -> store access fault (7)
#   3. a load outside every entry -> load access fault (5)
#   4. a jump outside every entry -> instruction access fault (1)
# M mode: a load of 'mlock' -> load access fault (locked entry).
# The trap handler counts faults per cause and skips the instruction (or
# returns to 'after_jump' for the instruction fault).
  .section .text.init
  .globl rvtest_entry_point
rvtest_entry_point:
  li    s1, 0                    # instruction access faults
  li    s5, 0                    # load access faults
  li    s7, 0                    # store access faults
  la    t0, trap
  csrw  mtvec, t0
  # PMP present?
  li    t0, -1
  csrw  pmpaddr0, t0
  csrr  t1, pmpaddr0
  beqz  t1, pass
  csrw  pmpaddr0, zero
  # entry 0: TOR [rw_lo, rw_hi) RW  (TOR bottom = 0 for entry 0, so use
  # entry 1 as TOR with pmpaddr0 = rw_lo as its bottom; entry 0 OFF)
  la    t0, rw_lo
  srli  t0, t0, 2
  csrw  pmpaddr0, t0
  la    t0, rw_hi
  srli  t0, t0, 2
  csrw  pmpaddr1, t0
  # entry 2: locked NA4 over mlock, no permissions
  la    t0, mlock
  srli  t0, t0, 2
  csrw  pmpaddr2, t0
  # entry 3: NAPOT over 0x80000000..0x8001ffff (128 KiB), R X
  li    t0, 0x80000000 >> 2
  li    t1, (0x20000 >> 3) - 1
  or    t0, t0, t1
  csrw  pmpaddr3, t0
  # cfg: e0 OFF, e1 TOR|R|W (0x0b), e2 L|NA4 (0x90), e3 NAPOT|R|X (0x1d)
  li    t0, 0x1d900b00
  csrw  pmpcfg0, t0
  csrr  t1, pmpcfg0
  li    a0, 2
  bne   t0, t1, fail
  # ---- M mode: locked entry applies
  la    t0, mlock
  ld    t1, 0(t0)
  li    a0, 3
  li    t2, 1
  bne   s5, t2, fail             # one load fault so far
  # ---- drop to S mode
  la    t0, smode
  csrw  mepc, t0
  li    t0, 3 << 11
  csrc  mstatus, t0
  li    t0, 1 << 11              # MPP = S
  csrs  mstatus, t0
  mret
smode:
  la    t0, rw_lo
  li    t1, 0x1234
  sd    t1, 0(t0)                # allowed
  ld    t2, 0(t0)
  li    a0, 4
  bne   t1, t2, sfail
  la    t0, rodata
  sd    t1, 0(t0)                # store to R-only: fault 7
  ld    t2, 0(t0)                # load is fine
  li    t0, 0x80100000           # outside every entry
  ld    t2, 0(t0)                # fault 5
  la    ra, after_jump
  jr    t0                       # fault 1 (handler returns to after_jump)
after_jump:
  ecall                          # back to M (cause 9)
sfail:
  ecall

pass:
  li    a0, 0
  j     done
check:                           # M mode after the S part
  li    a0, 5
  li    t0, 2
  bne   s5, t0, fail             # load faults: M lock + S outside
  li    a0, 6
  li    t0, 1
  bne   s7, t0, fail             # store faults
  li    a0, 7
  bne   s1, t0, fail             # instruction faults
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
trap:
  csrr  t5, mcause
  li    t6, 9                    # ecall from S: the S part is over
  beq   t5, t6, from_s
  li    t6, 5
  bne   t5, t6, 2f
  addi  s5, s5, 1
  j     skip
2:li    t6, 7
  bne   t5, t6, 3f
  addi  s7, s7, 1
  j     skip
3:li    t6, 1
  bne   t5, t6, 4f
  addi  s1, s1, 1
  la    t6, after_jump
  csrw  mepc, t6
  mret
4:li    a0, 8                    # unexpected trap
  j     fail
skip:
  csrr  t6, mepc
  addi  t6, t6, 4
  csrw  mepc, t6
  mret
from_s:
  li    t6, 3 << 11              # stay in M after the check
  csrs  mstatus, t6
  la    t6, check
  csrw  mepc, t6
  mret

  .data
  .align 4
rodata:
  .dword 0x5555
  .align 6
rw_lo:
  .space 64
rw_hi:
  .align 4
mlock:
  .dword 0x7777
  .pushsection .tohost, "aw", @progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .popsection
