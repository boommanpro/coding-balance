#!/usr/bin/env python3
"""Generate the Coding Balance wordmark + lockups.
Monoline geometric caps, constructed (no font). Cap height 64, stroke 11.
Two lines: CODING / BALANCE. Outputs: wordmark.svg, lockup-stacked.svg, lockup-horizontal.svg
"""
W = 11  # stroke width

def arc_c(cx, cy, r, a0, a1):
    import math
    x0 = cx + r * math.cos(math.radians(a0)); y0 = cy + r * math.sin(math.radians(a0))
    x1 = cx + r * math.cos(math.radians(a1)); y1 = cy + r * math.sin(math.radians(a1))
    large = 1 if abs(a1 - a0) > 180 else 0
    sweep = 1 if a1 > a0 else 0
    return f"M {x0:.2f} {y0:.2f} A {r} {r} 0 {large} {sweep} {x1:.2f} {y1:.2f}"

# glyph = (advance, [path-d strings]) in local frame, cap height 64, baseline y=64
GLYPHS = {
    "C": (52, [arc_c(26.5, 32, 26.5, 40, 320)]),
    "O": (53, ["M 26.5 5.5 A 26.5 26.5 0 0 1 26.5 58.5 A 26.5 26.5 0 0 1 26.5 5.5 Z"]),
    "D": (60, ["M 5.5 5.5 H 22 A 26.5 26.5 0 0 1 22 58.5 H 5.5", "M 5.5 5.5 V 58.5"]),
    "I": (11, ["M 5.5 0 V 64"]),
    "N": (48, ["M 5.5 64 L 5.5 0 L 42.5 64 L 42.5 0"]),
    "G": (52, [arc_c(26.5, 32, 26.5, 40, 320), "M 46.8 32 H 26.5"]),
    "B": (50, ["M 5.5 5.5 V 58.5",
               "M 5.5 5.5 H 21 A 12.25 12.25 0 0 1 21 30 H 5.5",
               "M 5.5 30 H 24 A 14.25 14.25 0 0 1 24 58.5 H 5.5"]),
    "A": (40, ["M 3 64 L 20 0 L 37 64", "M 10 44 H 30"]),
    "L": (42, ["M 5.5 0 V 58.5 H 36"]),
    "E": (42, ["M 5.5 0 V 64", "M 5.5 5.5 H 36", "M 5.5 29.25 H 30", "M 5.5 58.5 H 36"]),
}
SP = 9  # letter spacing

def word_paths(word):
    parts, x = [], 0.0
    for ch in word:
        adv, ds = GLYPHS[ch]
        for d in ds:
            parts.append((x, d))
        x += adv + SP
    return parts, x - SP

def word_svg_group(word, tx, ty):
    parts, width = word_paths(word)
    lines = [f'    <g transform="translate({tx} {ty})">']
    for lx, d in parts:
        lines.append(f'      <g transform="translate({lx} 0)"><path d="{d}"/></g>')
    lines.append("    </g>")
    return "\n".join(lines), width

def build():
    out = {}
    # stacked wordmark: CODING / BALANCE, left aligned
    l1, w1 = word_svg_group("CODING", 0, 0)
    l2, w2 = word_svg_group("BALANCE", 0, 64 + 26)
    Wm, Hm = int(max(w1, w2)) + 2, 64 * 2 + 26 + 2
    out["wordmark.svg"] = f'''<svg width="{Wm}" height="{Hm}" viewBox="0 0 {Wm} {Hm}" fill="none" xmlns="http://www.w3.org/2000/svg">
  <title>Coding Balance wordmark</title>
  <g stroke="#000000" stroke-width="{W}" fill="none">
{l1}
{l2}
  </g>
</svg>
'''
    # symbol + stacked wordmark, left aligned; symbol = small-size cut (no ticks)
    sym_h = 64 * 2 + 26
    sym_w = int(232 * (sym_h / 120.0))
    gap = int(sym_h * 0.30)
    tx = sym_w + gap
    ty = int((sym_h - 64 * 2 - 26) / 2)
    l1b, w1b = word_svg_group("CODING", tx, ty + 0)
    l2b, w2b = word_svg_group("BALANCE", tx, ty + 64 + 26)
    LW = tx + int(max(w1b, w2b)) + 2
    LH = sym_h + 2
    s = sym_h / 120.0
    out["lockup-stacked.svg"] = f'''<svg width="{LW}" height="{LH}" viewBox="0 0 {LW} {LH}" fill="none" xmlns="http://www.w3.org/2000/svg">
  <title>Coding Balance lockup</title>
  <g stroke="#000000" stroke-width="{W}" fill="none">
{l1b}
{l2b}
  </g>
  <g transform="scale({s:.4f}) translate(-12 -68)">
    <path fill="#000000" fill-rule="evenodd" d="M 72 68 H 184 A 60 60 0 0 1 184 188 H 72 A 60 60 0 0 1 72 68 Z M 72 92 H 184 A 36 36 0 0 1 184 164 H 72 A 36 36 0 0 1 72 92 Z"/>
    <circle cx="128" cy="128" r="30" fill="#000000"/>
  </g>
</svg>
'''
    return out

import io
res = build()
for name, svg in res.items():
    with io.open(name, "w") as f:
        f.write(svg)
    print("wrote", name)
