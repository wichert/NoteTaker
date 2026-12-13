#!/usr/bin/env python3
"""Checks the String Catalogs (docs/release/copy-review.md): every literal string the Swift code
shows is in its catalog, translated to Dutch and English, and no entry is marked stale or left
untranslated. Strings with interpolation are checked by Xcode, not here."""
import glob
import json
import re
import sys

PATTERN = re.compile(
    r'(?:\b(?:Text|Button|Label|Toggle|LocalizedStringKey|LocalizedStringResource)\(|String\(\s*localized:)\s*"((?:[^"\\]|\\.)*)"')
TARGETS = [
    ("apps/apple/Packages/NoteTakerUI/Sources/NoteTakerUI/*.swift",
     "apps/apple/Packages/NoteTakerUI/Sources/NoteTakerUI/Resources/Localizable.xcstrings"),
    ("apps/apple/macOS/*.swift", "apps/apple/macOS/Localizable.xcstrings"),
]
problems = []
for sources, catalog in TARGETS:
    strings = json.load(open(catalog))["strings"]
    for key, value in strings.items():
        if value.get("extractionState") == "stale":
            problems.append(f"{catalog}: stale: {key!r}")
        for lang in ("nl", "en"):
            loc = value.get("localizations", {}).get(lang)
            ok = loc and ("variations" in loc or loc.get("stringUnit", {}).get("state") == "translated")
            if not ok and not value.get("shouldTranslate") is False:
                problems.append(f"{catalog}: no {lang}: {key!r}")
    for path in glob.glob(sources):
        for m in PATTERN.finditer(open(path).read()):
            key = m.group(1)
            if "\\(" in key:
                continue
            key = key.replace('\\"', '"')
            if key not in strings:
                problems.append(f"{path}: not in {catalog}: {key!r}")
for p in problems:
    print(p)
print(f"check-strings: {len(problems)} problem(s)")
sys.exit(1 if problems else 0)
