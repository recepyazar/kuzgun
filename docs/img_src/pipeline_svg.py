#!/usr/bin/env python3
"""Generate the pipeline diagram (docs/{en,tr}/img/pipeline_block.svg).

Columns are pipeline stages, one clock cycle each; the bars between columns
are the pipeline registers latched at the end of the cycle.  Blocks sit in
the column of the cycle they work in.  Red dashed: fetch redirects; orange:
loops that close inside one cycle (they bound the clock); green dotted:
updates after commit.

usage: python3 docs/img_src/pipeline_svg.py
"""
import os

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = [os.path.join(HERE, "..", lang, "img", "pipeline_block.svg") for lang in ("en", "tr")]

W, H = 1500, 1080
X0, CW = 108, 133                      # first column x, column width
STAGES = [  # (letter, cycle, name)
    ("F0", "c0", "next PC"), ("F", "c1", "fetch"), ("D", "c2", "decode"),
    ("N", "c3", "rename"), ("I", "c4", "issue"), ("R", "c5", "reg read"),
    ("X / A", "c6", "execute"), ("M", "c7", "mem"), ("C", "≥ c7", "commit"),
    ("U", "C+1", "update")]
LATCH = ["fpc, SRAM out", "fetch queue", "dr_uop", "ROB / IQ entry", "rv / ru",
         "operands", "PRF, M reg", "ROB done", "retire RAT"]
FE, BE, ME = (178, 340), (356, 700), (716, 960)   # lane y ranges

CSS = """
.bg{fill:#ffffff}.lane{fill:#f6f7f9;stroke:#d7dbe0}
.ln{font:600 11px sans-serif;fill:#6b7280;letter-spacing:1.5px}
.hd{font:700 15px sans-serif;fill:#111827}.hc{font:12px sans-serif;fill:#6b7280}
.hn{font:11px sans-serif;fill:#6b7280}
.ff{fill:#374151}.fft{font:600 10px sans-serif;fill:#374151}
.fe{fill:#e0f2f1;stroke:#2a9d8f}.dn{fill:#ede9fe;stroke:#7c5cc4}
.be{fill:#fdf0d5;stroke:#c98a1b}.ld{fill:#dbeafe;stroke:#3b6fd1}
.cm{fill:#dcfce7;stroke:#3f9a5a}.mm{fill:#e5edf9;stroke:#3b6fd1}
.b{stroke-width:1.5}.t{font:700 13px sans-serif;fill:#111827}
.s{font:11px sans-serif;fill:#374151}
.a{stroke:#374151;stroke-width:1.4;fill:none}
.rd{stroke:#d1495b;stroke-width:1.6;fill:none;stroke-dasharray:6 4}
.rdt{font:600 11px sans-serif;fill:#d1495b}
.lp{stroke:#e07a1f;stroke-width:2;fill:none}.lpt{font:600 11px sans-serif;fill:#c0610f}
.up{stroke:#3f9a5a;stroke-width:1.6;fill:none;stroke-dasharray:2 3}
.upt{font:600 11px sans-serif;fill:#2f7a45}
.crit{stroke:#d1495b;stroke-width:3;fill:none}
.lg{font:11px sans-serif;fill:#374151}
@media (prefers-color-scheme: dark){
.bg{fill:#0f1115}.lane{fill:#171a21;stroke:#2c313a}.ln{fill:#9aa3af}
.hd{fill:#f3f4f6}.hc,.hn{fill:#9aa3af}.ff{fill:#cbd5e1}.fft{fill:#cbd5e1}
.fe{fill:#12302d}.dn{fill:#231d3a}.be{fill:#33270f}.ld,.mm{fill:#14233d}.cm{fill:#13301d}
.t{fill:#f3f4f6}.s{fill:#cbd5e1}.a{stroke:#cbd5e1}.lg{fill:#cbd5e1}
.rdt{fill:#f2788a}.rd{stroke:#f2788a}.lpt{fill:#f5a35c}.lp{stroke:#f5a35c}
.upt{fill:#6fcf8a}.up{stroke:#6fcf8a}.crit{stroke:#f2788a}}
"""

out = []
def add(s): out.append(s)
def cx(i): return X0 + i * CW + CW / 2           # column centre
def cl(i): return X0 + i * CW                    # column left edge
def text(x, y, s, cls, anchor="middle"):
    add(f'<text x="{x:.0f}" y="{y:.0f}" class="{cls}" text-anchor="{anchor}">{s}</text>')
def block(c0, c1, y, h, title, lines, cls, pad=8):
    x = cl(c0) + pad; w = cl(c1 + 1) - pad - x
    add(f'<rect x="{x:.0f}" y="{y}" width="{w:.0f}" height="{h}" rx="7" class="{cls} b"/>')
    text(x + w / 2, y + 19, title, "t")
    for k, l in enumerate(lines):
        text(x + w / 2, y + 37 + 15 * k, l, "s")
    return x, y, w, h
def arrow(d, cls="a"):
    add(f'<path d="{d}" class="{cls}" marker-end="url(#m_{cls})"/>')

add(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" '
    'role="img" aria-label="Kuzgun pipeline: one column per stage and clock cycle, pipeline '
    'registers between the columns, blocks in the cycle they work in, redirect and single-cycle '
    'loops marked">')
add(f"<style>{CSS}</style><defs>")
for cls, col in (("a", "#374151"), ("rd", "#d1495b"), ("lp", "#e07a1f"), ("up", "#3f9a5a"), ("crit", "#d1495b")):
    add(f'<marker id="m_{cls}" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" '
        f'orient="auto-start-reverse"><path d="M0,0 L10,5 L0,10 z" fill="{col}"/></marker>')
add("</defs>")
add(f'<rect width="{W}" height="{H}" class="bg"/>')

# lanes
for (y0, y1), name in ((FE, "FRONTEND"), (BE, "BACKEND (OoO)"), (ME, "MEMORY")):
    add(f'<rect x="10" y="{y0}" width="{W-20}" height="{y1-y0}" rx="10" class="lane"/>')
    add(f'<text transform="translate(34,{(y0+y1)/2:.0f}) rotate(-90)" class="ln" text-anchor="middle">{name}</text>')

# stage header
for i, (s, c, n) in enumerate(STAGES):
    text(cx(i), 46, s, "hd"); text(cx(i), 63, c, "hc"); text(cx(i), 78, n, "hn")
text(48, 46, "stage", "hn"); text(48, 63, "cycle", "hn")

# pipeline-register bars between the columns, frontend + backend lanes
for i, l in enumerate(LATCH):
    x = cl(i + 1) - 3
    add(f'<rect x="{x}" y="{FE[0]+6}" width="6" height="{BE[1]-FE[0]-12}" rx="2" class="ff"/>')
    text(x + 3, 100, l, "fft")
    add(f'<path d="M{x+3},{104} L{x+3},{FE[0]+4}" class="a" stroke-dasharray="1 3"/>')

# frontend blocks
y = FE[0] + 28
block(0, 0, y, 110, "Next-PC mux", ["redirect /", "BTB target /", "+block"], "fe b")
block(1, 1, y, 110, "I$ + BTB", ["ITLB, tag cmp", "RVC predecode", "TAGE port A"], "fe b")
block(2, 2, y, 110, "Decode", ["RVC expand", "TAGE-SC-L,", "ITTAGE, RAS"], "dn b")
arrow(f"M{cl(1)-6},{y+55} L{cl(1)+8},{y+55}")
arrow(f"M{cl(2)-6},{y+55} L{cl(2)+8},{y+55}")
# frontend -> rename
arrow(f"M{cl(3)-8},{y+55} L{cx(3)},{y+55} L{cx(3)},{BE[0]+32}")

# backend blocks
yb = BE[0] + 30
block(3, 3, yb, 112, "Rename", ["spec RAT,", "freelist,", "busy table,", "dispatch"], "be b")
block(4, 4, yb, 112, "Issue", ["wakeup +", "oldest-first", "select (IQs,", "memQ in order)"], "be b")
block(5, 5, yb, 112, "PRF read", ["unified PRF", "+ bypass from", "every WB bus"], "be b")
fus = [("ALU × ports", "be b"), ("BRU (port 0)", "be b"), ("MUL (3 stages)", "be b"), ("DIV / FPU (var.)", "be b")]
for k, (n, c) in enumerate(fus):
    yy = yb + k * 30
    add(f'<rect x="{cl(6)+8}" y="{yy}" width="{CW-16}" height="25" rx="6" class="{c}"/>')
    text(cx(6), yy + 17, n, "s")
for i in (4, 5):
    arrow(f"M{cl(i)-6},{yb+56} L{cl(i)+8},{yb+56}")
arrow(f"M{cl(6)-6},{yb+56} L{cl(6)+8},{yb+56}")
# loads: A in the X column, M next
yl = yb + 138
block(6, 6, yl, 82, "LSU A", ["AGU, DTLB,", "tag cmp, STQ fwd"], "ld b")
block(7, 7, yl, 82, "LSU M", ["load WB,", "miss → MSHR"], "ld b")
arrow(f"M{cl(7)-6},{yl+41} L{cl(7)+8},{yl+41}")
arrow(f"M{cl(6)-6},{yb+80} L{cl(6)-6},{yl+41} L{cl(6)+8},{yl+41}")
block(8, 8, yb, 112, "Commit", ["≤ COMMIT_W", "retire RAT", "trap, CSR,", "fence, xRET"], "cm b")
block(9, 9, yb, 112, "Predictor", ["update", "port B,", "write in U"], "cm b")
# ROB bar
yr = BE[1] - 44
add(f'<rect x="{cl(3)+8}" y="{yr}" width="{cl(9)-cl(3)-16}" height="30" rx="7" class="cm b"/>')
text((cl(3) + cl(9)) / 2, yr + 20, "ROB: allocated in N · done in X / M · retired in C (in order)", "s")
arrow(f"M{cx(8)},{yr} L{cx(8)},{yb+114}")
arrow(f"M{cl(9)-8},{yb+56} L{cl(9)+8},{yb+56}", "up")
# WB buses -> PRF (bypass, single-cycle loop X -> R)
yby = yb + 124
add(f'<path d="M{cx(6)},{yb+120} L{cx(6)},{yby} L{cx(5)},{yby} L{cx(5)},{yb+114}" class="lp" marker-end="url(#m_lp)"/>')
text(cx(5) + 10, yby + 14, "bypass", "lpt", "start")
# wakeup -> select loop inside I
add(f'<path d="M{cx(4)+34},{yb+114} C{cx(4)+34},{yb+150} {cx(4)-34},{yb+150} {cx(4)-34},{yb+116}" class="lp" marker-end="url(#m_lp)"/>')
text(cx(4), yb + 162, "wakeup→select", "lpt")
# next-PC loop inside F0/F (BTB target the same cycle)
add(f'<path d="M{cx(1)},{y+112} L{cx(1)},{y+120} L{cx(0)},{y+120} L{cx(0)},{y+112}" class="lp" marker-end="url(#m_lp)"/>')
text(cl(1) - 8, y + 132, "BTB target (same cycle)", "lpt", "end")

# redirects (red dashed) along the top band
def redirect(col, xoff, ystart, ylevel, xin, label, cls="rd", tcls="rdt"):
    xs = cx(col) + xoff
    add(f'<path d="M{xs},{ystart} L{xs},{ylevel} L{xin},{ylevel} L{xin},{y}" '
        f'class="{cls}" marker-end="url(#m_{cls})"/>')
    if col == 2: text(xs + 8, ylevel - 5, label, tcls, "start")
    else: text(xs - 6, ylevel - 5, label, tcls, "end")
redirect(8, 0, yb, 124, cx(0) + 36, "flush / fe_redirect: trap, CSR, fence, xRET at commit")
redirect(6, 0, yb, 142, cx(0), "bk_redirect: branch resolved in X")
redirect(2, 0, y, 160, cx(0) - 36, "dec_redirect (decode ≠ BTB): FPGA critical loop, 31 ns", "crit")

# memory hierarchy
ym = ME[0] + 34
block(5, 6, ym, 96, "D$ 16 KiB 4-way", ["array read starts in R (VA index)", "response + tag cmp in A", "16 MSHRs, fill bus → LMQ"], "mm b")
block(7, 7, ym, 96, "PTW", ["Sv39 walker", "reads via D$"], "mm b")
block(1, 2, ym, 96, "I$ miss path", ["8 fills in flight", "next-line prefetch"], "mm b")
block(8, 8, ym, 96, "Arbiter", ["I$ / D$", "round robin"], "mm b")
block(9, 9, ym, 96, "L2 256 KiB", ["P0 / P1 / P2", "hit +10 cycles"], "mm b")
yd = ym + 120
block(9, 9, yd, 58, "DRAM model", ["+mem-lat (100)"], "mm b")
arrow(f"M{cx(9)},{ym+96} L{cx(9)},{yd}")
arrow(f"M{cl(8)-6},{ym+48} L{cl(8)+8},{ym+48}")
arrow(f"M{cl(9)-6},{ym+48} L{cl(9)+8},{ym+48}")
arrow(f"M{cl(7)+8},{ym+48} L{cl(7)-6},{ym+48}")
arrow(f"M{cx(6)},{yl+82} L{cx(6)},{ym}")
add(f'<path d="M{cl(1)+8+((cl(3)-cl(1)-16))/2},{ym+96} L{cl(1)+8+((cl(3)-cl(1)-16))/2},{ym+108} '
    f'L{cx(8)},{ym+108} L{cx(8)},{ym+96}" class="a" marker-end="url(#m_a)"/>')
arrow(f"M{cx(1)},{y+110} L{cx(1)},{ym}")
add(f'<path d="M{cl(8)+22},{yb+112} L{cl(8)+22},{ym-10} L{cx(6)+30},{ym-10} L{cx(6)+30},{ym}" class="up" marker-end="url(#m_up)"/>')
text(cl(8) + 28, ym - 14, "store drain", "upt", "start")

# legend
yg = H - 70
items = [("ff", "pipeline register (end of cycle)"), ("rd", "fetch redirect"),
         ("lp", "loop closing inside one cycle"), ("up", "after commit"), ("crit", "critical path on FPGA")]
x = 30
for cls, l in items:
    if cls == "ff":
        add(f'<rect x="{x}" y="{yg-12}" width="6" height="18" rx="2" class="ff"/>'); x2 = x + 14
    else:
        add(f'<path d="M{x},{yg-3} L{x+34},{yg-3}" class="{cls}"/>'); x2 = x + 42
    text(x2, yg + 1, l, "lg", "start"); x = x2 + 8 * len(l) + 24
text(30, yg + 30, "2W default: ALU op F0…C in 8 cycles; dependent ALU op 1 cycle later; "
     "load-to-use 3 cycles; mispredict ≈ 7 cycles plus the wait for the branch to reach the ROB head.",
     "lg", "start")
add("</svg>")

for p in OUT:
    os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, "w").write("\n".join(out) + "\n")
    print("wrote", os.path.relpath(p))
