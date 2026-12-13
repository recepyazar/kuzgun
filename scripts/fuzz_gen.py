#!/usr/bin/env python3
"""Random program generator for lock-step fuzzing (+cosim checks everything,
so programs do not check themselves).

A program boots in M mode, optionally switches on Sv39 (one identity 1 GiB
page) and drops to S or U mode, enables a randomly re-armed machine timer,
and runs a long random body: integer / M / B / FP ops, loads, stores and
AMOs / LR-SC on a few hot addresses (aliasing), forward branches, bounded
loops, indirect jumps, CSR accesses, fences, and traps (ecall, illegal
instruction, misaligned access) that the M-mode handler skips.  The body
always terminates.

usage: scripts/fuzz_gen.py <seed> <out.S> [n_ops]
"""
import random
import sys

R = None
# x3 (gp) loop counter, x4 (tp) data base, x27 (s11) timer period, x28 (t3)
# AMO / LR-SC address, x30 (t5) and x31 (t6) handler, x2 (sp) unused: none of
# them is a random destination
REGS = [r for r in range(1, 30) if r not in (2, 3, 4, 27, 28)]
FREGS = list(range(32))
HOT = 24            # hot dwords (aliasing)
DATA = 2048         # bytes addressable from tp with a 12-bit offset


def x():
    return f"x{R.choice(REGS)}"


def f():
    return f"f{R.choice(FREGS)}"


def imm12():
    return R.choice([0, 1, -1, 2047, -2048, R.randint(-2048, 2047), R.randint(-16, 16)])


def off(size, misalign=False):
    if R.random() < 0.8:
        o = R.randrange(HOT) * 8
    else:
        o = R.randrange(DATA // size) * size
    if misalign:
        o += R.choice([1, 2, 3, 5, 7]) % size or 1
    return min(o, DATA - 8)


INT_R = "add sub and or xor sll srl sra slt sltu addw subw sllw srlw sraw".split()
INT_I = "addi andi ori xori slti sltiu addiw".split()
SHIFT_I = "slli srli srai".split()
SHIFT_IW = "slliw srliw sraiw".split()
MUL = "mul mulh mulhu mulhsu mulw div divu rem remu divw divuw remw remuw".split()
B_R = "sh1add sh2add sh3add add.uw sh1add.uw andn orn xnor max maxu min minu rol ror rolw rorw bclr bext binv bset".split()
B_U = "clz ctz cpop clzw ctzw cpopw sext.b sext.h zext.h rev8 orc.b".split()
B_I = "bclri bexti binvi bseti rori".split()
FP_R = "fadd.d fsub.d fmul.d fdiv.d fmin.d fmax.d fsgnj.d fsgnjn.d fsgnjx.d fadd.s fsub.s fmul.s fdiv.s fmin.s fmax.s fsgnj.s".split()
FP_R4 = "fmadd.d fmsub.d fnmadd.d fnmsub.d fmadd.s fnmsub.s".split()
FP_CMP = "feq.d flt.d fle.d feq.s flt.s fle.s".split()
FP_U = "fsqrt.d fsqrt.s fcvt.s.d fcvt.d.s".split()
FP_TOI = "fcvt.w.d fcvt.l.d fcvt.wu.d fcvt.lu.d fcvt.w.s fcvt.l.s fclass.d fclass.s fmv.x.d fmv.x.w".split()
FP_FROMI = "fcvt.d.w fcvt.d.l fcvt.d.lu fcvt.s.w fcvt.s.l fmv.d.x fmv.w.x".split()
LOADS = [("lb", 1), ("lbu", 1), ("lh", 2), ("lhu", 2), ("lw", 4), ("lwu", 4), ("ld", 8)]
STORES = [("sb", 1), ("sh", 2), ("sw", 4), ("sd", 8)]
AMOS = "amoadd amoswap amoxor amoand amoor amomin amomax amominu amomaxu".split()
BR = "beq bne blt bge bltu bgeu".split()
CSRS = ["cycle", "instret", "time", "fcsr", "frm", "fflags", "sscratch"]


class Gen:
    def __init__(self, seed, mode):
        self.out = []
        self.lbl = 0
        self.mode = mode

    def label(self):
        self.lbl += 1
        return f".L{self.lbl}"

    def e(self, s):
        self.out.append("  " + s)

    def op(self, depth=0):
        k = R.random()
        if k < 0.20:
            self.e(f"{R.choice(INT_R)} {x()}, {x()}, {x()}")
        elif k < 0.30:
            self.e(f"{R.choice(INT_I)} {x()}, {x()}, {imm12()}")
        elif k < 0.34:
            if R.random() < 0.5:
                self.e(f"{R.choice(SHIFT_I)} {x()}, {x()}, {R.randrange(64)}")
            else:
                self.e(f"{R.choice(SHIFT_IW)} {x()}, {x()}, {R.randrange(32)}")
        elif k < 0.36:
            self.e(f"lui {x()}, {R.randrange(1 << 20)}")
        elif k < 0.42:
            self.e(f"{R.choice(MUL)} {x()}, {x()}, {x()}")
        elif k < 0.47:
            r = R.random()
            if r < 0.5:
                self.e(f"{R.choice(B_R)} {x()}, {x()}, {x()}")
            elif r < 0.8:
                self.e(f"{R.choice(B_U)} {x()}, {x()}")
            else:
                self.e(f"{R.choice(B_I)} {x()}, {x()}, {R.randrange(64)}")
        elif k < 0.60:
            n, sz = R.choice(LOADS)
            mis = R.random() < 0.02 and sz > 1
            self.e(f"{n} {x()}, {off(sz, mis)}(tp)")
        elif k < 0.70:
            n, sz = R.choice(STORES)
            mis = R.random() < 0.02 and sz > 1
            self.e(f"{n} {x()}, {off(sz, mis)}(tp)")
        elif k < 0.75:
            w = R.choice(["w", "d"])
            sz = 4 if w == "w" else 8
            o = off(sz)
            self.e(f"addi x28, tp, {o}")
            self.e(f"{R.choice(AMOS)}.{w}{R.choice(['', '.aq', '.rl', '.aqrl'])} {x()}, {x()}, (x28)")
        elif k < 0.77:
            w = R.choice(["w", "d"])
            o = off(4 if w == "w" else 8)
            r1, r2 = x(), x()
            self.e(f"addi x28, tp, {o}")
            self.e(f"lr.{w} {r1}, (x28)")
            for _ in range(R.randint(0, 3)):
                self.e(f"addi {x()}, {r1}, {imm12()}")
            self.e(f"sc.{w} {r2}, {x()}, (x28)")
        elif k < 0.85:
            r = R.random()
            if r < 0.4:
                self.e(f"{R.choice(FP_R)} {f()}, {f()}, {f()}")
            elif r < 0.5:
                self.e(f"{R.choice(FP_R4)} {f()}, {f()}, {f()}, {f()}")
            elif r < 0.6:
                self.e(f"{R.choice(FP_CMP)} {x()}, {f()}, {f()}")
            elif r < 0.65:
                self.e(f"{R.choice(FP_U)} {f()}, {f()}")
            elif r < 0.75:
                self.e(f"{R.choice(FP_TOI)} {x()}, {f()}")
            elif r < 0.85:
                self.e(f"{R.choice(FP_FROMI)} {f()}, {x()}")
            elif r < 0.93:
                self.e(f"fld {f()}, {off(8)}(tp)")
            else:
                self.e(f"fsd {f()}, {off(8)}(tp)")
        elif k < 0.91 and depth < 2:
            # forward branch over a few ops
            l = self.label()
            self.e(f"{R.choice(BR)} {x()}, {x()}, {l}")
            for _ in range(R.randint(1, 6)):
                self.op(depth + 1)
            self.out.append(f"{l}:")
        elif k < 0.93 and depth == 0:
            # bounded loop (gp is reserved for it)
            l = self.label()
            self.e(f"li gp, {R.randint(1, 12)}")
            self.out.append(f"{l}:")
            for _ in range(R.randint(2, 10)):
                self.op(depth + 1)
            self.e("addi gp, gp, -1")
            self.e(f"bnez gp, {l}")
        elif k < 0.945 and depth < 2:
            # indirect jump forward
            l = self.label()
            r = x()
            self.e(f"la {r}, {l}")
            self.e(f"jalr {x()}, 0({r})")
            for _ in range(R.randint(0, 3)):
                self.op(depth + 1)
            self.out.append(f"{l}:")
        elif k < 0.96:
            c = R.choice(CSRS)
            if c in ("fcsr", "frm", "fflags", "sscratch") and R.random() < 0.5 and not (c == "sscratch" and self.mode == "u"):
                self.e(f"csrw {c}, {x()}")
            elif not (c == "sscratch" and self.mode == "u"):
                self.e(f"csrr {x()}, {c}")
        elif k < 0.97:
            self.e(R.choice(["fence", "fence rw, rw", "fence.i", "fence r, w"]))
        elif k < 0.98:
            self.e(R.choice(["ecall", ".word 0", "ebreak", "csrr x5, mstatus" if self.mode != "m" else "ecall"]))
        else:
            # a burst on one hot dword
            o = R.randrange(HOT) * 8
            for _ in range(R.randint(2, 6)):
                if R.random() < 0.5:
                    self.e(f"sd {x()}, {o}(tp)")
                else:
                    self.e(f"ld {x()}, {o}(tp)")


def main():
    global R
    seed = int(sys.argv[1])
    out = sys.argv[2]
    n = int(sys.argv[3]) if len(sys.argv) > 3 else 3000
    mh = len(sys.argv) > 4 and sys.argv[4] == "mh"    # several harts: own mtimecmp (0x2004000 + 8 * mhartid)
    R = random.Random(seed)
    mode = R.choice(["m", "s", "u"])
    vm = mode != "m" or R.random() < 0.3
    tick = R.choice([0, 1, 2, 5, 20])             # timer period in mtime ticks (0: no timer)
    g = Gen(seed, mode)
    for _ in range(n):
        g.op()
    pte = 0x80000 << 10 | 0xcf | (0x10 if mode == "u" else 0)   # V R W X A D (+U)
    mpp = {"m": 3, "s": 1, "u": 0}[mode]
    body = "\n".join(g.out)
    init_x = "\n".join(f"  li x{r}, {R.getrandbits(64) - (1 << 63)}" for r in REGS)
    init_f = "\n".join(f"  fmv.d.x f{r}, x{R.choice(REGS)}" for r in FREGS)
    mtc_t0 = "\n  csrr  t1, mhartid\n  slli  t1, t1, 3\n  add   t0, t0, t1" if mh else ""
    # timer handler: only t5 / t6 may be used (the body owns the other registers)
    if mh:
        mirq = ("\n  csrr  t5, mhartid\n  slli  t5, t5, 3\n  li    t6, 0x2004000\n  add   t5, t5, t6"
                "\n  li    t6, 0x200bff8\n  ld    t6, 0(t6)\n  add   t6, t6, s11\n  sd    t6, 0(t5)")
    else:
        mirq = ("\n  li    t6, 0x200bff8\n  ld    t6, 0(t6)\n  add   t6, t6, s11"
                "\n  li    t5, 0x2004000\n  sd    t6, 0(t5)")
    src = f"""# fuzz program, seed {seed}, mode {mode}, vm {int(vm)}, timer {tick}
  .section .text.init
  .globl rvtest_entry_point
rvtest_entry_point:
  la    t0, mtrap
  csrw  mtvec, t0
  li    t0, (1 << 13)             # mstatus.FS = initial
  csrs  mstatus, t0
  csrwi fcsr, 0
  li    t0, {R.choice([0, 7, 2])}
  csrw  mcounteren, t0
  csrw  scounteren, t0
  la    tp, data
{init_x}
{init_f}
  li    t0, 0x2004000{mtc_t0}
  li    t1, -1
  sd    t1, 0(t0)
  li    s11, {tick}
  beqz  s11, 1f
  li    t1, 0x200bff8
  ld    t1, 0(t1)
  add   t1, t1, s11
  sd    t1, 0(t0)
  li    t0, 0x80
  csrs  mie, t0                   # (mstatus.MIE stays 0 until the mret below:
1:                                #  an interrupt here would overwrite mepc / MPP)
  li    t0, {1 if vm else 0}
  beqz  t0, 2f
  la    t0, pt_root
  li    t1, {pte}
  sd    t1, 16(t0)
  srli  t0, t0, 12
  li    t1, 8
  slli  t1, t1, 60
  or    t0, t0, t1
  csrw  satp, t0
  sfence.vma
2:
  la    t0, body
  csrw  mepc, t0
  li    t0, 3 << 11
  csrc  mstatus, t0
  li    t0, {mpp} << 11
  csrs  mstatus, t0
  li    t0, 1 << 7                # MPIE: M interrupts stay on after mret in M mode
  csrs  mstatus, t0
  mret

body:
{body}
  # (x3 / x28: registers the trap handler does not touch)
  li    x3, 1
  la    x28, tohost
3:sd    x3, 0(x28)
  j     3b

  .align 4
mtrap:
  csrr  t6, mcause
  bltz  t6, m_irq
  csrr  t6, mepc                  # skip the trapping instruction (identity mapped)
  csrr  t5, misa
  andi  t5, t5, 4                 # no C: every instruction is 4 bytes (mepc[1] is not writable)
  beqz  t5, 5f
  lhu   t5, 0(t6)
  andi  t5, t5, 3
  addi  t5, t5, -3
  bnez  t5, 6f                    # compressed: 2 bytes
5:addi  t6, t6, 2
6:addi  t6, t6, 2
  csrw  mepc, t6
  mret
m_irq:{mirq}
  mret

  .data
  .align 12
pt_root: .zero 4096
data:
""" + "\n".join(f"  .dword {R.getrandbits(64)}" for _ in range(DATA // 8 + 8)) + """
  .pushsection .tohost, "aw", @progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .globl fromhost
fromhost: .dword 0
  .popsection
"""
    open(out, "w").write(src)


if __name__ == "__main__":
    main()
