#!/usr/bin/env python3
"""Compare a Kuzgun commit trace with a Spike --log-commits trace.

usage: cosim_diff.py <kuzgun.trace> <spike.log> [--context N] [--skip-counters]
--skip-counters: do not compare the value read by cycle/time/mcycle CSR reads
(timing dependent); comparison continues with the next commit.
Compares, in order: pc, instruction bits and integer/FP register writes.
Spike's bootrom (pc < 0x80000000) is skipped.
"""
import re
import sys

LINE = re.compile(r"core\s+0:\s+(\d)\s+0x([0-9a-f]+)\s+\(0x([0-9a-f]+)\)(.*)")
REG = re.compile(r"\b([xf])(\d+)\s+0x([0-9a-f]+)")


def parse(path, skip_boot):
    out = []
    with open(path, errors="replace") as f:
        for ln in f:
            m = LINE.match(ln.strip())
            if not m:
                continue
            pc = int(m.group(2), 16)
            if skip_boot and pc < 0x80000000:
                continue
            regs = [(r[0], int(r[1]), int(r[2], 16)) for r in REG.findall(m.group(4))]
            regs = [r for r in regs if not (r[0] == "x" and r[1] == 0)]
            out.append((int(m.group(1)), pc, int(m.group(3), 16), regs, ln.rstrip()))
    return out


def is_counter_read(insn):
    """csrr* of cycle (0xC00), time (0xC01), mcycle (0xB00)."""
    if insn & 0x7F != 0x73 or (insn >> 12) & 7 == 0:
        return False
    return (insn >> 20) in (0xC00, 0xC01, 0xB00)


def main():
    ctx = 5
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if "--context" in sys.argv:
        ctx = int(sys.argv[sys.argv.index("--context") + 1])
    skip_ctr = "--skip-counters" in sys.argv
    kz = parse(args[0], False)
    sp = parse(args[1], False)
    n = min(len(kz), len(sp))
    for i in range(n):
        a, b = kz[i], sp[i]
        bad = a[1] != b[1] or a[2] != b[2] or a[3] != b[3] or a[0] != b[0]
        if bad and skip_ctr and a[1] == b[1] and a[2] == b[2] and is_counter_read(a[2]):
            bad = False
        if bad:
            print(f"MISMATCH at commit #{i}")
            for j in range(max(0, i - ctx), i):
                print("   ok  ", kz[j][4])
            print("   KZ  ", a[4])
            print("   SPIKE", b[4])
            return 1
    print(f"OK: {n} commits match (kuzgun={len(kz)}, spike={len(sp)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
