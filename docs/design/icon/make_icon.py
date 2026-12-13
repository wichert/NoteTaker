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


def page_curves(side):
    """Control points of the page's top and bottom edges, spine to outer edge."""
    s = side
    xs = [SPINE_X, SPINE_X + s * 90, SPINE_X + s * 220, SPINE_X + s * EDGE]
    top = [TOP_SPINE, TOP_SPINE - 52, TOP_EDGE - 18, TOP_EDGE]
    bottom = [BOTTOM_SPINE, BOTTOM_SPINE - 48, BOTTOM_EDGE - 16, BOTTOM_EDGE]
    return xs, top, bottom


def bezier(c, u):
    return (1 - u) ** 3 * c[0] + 3 * (1 - u) ** 2 * u * c[1] + 3 * (1 - u) * u**2 * c[2] + u**3 * c[3]


def on_page(side, t, u):
    """A point on a page: t from top (0) to bottom (1), u from spine (0) to edge (1).

    Both edges share their x control points, so blending them gives curves
    that bend the way the paper does.
    """
    xs, top, bottom = page_curves(side)
    return bezier(xs, u), (1 - t) * bezier(top, u) + t * bezier(bottom, u)


def text_line(side, t, u0, u1):
    """A line of writing at height t from u0 to u1, following the curve of the page."""
    pts = [on_page(side, t, u0 + (u1 - u0) * i / 32) for i in range(33)]
    return f"M{pts[0][0]:.1f},{pts[0][1]:.1f} " + " ".join(f"L{x:.1f},{y:.1f}" for x, y in pts[1:])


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


LINE_START = 0.15  # the gutter margin
ROWS = [0.14, 0.28, 0.42, 0.56, 0.70, 0.84]
# The line the quill is writing, and how far along it is.
WRITING_ROW, WRITING_END = ROWS[3], 0.53
NIB = on_page(1, WRITING_ROW, WRITING_END)


def ink_layer():
    lines = []
    # Left page: full of writing. Lines run from the outer edge (u = 0.9)
    # towards the spine; a short one ends a paragraph.
    for t, end in zip(ROWS, [LINE_START, LINE_START, 0.2, LINE_START, 0.52, 0.18]):
        lines.append(text_line(-1, t, end, 0.9))
    # Right page: a few lines, then the one being written.
    for t, end in zip(ROWS[:3], [0.9, 0.88, 0.9]):
        lines.append(text_line(1, t, LINE_START, end))
    lines.append(text_line(1, WRITING_ROW, LINE_START, WRITING_END))
    body = "".join(
        f'<path d="{d}" fill="none" stroke="{INK}" stroke-opacity=".55" stroke-width="15" '
        'stroke-linecap="round" stroke-linejoin="round"/>'
        for d in lines
    )
    return svg(body)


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
        f'<g transform="translate({NIB[0]:.1f},{NIB[1]:.1f}) rotate({QUILL_ANGLE})">'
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
