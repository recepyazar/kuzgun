#!/usr/bin/env python3
"""Generate the README / documentation figures (light / dark aware SVG):
  docs/{en,tr}/img/overview.svg   one-glance block overview of the core
  docs/{en,tr}/img/ipc.svg        IPC per benchmark for the 1W / 2W / 4W presets
The IPC numbers are the README table (simulation, default memory system).
usage: python3 docs/img_src/readme_svg.py
"""
import os

HERE = os.path.dirname(os.path.abspath(__file__))
OUTDIRS = [os.path.join(HERE, "..", lang, "img") for lang in ("en", "tr")]

# ---------------------------------------------------------------- IPC chart
IPC = [("CoreMark", 0.94, 1.57, 2.01), ("Dhrystone", 0.95, 1.65, 1.75),
       ("multiply", 0.94, 1.77, 2.54), ("qsort", 0.78, 1.19, 1.42),
       ("spmv", 0.68, 0.91, 0.95), ("median", 0.64, 0.85, 0.92)]
SERIES = ["1W", "2W (default)", "4W"]
# reference categorical slots 1-3, validated light (#fff) and dark (#191919)
LIGHT = ["#257de0", "#f47230", "#00b894"]
DARK = ["#338ced", "#e76624", "#00a888"]

def ipc_svg():
    W, H = 760, 330
    L, R, T, B = 52, 16, 70, 46            # plot margins
    pw, ph = W - L - R, H - T - B
    ymax = 3.0
    css = (".s{fill:#fff}.t{font:600 15px sans-serif;fill:#191919}"
           ".st{font:12px sans-serif;fill:#666}.ax{font:11px sans-serif;fill:#666}"
           ".gx{stroke:#e7e7e7;stroke-width:1}.bl{stroke:#c2c2c2;stroke-width:1}"
           ".cat{font:12px sans-serif;fill:#191919}"
           + "".join(f".c{i}{{fill:{c}}}" for i, c in enumerate(LIGHT))
           + "@media (prefers-color-scheme: dark){.s{fill:#191919}.t,.cat{fill:#efefef}"
           ".st,.ax{fill:#9c9c9c}.gx{stroke:#303030}.bl{stroke:#474747}"
           + "".join(f".c{i}{{fill:{c}}}" for i, c in enumerate(DARK)) + "}")
    o = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" '
         'role="img" aria-label="Instructions per cycle per benchmark for the 1W, 2W and 4W presets">',
         f"<style>{css}</style>", f'<rect width="{W}" height="{H}" rx="8" class="s"/>',
         f'<text x="{L}" y="26" class="t">Instructions per cycle by preset</text>',
         f'<text x="{L}" y="44" class="st">simulation, 100-cycle DRAM, L2 and prefetchers on</text>']
    # legend (three series)
    lx = W - R - 300
    for i, n in enumerate(SERIES):
        o.append(f'<rect x="{lx}" y="{17}" width="12" height="12" rx="3" class="c{i}"/>')
        o.append(f'<text x="{lx+18}" y="27" class="st">{n}</text>')
        lx += 18 + 8 * len(n) + 24
    y = lambda v: T + ph - v / ymax * ph
    for v in (0, 1, 2, 3):
        o.append(f'<line x1="{L}" x2="{W-R}" y1="{y(v):.1f}" y2="{y(v):.1f}" class="{"bl" if v == 0 else "gx"}"/>')
        o.append(f'<text x="{L-8}" y="{y(v)+4:.1f}" class="ax" text-anchor="end">{v}</text>')
    gw = pw / len(IPC); bw = 22; gap = 2
    for g, (name, *vals) in enumerate(IPC):
        x0 = L + g * gw + (gw - (3 * bw + 2 * gap)) / 2
        for i, v in enumerate(vals):
            x = x0 + i * (bw + gap); yt = y(v); yb = y(0); r = 4
            d = (f"M{x:.1f},{yb:.1f} L{x:.1f},{yt+r:.1f} Q{x:.1f},{yt:.1f} {x+r:.1f},{yt:.1f} "
                 f"L{x+bw-r:.1f},{yt:.1f} Q{x+bw:.1f},{yt:.1f} {x+bw:.1f},{yt+r:.1f} L{x+bw:.1f},{yb:.1f} Z")
            o.append(f'<path d="{d}" class="c{i}"><title>{name} {SERIES[i]}: IPC {v:.2f}</title></path>')
        o.append(f'<text x="{L + g*gw + gw/2:.1f}" y="{T+ph+20}" class="cat" text-anchor="middle">{name}</text>')
    # selective direct labels: the 4W value of each group
    for g, (name, *vals) in enumerate(IPC):
        x0 = L + g * gw + (gw - (3 * bw + 2 * gap)) / 2 + 2 * (bw + gap)
        o.append(f'<text x="{x0+bw/2:.1f}" y="{y(vals[2])-6:.1f}" class="ax" text-anchor="middle">{vals[2]:.2f}</text>')
    o.append("</svg>")
    return "\n".join(o)

# ---------------------------------------------------------------- overview
def overview_svg():
    W, H = 980, 460
    css = (".bg{fill:#fff}.st{fill:#f4f5f7;stroke:#d9dde3}.t{font:700 14px sans-serif;fill:#191919}"
           ".s{font:11.5px sans-serif;fill:#555}.k{font:600 11px sans-serif;fill:#666;letter-spacing:1.2px}"
           ".fe{fill:#e0f2f1;stroke:#2a9d8f}.dn{fill:#ede9fe;stroke:#7c5cc4}.be{fill:#fdf0d5;stroke:#c98a1b}"
           ".cm{fill:#dcfce7;stroke:#3f9a5a}.mm{fill:#e5edf9;stroke:#3b6fd1}.b{stroke-width:1.5}"
           ".a{stroke:#555;stroke-width:1.5;fill:none}.ch{fill:#191919}.cht{font:700 13px sans-serif;fill:#fff}"
           ".chs{font:11px sans-serif;fill:#ddd}"
           "@media (prefers-color-scheme: dark){.bg{fill:#0f1115}.st{fill:#171a21;stroke:#2c313a}"
           ".t{fill:#f3f4f6}.s{fill:#b8bec8}.k{fill:#9aa3af}.fe{fill:#12302d}.dn{fill:#231d3a}"
           ".be{fill:#33270f}.cm{fill:#13301d}.mm{fill:#14233d}.a{stroke:#b8bec8}.ch{fill:#f3f4f6}"
           ".cht{fill:#111}.chs{fill:#333}}")
    o = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" role="img" '
         'aria-label="Kuzgun overview: fetch, decode and prediction, rename, out-of-order issue, execute, '
         'commit; L1 caches, L2 and DRAM below">',
         f"<style>{css}</style>",
         '<defs><marker id="ar" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" '
         'orient="auto"><path d="M0,0 L10,5 L0,10 z" fill="#888"/></marker></defs>',
         f'<rect width="{W}" height="{H}" rx="10" class="bg"/>']
    def box(x, y, w, h, title, lines, cls):
        o.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="8" class="{cls} b"/>')
        o.append(f'<text x="{x+w/2}" y="{y+22}" class="t" text-anchor="middle">{title}</text>')
        for k, l in enumerate(lines):
            o.append(f'<text x="{x+w/2}" y="{y+42+16*k}" class="s" text-anchor="middle">{l}</text>')
    def arr(x1, y1, x2, y2):
        o.append(f'<path d="M{x1},{y1} L{x2},{y2}" class="a" marker-end="url(#ar)"/>')
    o.append('<text x="24" y="34" class="k">IN-ORDER FRONTEND</text>')
    o.append('<text x="440" y="34" class="k">OUT-OF-ORDER BACKEND</text>')
    o.append('<text x="855" y="34" class="k">IN ORDER</text>')
    y, h, w = 48, 112, 140
    xs = [20, 180, 340, 500, 660, 820]
    specs = [("Fetch", ["I$ 16 KiB", "BTB, RVC", "fetch queue"], "fe"),
             ("Decode", ["TAGE-SC-L", "ITTAGE, RAS", "1-4 wide"], "dn"),
             ("Rename", ["unified PRF", "spec + retire RAT", "free list"], "be"),
             ("Issue", ["int / FP IQs", "memory queue", "early wakeup"], "be"),
             ("Execute", ["ALU, MUL, DIV", "FPU (fpnew)", "LSU, Sv39"], "be"),
             ("Commit", ["ROB 32-128", "precise traps", "M / S / U"], "cm")]
    for x, (t, l, c) in zip(xs, specs):
        box(x, y, w, h, t, l, c)
    for a, b in zip(xs, xs[1:]):
        arr(a + w + 2, y + h / 2, b - 2, y + h / 2)
    ym = 196
    box(20, ym, 300, 72, "L1 I$", ["16 KiB, 8 fills in flight, prefetch"], "mm")
    box(340, ym, 300, 72, "L2 256 KiB", ["shared, non-blocking, 16 MSHRs"], "mm")
    box(660, ym, 300, 72, "L1 D$", ["16 KiB, 16 MSHRs, stride prefetch"], "mm")
    box(340, ym + 96, 300, 60, "DRAM model", ["latency / bandwidth / stall knobs"], "mm")
    arr(322, ym + 36, 338, ym + 36); arr(658, ym + 36, 642, ym + 36)
    arr(490, ym + 74, 490, ym + 94)
    arr(90, y + h + 2, 90, ym - 2); arr(730, y + h + 2, 730, ym - 2)
    chips = [("Linux 6.6", "boots, busybox shell"), ("4.17 CoreMark/MHz", "2W, rv64gcb"),
             ("Lock-step vs Spike", "every commit and store"), ("Configurable", "1W-4W, MIN, TINY, ISA knobs")]
    cw2 = (W - 40 - 3 * 12) / 4
    for k, (a, b) in enumerate(chips):
        x = 20 + k * (cw2 + 12)
        o.append(f'<rect x="{x:.0f}" y="378" width="{cw2:.0f}" height="62" rx="10" class="ch"/>')
        o.append(f'<text x="{x+cw2/2:.0f}" y="404" class="cht" text-anchor="middle">{a}</text>')
        o.append(f'<text x="{x+cw2/2:.0f}" y="424" class="chs" text-anchor="middle">{b}</text>')
    o.append("</svg>")
    return "\n".join(o)

for name, svg in (("ipc.svg", ipc_svg()), ("overview.svg", overview_svg())):
    for d in OUTDIRS:
        os.makedirs(d, exist_ok=True)
        p = os.path.join(d, name)
        open(p, "w").write(svg + "\n")
        print("wrote", os.path.relpath(p))
