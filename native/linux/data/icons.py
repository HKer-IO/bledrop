#!/usr/bin/env python3
"""Writes the Linux icons from one description of the mark: a dot with four arcs.

    python3 icons.py

The colour icon is the mark the phone and Mac apps wear, on a transparent ground. The symbolic ones are one flat
shape for a panel, which recolours them: receiving, and receiving off (a bar across it).
"""
import math
from pathlib import Path

HERE = Path(__file__).parent
ARCS = [(27, "#F5A524"), (54, "#F2933A"), (81, "#EE8250"), (108, "#E8705F")]
SPAN = (84, -17)


def arc(cx, cy, radius, scale=1.0):
    def point(deg):
        rad = math.radians(deg)
        return cx + radius * scale * math.cos(rad), cy - radius * scale * math.sin(rad)

    (x0, y0), (x1, y1) = point(SPAN[0]), point(SPAN[1])
    r = radius * scale
    return f"M{x0:.2f} {y0:.2f}A{r:.2f} {r:.2f} 0 0 1 {x1:.2f} {y1:.2f}"


def colour():
    # No plate behind the mark: a notification, a menu or a launcher gives the ground.
    # The mark is scaled about its own middle to fill the square it used to share.
    cx, cy = 52, 128
    arcs = "\n".join(
        f'    <path d="{arc(cx, cy, radius)}" stroke="{stroke}" stroke-width="6" stroke-linecap="round"/>'
        for radius, stroke in ARCS
    )
    return f"""<svg xmlns="http://www.w3.org/2000/svg" width="192" height="192" viewBox="0 0 192 192" fill="none">
  <g transform="translate(96 96) scale(1.22) translate(-102.5 -90)">
    <circle cx="{cx}" cy="{cy}" r="9" fill="#F5A524"/>
{arcs}
  </g>
</svg>
"""


def band(cx, cy, radius, half):
    """An arc as a filled shape with round ends. Panels recolour fills and leave strokes."""
    def point(r, deg):
        rad = math.radians(deg)
        return cx + r * math.cos(rad), cy - r * math.sin(rad)

    outer, inner = radius + half, radius - half
    (ax, ay), (bx, by) = point(outer, SPAN[0]), point(outer, SPAN[1])
    (cx2, cy2), (dx, dy) = point(inner, SPAN[1]), point(inner, SPAN[0])
    return (
        f"M{ax:.3f} {ay:.3f}A{outer:.3f} {outer:.3f} 0 0 1 {bx:.3f} {by:.3f}"
        f"A{half:.3f} {half:.3f} 0 0 1 {cx2:.3f} {cy2:.3f}"
        f"A{inner:.3f} {inner:.3f} 0 0 0 {dx:.3f} {dy:.3f}"
        f"A{half:.3f} {half:.3f} 0 0 1 {ax:.3f} {ay:.3f}Z"
    )


def symbolic(off):
    cx, cy, scale = 3.0, 12.0, 0.115
    # Plasma recolours what carries ColorScheme-Text, GTK every fill of a -symbolic icon.
    shape = 'class="ColorScheme-Text" fill="currentColor"'
    arcs = "".join(
        f'<path {shape} d="{band(cx, cy, radius * scale, 0.65)}"' + (' opacity="0.35"' if off else "") + "/>"
        for radius, _ in ARCS[:3]
    )
    bar = (
        f'<path {shape} d="M1.99 1.01L14.99 14.01A0.7 0.7 0 0 1 14.01 14.99L1.01 1.99A0.7 0.7 0 0 1 1.99 1.01Z"/>'
        if off
        else ""
    )
    return f"""<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 16 16">
<style id="current-color-scheme" type="text/css">.ColorScheme-Text {{ color: #2e3436; }}</style>
<circle {shape} cx="{cx}" cy="{cy}" r="1.5"/>{arcs}{bar}
</svg>
"""


(HERE / "bledrop.svg").write_text(colour())
(HERE / "bledrop-symbolic.svg").write_text(symbolic(False))
(HERE / "bledrop-off-symbolic.svg").write_text(symbolic(True))
