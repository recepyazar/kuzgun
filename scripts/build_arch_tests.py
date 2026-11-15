#!/usr/bin/env python3
"""Build riscv-arch-test (3.x layout) for Kuzgun with clang/lld.

Selects test cases the way RISCOF does: a test is built when one of its
RVTEST_CASE entries has all of its `check ISA:=regex(...)` conditions
matching the ISA string, and it is compiled with the `def` macros of the
matching entries.  The target description is sw/arch_test/model_test.h;
results are checked by co-simulation against Spike (scripts/cosim_all.sh).

usage: scripts/build_arch_tests.py <riscv-arch-test dir> <out dir> [ext ...]
"""
import os
import re
import subprocess
import sys

ISA = "RV64IMAFDCZicsr_Zifencei_Zba_Zbb_Zbs"
MARCH = "rv64imafdc_zicsr_zifencei_zba_zbb_zbs"
EXTS = ["I", "M", "A", "C", "F", "D", "B", "Zifencei", "privilege"]

HERE = os.path.dirname(os.path.abspath(__file__))
MODEL = os.path.join(HERE, "..", "sw", "arch_test")
CASE_RE = re.compile(r'RVTEST_CASE\(\s*\d+\s*,\s*"([^"]*)"')
CHECK_RE = re.compile(r'check\s+ISA\s*:=\s*regex\((.*?)\)\s*(?:;|$)')
DEF_RE = re.compile(r'def\s+([A-Za-z_]\w*)\s*=\s*([^;]*)')


def cases(src):
    """Macros of the RVTEST_CASE entries that apply to ISA, or None."""
    text = open(src, errors="replace").read()
    macros, hit = [], False
    for spec in CASE_RE.findall(text):
        checks = CHECK_RE.findall(spec)
        if all(re.match(c, ISA) for c in checks):
            hit = True
            for name, val in DEF_RE.findall(spec):
                m = f"{name}={val.strip()}"
                if m not in macros:
                    macros.append(m)
    return macros if hit else None


XCSR = ["STATUS", "EDELEG", "IE", "IP", "CAUSE", "EPC", "SCRATCH", "TVAL", "TVEC"]


def patched_env(suite, out):
    """Copy of the test environment that the LLVM assembler accepts.

    arch_test.h names trap CSRs through assembler symbols (`.set CSR_XTVEC,
    CSR_MTVEC` inside the XCSR_RENAME macros); GNU as takes a symbol as a CSR
    operand, the LLVM integrated assembler does not.  The tests built here
    only take M-mode traps, so the aliases become preprocessor macros for the
    M-mode CSRs (S/V trap handlers are not supported by this copy).
    """
    src, dst = os.path.join(suite, "env"), os.path.join(out, "env")
    os.makedirs(dst, exist_ok=True)
    for f in os.listdir(src):
        text = open(os.path.join(src, f), errors="replace").read()
        if f == "arch_test.h":
            text = re.sub(r"^[ \t]*\.set[ \t]+CSR_X\w+[ \t]*,.*$", "", text, flags=re.M)
            defs = "".join(f"#define CSR_X{c} CSR_M{c}\n" for c in XCSR) + "#define CSR_XSATP CSR_SATP\n"
            text = defs + text
        open(os.path.join(dst, f), "w").write(text)
    return dst


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    root, out = sys.argv[1], sys.argv[2]
    exts = sys.argv[3:] or EXTS
    suite = os.path.join(root, "riscv-test-suite")
    os.makedirs(out, exist_ok=True)
    env = patched_env(suite, out)
    os.makedirs(os.path.join(out, "elf"), exist_ok=True)
    built = skipped = failed = 0
    for ext in exts:
        sdir = os.path.join(suite, "rv64i_m", ext, "src")
        for f in sorted(os.listdir(sdir)):
            if not f.endswith(".S"):
                continue
            src = os.path.join(sdir, f)
            macros = cases(src)
            if macros is None:
                skipped += 1
                continue
            elf = os.path.join(out, "elf", f"{ext}-{f[:-2]}")
            cmd = ["clang", "--target=riscv64-unknown-elf", f"-march={MARCH}", "-mabi=lp64d",
                   "-mcmodel=medany", "-mno-relax", "-static", "-nostdlib", "-nostartfiles",
                   "-fuse-ld=lld", "-Wno-unused-command-line-argument",
                   "-DXLEN=64", "-DFLEN=64", f"-I{MODEL}", f"-I{env}",
                   f"-T{os.path.join(MODEL, 'link.ld')}", src, "-o", elf]
            cmd += [f"-D{m}" for m in macros]
            r = subprocess.run(cmd, capture_output=True, text=True)
            if r.returncode:
                failed += 1
                print(f"build fail: {ext}/{f}: {r.stderr.strip().splitlines()[0] if r.stderr else ''}")
            else:
                built += 1
    print(f"built={built} skipped(ISA)={skipped} failed={failed}")


if __name__ == "__main__":
    main()
