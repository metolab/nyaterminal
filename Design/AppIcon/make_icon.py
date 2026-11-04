#!/usr/bin/env python3
"""Generates the NyaTerminal icon artwork from one geometry.

The mark is direction 3, "two-line ❯": a cat-eared tilde on the first line (the
shell's home directory, and the "~" in "nya~"), then a ❯ prompt and a cursor on
the second. Everything is drawn as round-capped strokes in a 200-unit box and
scaled up, so every output shares the same numbers.

Run from anywhere:  python3 Design/AppIcon/make_icon.py
Writes the design SVGs next to this script and the Icon Composer bundle that
both app targets build from (Apps/Shared/AppIcon.icon).
"""

import json
import os
import shutil

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, "..", ".."))

# Macaron palette, on white. The dark set is each colour lifted 18% toward white.
PINK, MINT, LAVENDER, PEACH = "#f29bb2", "#7ecfb3", "#ae9be6", "#f6ae8a"
LIGHT_BG, DARK_BG = "#ffffff", "#241e2b"
WEIGHT = 7            # stroke width in the 200-unit box (the user's pick)
SMALL_BOOST = 1.45    # the 16/32 px cut thickens lines and drops the eyes


def lighten(hex_colour, amount=0.18):
    rgb = [int(hex_colour[i:i + 2], 16) for i in (1, 3, 5)]
    return "#" + "".join(f"{round(c + (255 - c) * amount):02x}" for c in rgb)


# Eared tilde, centred on 0,0: a dome for the head, then the wave of the tail.
HEAD = "M-50 12C-50 -8 -38 -16 -26 -16C-12 -16 -6 -8 0 0"
EARS = "M-42.5 -9.5L-46 -34L-34.8 -14.4ZM-16.9 -14.6L-6 -34L-10 -11Z"
WAVE = HEAD + "C8 10 14 16 26 16C40 16 48 4 50 -6" + EARS
EYES = "M-33 3h.01M-19 3h.01"
CHEVRON = "M36 116L62 138L36 160"
CURSOR = "M80 160H124"


def glyph(colours, small=False):
    """The mark in the 200-unit box, as SVG elements."""
    pink, mint, lavender = colours
    k = SMALL_BOOST if small else 1
    s = 1.2  # the tilde is drawn at 1.2x; its stroke is divided back down
    stroke = 'fill="none" stroke-linecap="round" stroke-linejoin="round"'
    parts = [
        f'<g transform="translate(96 74.8) scale({s})">',
        f'<path d="{WAVE}" {stroke} stroke="{pink}" stroke-width="{WEIGHT * k / s:.3f}"/>',
    ]
    if not small:
        parts.append(f'<path d="{EYES}" {stroke} stroke="{pink}" stroke-width="{WEIGHT * 1.1 / s:.3f}"/>')
    parts += [
        "</g>",
        f'<path d="{CHEVRON}" {stroke} stroke="{mint}" stroke-width="{WEIGHT * k:.3f}"/>',
        f'<path d="{CURSOR}" {stroke} stroke="{lavender}" stroke-width="{WEIGHT * k:.3f}"/>',
    ]
    return f'<g transform="translate(4 3)">{"".join(parts)}</g>'


def svg(size, inner, background=None):
    bg = f'<rect width="{size}" height="{size}" fill="{background}"/>' if background else ""
    scale = size / 200
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{size}" height="{size}" viewBox="0 0 {size} {size}">'
        f'{bg}<g transform="scale({scale:g})">{inner}</g></svg>\n'
    )


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    print("wrote", os.path.relpath(path, ROOT))


LIGHT = (PINK, MINT, LAVENDER)
DARK = tuple(lighten(c) for c in LIGHT)

# Design files: full-bleed squares (the OS applies the rounded mask).
write(os.path.join(HERE, "nyaterminal-icon-light.svg"), svg(1024, glyph(LIGHT), LIGHT_BG))
write(os.path.join(HERE, "nyaterminal-icon-dark.svg"), svg(1024, glyph(DARK), DARK_BG))
write(os.path.join(HERE, "nyaterminal-icon-small-light.svg"), svg(1024, glyph(LIGHT, small=True), LIGHT_BG))
write(os.path.join(HERE, "nyaterminal-icon-small-dark.svg"), svg(1024, glyph(DARK, small=True), DARK_BG))
write(os.path.join(HERE, "nyaterminal-mark.svg"), svg(1024, glyph(LIGHT)))

# The shared "nya" wordmark (eared n, tail on the y), for lockups.
wordmark = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="36 26 196 128">'
    f'<g fill="none" stroke-linecap="round" stroke-linejoin="round" stroke-width="{WEIGHT}">'
    f'<path stroke="{PINK}" d="M48 100V80C48 68 54 60 58 58L60 45L68 54Q70 52.5 72 54L80 45L82 58C86 60 92 68 92 80V100"/>'
    f'<path stroke="{PINK}" stroke-width="{WEIGHT * 1.1:g}" d="M63 74h.01M77 74h.01"/>'
    f'<path stroke="{MINT}" d="M106 58L129 100M146 58L121 120C116 134 130 140 150 138L200 134C214 133 222 126 220 114"/>'
    f'<circle stroke="{PEACH}" cx="178" cy="79" r="21"/><path stroke="{PEACH}" d="M199 58V100"/>'
    "</g></svg>\n"
)
write(os.path.join(HERE, "nya-wordmark.svg"), wordmark)

# Icon Composer bundle: a white (or dark) fill with the glyph as one flat layer.
bundle = os.path.join(ROOT, "Apps", "Shared", "AppIcon.icon")
shutil.rmtree(bundle, ignore_errors=True)
write(os.path.join(bundle, "Assets", "glyph.svg"), svg(1024, glyph(LIGHT)))
icon = {
    "fill-specializations": [
        {"value": {"solid": "srgb:1.00000,1.00000,1.00000,1.00000"}},
        {"appearance": "dark", "value": {"solid": "srgb:0.14118,0.11765,0.16863,1.00000"}},
    ],
    "groups": [
        {
            "layers": [{"glass": False, "image-name": "glyph.svg", "name": "glyph"}],
            "shadow": {"kind": "none", "opacity": 0},
            "translucency": {"enabled": False, "value": 0},
        }
    ],
    "supported-platforms": {"squares": "shared"},
}
write(os.path.join(bundle, "icon.json"), json.dumps(icon, indent=2) + "\n")
