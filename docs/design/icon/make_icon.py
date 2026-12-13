#!/usr/bin/env python3
"""App icon: a quill writing in an open book.

Writes the layers of the Icon Composer file (apps/apple/macOS/AppIcon.icon)
as SVG and PNG, plus a flattened preview. Needs rsvg-convert.

    python3 docs/design/icon/make_icon.py
"""

import json
import math
import pathlib
import subprocess

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]
ICON = ROOT / "apps/apple/macOS/AppIcon.icon"

INK = "#1d4a80"
BG_TOP = "#4b95e0"
BG_BOTTOM = "#1b57a3"

# The book: two pages over a page stack and a cover, spine at x = 512.
SPINE_X = 512
TOP_EDGE, TOP_SPINE = 380, 430  # y of the page top at the outer edge and at the spine
BOTTOM_EDGE, BOTTOM_SPINE = 752, 800
EDGE = 318  # half the width of the open book


def page(side, dx=0, dy=0, lift=0):
    """One page; side is -1 (left) or 1 (right). dx/dy grow it for the stack."""
    s = side
    ex = SPINE_X + s * (EDGE + dx)
    ts, te = TOP_SPINE + lift, TOP_EDGE + dy * 0.4
    bs, be = BOTTOM_SPINE + dy, BOTTOM_EDGE + dy
    return (
        f"M{SPINE_X},{ts} "
        f"C{SPINE_X + s * 90},{ts - 52} {SPINE_X + s * 220},{te - 18} {ex},{te} "
        f"L{ex},{be} "
        f"C{SPINE_X + s * 220},{be - 16} {SPINE_X + s * 90},{bs - 48} {SPINE_X},{bs} Z"
    )


def text_line(side, t, x0, x1):
    """A line of writing on a page at height fraction t, from x0 to x1 (0 = spine, 1 = edge)."""
    s = side

    def y_at(u):
        # Interpolate the page curve: top and bottom edges bow like the page.
        # Nearly straight across the page, dipping into the gutter near the spine.
        sag = 34 * math.exp(-u / 0.12) - 8 * math.sin(math.pi * u)
        top = (1 - u) * (TOP_SPINE - 34) + u * TOP_EDGE + sag
        bot = (1 - u) * (BOTTOM_SPINE - 34) + u * BOTTOM_EDGE + sag
        return top + t * (bot - top)

    pts = []
    for i in range(9):
        u = x0 + (x1 - x0) * i / 8
        pts.append((SPINE_X + s * EDGE * u, y_at(u)))
    d = f"M{pts[0][0]:.1f},{pts[0][1]:.1f} " + " ".join(f"L{x:.1f},{y:.1f}" for x, y in pts[1:])
    return d


def svg(body, defs=""):
    return (
        '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
        f"<defs>{defs}</defs>{body}</svg>"
    )


# --- Layers -----------------------------------------------------------------

def book_layer():
    defs = (
        '<linearGradient id="cover" x1="0" y1="0" x2="0" y2="1">'
        '<stop offset="0" stop-color="#f0a646"/><stop offset="1" stop-color="#d4791f"/></linearGradient>'
        '<linearGradient id="stack" x1="0" y1="0" x2="0" y2="1">'
        '<stop offset="0" stop-color="#e9e2d0"/><stop offset="1" stop-color="#d6cdb6"/></linearGradient>'
        '<linearGradient id="pl" x1="1" y1="0" x2="0" y2="0">'
        '<stop offset="0" stop-color="#e8e1cf"/><stop offset=".22" stop-color="#fbf8f0"/>'
        '<stop offset="1" stop-color="#fffdf8"/></linearGradient>'
        '<linearGradient id="pr" x1="0" y1="0" x2="1" y2="0">'
        '<stop offset="0" stop-color="#e8e1cf"/><stop offset=".22" stop-color="#fbf8f0"/>'
        '<stop offset="1" stop-color="#fffdf8"/></linearGradient>'
    )
    body = ""
    for s in (-1, 1):
        body += f'<path d="{page(s, dx=34, dy=50, lift=40)}" fill="url(#cover)"/>'
    for s in (-1, 1):
        body += f'<path d="{page(s, dx=16, dy=24, lift=18)}" fill="url(#stack)"/>'
    for s, g in ((-1, "pl"), (1, "pr")):
        body += f'<path d="{page(s)}" fill="url(#{g})"/>'
    return svg(body, defs)


def ink_layer():
    lines = []
    # Left page: full of writing.
    for i, (t, x0, x1) in enumerate(
        [(0.17, 0.12, 0.86), (0.30, 0.12, 0.88), (0.43, 0.12, 0.80),
         (0.56, 0.12, 0.87), (0.69, 0.12, 0.62), (0.82, 0.12, 0.84)]
    ):
        lines.append(text_line(-1, t, x0, x1))
    # Right page: a few lines, then the one being written.
    for t, x0, x1 in [(0.17, 0.12, 0.86), (0.30, 0.12, 0.80), (0.43, 0.12, 0.52)]:
        lines.append(text_line(1, t, x0, x1))
    body = "".join(
        f'<path d="{d}" fill="none" stroke="{INK}" stroke-opacity=".55" stroke-width="15" stroke-linecap="round"/>'
        for d in lines
    )
    body += f'<path d="{handwriting()}" fill="none" stroke="{INK}" stroke-width="10" stroke-linecap="round" stroke-linejoin="round"/>'
    return svg(body)


NIB = (676, 614)


def handwriting():
    """A cursive stroke along the fourth line of the right page that ends at the nib."""
    x, y = 552, 620
    d = f"M{x},{y} "
    # Loops and arches, like joined-up handwriting.
    d += "c8,-2 14,-12 20,-20 c6,-10 10,-26 2,-26 c-8,0 -10,30 -2,44 "
    d += "c4,-14 12,-24 20,-24 c8,0 4,22 12,22 c8,0 12,-22 20,-22 "
    d += "c8,0 4,22 14,22 c8,0 10,-10 14,-16 "
    d += f"C{NIB[0] - 14},{NIB[1] + 10} {NIB[0] - 6},{NIB[1] + 4} {NIB[0]},{NIB[1]}"
    return d


QUILL_ANGLE = 24  # degrees clockwise from straight up
QUILL_LEN = 560


def quill_layer():
    L = QUILL_LEN
    vane_start = 150
    defs = (
        '<linearGradient id="vl" x1="1" y1="0" x2="0" y2="0">'
        '<stop offset="0" stop-color="#ffffff"/><stop offset="1" stop-color="#eef3f9"/></linearGradient>'
        '<linearGradient id="vr" x1="0" y1="0" x2="1" y2="0">'
        '<stop offset="0" stop-color="#e3ebf4"/><stop offset="1" stop-color="#c9d7e7"/></linearGradient>'
    )
    # Drawn pointing up from the nib at (0, 0); rotated into place at the end.
    left_vane = (
        f"M0,-{vane_start} "
        f"C-34,-{vane_start + 50} -74,-{vane_start + 150} -76,-{vane_start + 250} "
        # a notch in the vane
        f"L-58,-{vane_start + 262} "
        f"C-62,-{vane_start + 320} -50,-{L - 80} -26,-{L - 30} "
        f"C-14,-{L - 8} -4,-{L} 3,-{L + 6} "
        f"L3,-{vane_start} Z"
    )
    right_vane = (
        f"M3,-{vane_start + 10} "
        f"C26,-{vane_start + 60} 50,-{vane_start + 120} 52,-{vane_start + 190} "
        f"L40,-{vane_start + 206} "
        f"C50,-{vane_start + 280} 40,-{L - 70} 3,-{L + 6} Z"
    )
    shaft = f"M-6,-40 L6,-40 L8,-{vane_start + 10} L-8,-{vane_start + 10} Z"
    rachis = f"M0,-{vane_start - 4} C1,-{vane_start + 150} 2,-{L - 120} 3,-{L + 2}"
    barbs = "".join(
        f'<path d="M1,-{y} C-14,-{y + 8} -30,-{y + 20} -44,-{y + 34}" fill="none" stroke="#c9d7e7" stroke-width="4" stroke-linecap="round"/>'
        for y in (240, 300, 360)
    )
    nib = "M0,0 L-10,-44 L10,-44 Z"
    slit = "M0,-6 L0,-30"
    body = (
        f'<g transform="translate({NIB[0]},{NIB[1]}) rotate({QUILL_ANGLE})">'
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


LAYERS = [("book", book_layer), ("ink", ink_layer), ("quill", quill_layer)]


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
        f = "" if name == "ink" else ' filter="url(#sh)"'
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
        "groups": [group("quill", True, 0.5), group("ink", False, 0.0), group("book", True, 0.5)],
        "supported-platforms": {"squares": ["macOS"]},
    }


def main():
    (ICON / "icon.json").parent.mkdir(parents=True, exist_ok=True)
    (ICON / "icon.json").write_text(json.dumps(icon_json(), indent=2) + "\n")
    assets = ICON / "Assets"
    assets.mkdir(parents=True, exist_ok=True)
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
