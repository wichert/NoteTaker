#!/usr/bin/env python3
"""App icon: a quill writing in front of a sound wave (speech becoming text).

Writes the layers of the Icon Composer file (apps/apple/macOS/AppIcon.icon)
as SVG and PNG, plus a flattened preview. Needs rsvg-convert.

    python3 docs/design/icon/make_icon.py

The setup screen draws the same shapes itself, to move them (AppIconDesign in
NoteTakerUI's AnimatedAppIcon.swift): change them there too. AppIconTests
compares its still icon with preview.png.
"""

import json
import pathlib
import subprocess

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]
ICON = ROOT / "apps/apple/macOS/AppIcon.icon"

PAPER = "#fffdf8"
BG_TOP = "#4b95e0"
BG_BOTTOM = "#1b57a3"


def svg(body, defs=""):
    return (
        '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
        f"<defs>{defs}</defs>{body}</svg>"
    )


# --- Layers -----------------------------------------------------------------

# The sound wave: faint bars across the whole icon, centred on it.
WAVE_HEIGHTS = [120, 260, 420, 300, 560, 420, 640, 380, 520, 300, 400, 200, 260, 120]
WAVE_STEP = 54
WAVE_X = 512 - WAVE_STEP * (len(WAVE_HEIGHTS) - 1) / 2
WAVE_OPACITY = 0.18


def wave_layer():
    body = "".join(
        f'<path d="M{WAVE_X + i * WAVE_STEP:.1f},{512 - h / 2:.1f} L{WAVE_X + i * WAVE_STEP:.1f},{512 + h / 2:.1f}" '
        f'stroke="{PAPER}" stroke-opacity="{WAVE_OPACITY}" stroke-width="30" stroke-linecap="round"/>'
        for i, h in enumerate(WAVE_HEIGHTS)
    )
    return svg(body)


# The quill's nib, and the line it has written so far.
NIB = (380, 770)


def ink_layer():
    x0, y, x1, amp = 170, 790, NIB[0], 14
    w = x1 - x0
    line = (
        f"M{x0},{y} C{x0 + w * .18},{y - amp * 2} {x0 + w * .32},{y + amp * 1.6} {x0 + w * .5},{y} "
        f"S{x0 + w * .82},{y - amp} {x1},{NIB[1]}"
    )
    body = (
        f'<path d="{line}" fill="none" stroke="{PAPER}" stroke-opacity=".95" stroke-width="22" '
        'stroke-linecap="round" stroke-linejoin="round"/>'
    )
    return svg(body)


QUILL_ANGLE = 36  # degrees clockwise from straight up
QUILL_SCALE = 1.16
VANE_WIDTH = 1.45  # how much wider than a plain feather


def quill_layer():
    L, v, w = 560, 150, VANE_WIDTH
    defs = (
        '<linearGradient id="vl" x1="1" y1="0" x2="0" y2="0">'
        '<stop offset="0" stop-color="#ffffff"/><stop offset="1" stop-color="#eef3f9"/></linearGradient>'
        '<linearGradient id="vr" x1="0" y1="0" x2="1" y2="0">'
        '<stop offset="0" stop-color="#e3ebf4"/><stop offset="1" stop-color="#c9d7e7"/></linearGradient>'
    )
    # Drawn pointing up from the nib at (0, 0); rotated into place at the end.
    left_vane = (
        f"M0,-{v} C{-34 * w},-{v + 50} {-74 * w},-{v + 150} {-76 * w},-{v + 250} "
        # a notch in the vane
        f"L{-58 * w},-{v + 262} "
        f"C{-62 * w},-{v + 320} {-50 * w},-{L - 80} {-26 * w},-{L - 30} "
        f"C{-14 * w},-{L - 8} {-4 * w},-{L} 3,-{L + 6} "
        f"L3,-{v} Z"
    )
    right_vane = (
        f"M3,-{v + 10} C{26 * w},-{v + 60} {50 * w},-{v + 120} {52 * w},-{v + 190} "
        f"L{40 * w},-{v + 206} "
        f"C{50 * w},-{v + 280} {40 * w},-{L - 70} 3,-{L + 6} Z"
    )
    shaft = f"M-6,-40 L6,-40 L8,-{v + 10} L-8,-{v + 10} Z"
    rachis = f"M0,-{v - 4} C1,-{v + 150} 2,-{L - 120} 3,-{L + 2}"
    barbs = "".join(
        f'<path d="M1,-{y} C{-14 * w},-{y + 8} {-30 * w},-{y + 20} {-44 * w},-{y + 34}" fill="none" '
        'stroke="#c9d7e7" stroke-width="4" stroke-linecap="round"/>'
        for y in (240, 300, 360)
    )
    nib = "M0,0 L-10,-44 L10,-44 Z"
    slit = "M0,-6 L0,-30"
    body = (
        f'<g transform="translate({NIB[0]},{NIB[1]}) rotate({QUILL_ANGLE}) scale({QUILL_SCALE})">'
        f'<path d="{right_vane}" fill="url(#vr)"/>'
        f'<path d="{left_vane}" fill="url(#vl)"/>'
        f"{barbs}"
        f'<path d="{shaft}" fill="#f4efe2"/>'
        f'<path d="{rachis}" fill="none" stroke="#b8c8dc" stroke-width="5" stroke-linecap="round"/>'
        f'<path d="{nib}" fill="#17365e"/>'
        f'<path d="{slit}" stroke="#f4efe2" stroke-width="3" stroke-linecap="round"/>'
        "</g>"
    )
    return svg(body, defs)


# Back to front.
LAYERS = [("wave", wave_layer), ("ink", ink_layer), ("quill", quill_layer)]


def preview():
    """Flattened approximation of the system rendering, for review only."""
    defs = (
        f'<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">'
        f'<stop offset="0" stop-color="{BG_TOP}"/><stop offset="1" stop-color="{BG_BOTTOM}"/></linearGradient>'
        '<clipPath id="sq"><rect x="0" y="0" width="1024" height="1024" rx="226"/></clipPath>'
        '<filter id="sh" x="-20%" y="-20%" width="140%" height="140%">'
        '<feDropShadow dx="0" dy="14" stdDeviation="16" flood-color="#0b2547" flood-opacity=".35"/></filter>'
    )
    body = '<g clip-path="url(#sq)"><rect width="1024" height="1024" fill="url(#bg)"/>'
    for name, _ in LAYERS:
        f = ' filter="url(#sh)"' if name == "quill" else ""
        body += f'<image href="{name}.svg" width="1024" height="1024"{f}/>'
    body += "</g>"
    return svg(body, defs)


def srgb(hex_color):
    r, g, b = (int(hex_color[i : i + 2], 16) / 255 for i in (1, 3, 5))
    return f"srgb:{r:.5f},{g:.5f},{b:.5f},1.00000"


def icon_json():
    """Icon Composer document: the first group is the frontmost."""

    def group(name, glass, opacity):
        return {
            "name": name,
            "layers": [{"image-name": f"{name}.png", "name": name, "glass": glass}],
            "shadow": {"kind": "neutral", "opacity": opacity},
            "translucency": {"enabled": False, "value": 0.5},
        }

    return {
        "fill": {"linear-gradient": [srgb(BG_TOP), srgb(BG_BOTTOM)]},
        "groups": [group("quill", True, 0.5), group("ink", False, 0.0), group("wave", False, 0.0)],
        "supported-platforms": {"squares": ["macOS"]},
    }


def main():
    (ICON / "icon.json").parent.mkdir(parents=True, exist_ok=True)
    (ICON / "icon.json").write_text(json.dumps(icon_json(), indent=2) + "\n")
    assets = ICON / "Assets"
    assets.mkdir(parents=True, exist_ok=True)
    names = {name for name, _ in LAYERS}
    # Layers of an earlier icon would stay in the bundle otherwise.
    for old in assets.glob("*.png"):
        if old.stem not in names:
            old.unlink()
    for old in HERE.glob("*.svg"):
        if old.stem not in names | {"preview"}:
            old.unlink()
    for name, make in LAYERS:
        (HERE / f"{name}.svg").write_text(make())
        subprocess.run(
            ["rsvg-convert", "-w", "1024", "-h", "1024", "-o", str(assets / f"{name}.png"), str(HERE / f"{name}.svg")],
            check=True,
        )
    (HERE / "preview.svg").write_text(preview())
    subprocess.run(
        ["rsvg-convert", "-w", "1024", "-h", "1024", "-o", str(HERE / "preview.png"), str(HERE / "preview.svg")],
        check=True,
    )


if __name__ == "__main__":
    main()
