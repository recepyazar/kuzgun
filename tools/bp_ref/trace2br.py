#!/usr/bin/env python3
"""Convert a commit trace (Kuzgun +trace or Spike --log-commits) into a branch
trace for bp_ref:  <pc> <type> <taken> <next_pc>
type: 1 conditional, 0 direct jump/call, 2 indirect jump/call/return.
"""
import re
import sys

LINE = re.compile(r"core\s+0:\s+\d\s+0x([0-9a-f]+)\s+\(0x([0-9a-f]+)\)")


def classify(insn, rvc):
    """Return branch type or None."""
    if rvc:
        op, f3 = insn & 3, (insn >> 13) & 7
        if op == 1 and f3 == 5:
            return 0                     # c.j
        if op == 1 and f3 in (6, 7):
            return 1                     # c.beqz / c.bnez
        if op == 2 and f3 == 4 and ((insn >> 2) & 0x1F) == 0 and ((insn >> 7) & 0x1F) != 0:
            return 2                     # c.jr / c.jalr
        return None
    opc = insn & 0x7F
    if opc == 0x63:
        return 1
    if opc == 0x6F:
        return 0
    if opc == 0x67:
        return 2
    return None


def main():
    src = open(sys.argv[1], errors="replace")
    out = open(sys.argv[2], "w") if len(sys.argv) > 2 else sys.stdout
    prev = None
    for ln in src:
        m = LINE.match(ln.strip())
        if not m:
            if "exception" in ln:
                prev = None              # a trap breaks the control-flow chain
            continue
        pc = int(m.group(1), 16)
        hexs = m.group(2)
        insn = int(hexs, 16)
        rvc = len(hexs) == 4
        if prev is not None:
            ppc, ptype, plen = prev
            taken = int(pc != ppc + plen)
            out.write(f"{ppc:x} {ptype} {taken} {pc:x}\n")
        t = classify(insn, rvc)
        prev = (pc, t, 2 if rvc else 4) if t is not None else None


if __name__ == "__main__":
    main()
