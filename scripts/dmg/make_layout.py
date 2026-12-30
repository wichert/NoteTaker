#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["ds_store==1.3.4", "mac_alias==2.2.4"]
# ///
"""Makes background.tiff and DS_Store, which set how the window of the DMG looks.

    scripts/dmg/make_layout.py

Run this after changing background.svg or the numbers below, and commit the result. A release only
copies these files (scripts/build-dmg.sh), so it runs no other people's code next to the signing
keys. Needs uv, and rsvg-convert from librsvg.
"""
import pathlib
import subprocess
import sys
import tempfile

from ds_store import DSStore
from mac_alias import Alias

# These have to match build-dmg.sh: Finder looks up the background by the name of the volume, so
# that has no version number in it.
VOLUME = "Notulist"
FILE_SYSTEM = "APFS"
BACKGROUND = ".background.tiff"

WIDTH, HEIGHT = 480, 230
TITLE_BAR = 32
ICON_SIZE = 128
ICONS = {"Note Taker.app": (120, 104), "Applications": (360, 104)}

here = pathlib.Path(__file__).resolve().parent


def run(*command):
    subprocess.run([str(part) for part in command], check=True, stdout=subprocess.DEVNULL)


def make_background(folder):
    images = []
    for scale in (1, 2):
        image = folder / f"{scale}x.png"
        run("rsvg-convert", "--zoom", scale, "--output", image, here / "background.svg")
        images.append(image)
    run("tiffutil", "-cathidpicheck", *images, "-out", here / "background.tiff")


def write_layout(volume):
    with DSStore.open(str(volume / ".DS_Store"), "w+") as store:
        store["."]["vSrn"] = ("long", 1)
        store["."]["bwsp"] = {
            "WindowBounds": f"{{{{200, 200}}, {{{WIDTH}, {HEIGHT + TITLE_BAR}}}}}",
            "ShowPathbar": False,
            "ShowSidebar": False,
            "ShowStatusBar": False,
            "ShowTabView": False,
            "ShowToolbar": False,
            "ContainerShowSidebar": False,
        }
        store["."]["icvp"] = {
            "viewOptionsVersion": 1,
            "backgroundType": 2,
            "backgroundImageAlias": Alias.for_file(str(volume / BACKGROUND)).to_bytes(),
            "backgroundColorRed": 1.0,
            "backgroundColorGreen": 1.0,
            "backgroundColorBlue": 1.0,
            "arrangeBy": "none",
            "gridOffsetX": 0.0,
            "gridOffsetY": 0.0,
            "gridSpacing": 100.0,
            "iconSize": float(ICON_SIZE),
            "labelOnBottom": True,
            "showIconPreview": False,
            "showItemInfo": False,
            "textSize": 13.0,
        }
        for name, position in ICONS.items():
            store[name]["Iloc"] = position


with tempfile.TemporaryDirectory() as temporary:
    folder = pathlib.Path(temporary)
    make_background(folder)
    image = folder / "layout.dmg"
    # The alias to the background stores where the volume is mounted: use the place it gets on
    # everyone's Mac.
    volume = pathlib.Path("/Volumes") / VOLUME
    if volume.exists():
        sys.exit(f"Eject {volume} first.")
    run("hdiutil", "create", "-volname", VOLUME, "-size", "10m", "-fs", FILE_SYSTEM, image)
    run("hdiutil", "attach", image, "-nobrowse")
    try:
        (volume / BACKGROUND).write_bytes((here / "background.tiff").read_bytes())
        write_layout(volume)
        (here / "DS_Store").write_bytes((volume / ".DS_Store").read_bytes())
    finally:
        run("hdiutil", "detach", volume)
