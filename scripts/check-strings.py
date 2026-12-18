#!/usr/bin/env python3
"""Checks the String Catalogs (docs/release/copy-review.md): every literal string the Swift code
shows is in its catalog, translated to Dutch and English, and no entry is marked stale or left
untranslated. A text that varies (by device, "deze Mac" / "deze iPhone", or plural) must have every
variation, and its fallback "other", in both languages; one by device that the Mac shows, a `mac`
case with the Mac's text. The apps' Info.plist texts (permission prompts, the name) must be in
their InfoPlist catalogs. Strings with interpolation are checked by Xcode, not here."""
import glob
import json
import plistlib
import re
import sys

PATTERN = re.compile(
    r'(?:\b(?:Text|Button|Label|Toggle|LocalizedStringKey|LocalizedStringResource)\(|String\(\s*localized:)\s*"((?:[^"\\]|\\.)*)"')
# (Swift sources, their catalog, whether the Mac shows its texts.)
TARGETS = [
    ("apps/apple/Packages/NoteTakerUI/Sources/NoteTakerUI/*.swift",
     "apps/apple/Packages/NoteTakerUI/Sources/NoteTakerUI/Resources/Localizable.xcstrings", True),
    ("apps/apple/macOS/*.swift", "apps/apple/macOS/Localizable.xcstrings", True),
    ("stt/apple/SttKit/Sources/SttKit/**/*.swift", "stt/apple/SttKit/Sources/SttKit/Resources/Localizable.xcstrings", True),
    # The iOS recording's Live Activity (ADR 0011).
    ("apps/apple/Packages/NoteTakerUI/Sources/RecordingActivity/**/*.swift",
     "apps/apple/Packages/NoteTakerUI/Sources/RecordingActivity/Resources/Localizable.xcstrings", False),
]
# (An app's Info.plist, as its INFOPLIST_FILE names it, its catalog, whether it is the Mac's.)
PROJECT = "apps/apple/NoteTaker.xcodeproj/project.pbxproj"
INFO_PLISTS = [
    ("macOS/Info.plist", "apps/apple/macOS/InfoPlist.xcstrings", True),
    ("iOS/Info.plist", "apps/apple/iOS/InfoPlist.xcstrings", False),
    ("iOSActivity/Info.plist", "apps/apple/iOSActivity/InfoPlist.xcstrings", False),
]
# The App Intents' titles are looked up in the app's own bundle, not the package's.
INTENT_TITLES = ("apps/apple/Packages/NoteTakerUI/Sources/RecordingActivity/**/*.swift", "apps/apple/iOS/Localizable.xcstrings")
TITLE = re.compile(r'static (?:let|var) title: LocalizedStringResource = "((?:[^"\\]|\\.)*)"')
SHOWN = re.compile(r"^(NS\w+UsageDescription|CFBundleDisplayName|CFBundleName)$")


def plist_keys(info_plist):
    """The Info.plist keys a person sees: in the file, and set by the targets' build settings."""
    keys = {k for k in plistlib.load(open("apps/apple/" + info_plist, "rb")) if SHOWN.match(k)}
    for block in re.findall(r"buildSettings = \{(.*?)\n\t\t\t\};", open(PROJECT).read(), re.S):
        if re.search(rf"INFOPLIST_FILE = {re.escape(info_plist)};", block):
            keys |= {k for k in re.findall(r"INFOPLIST_KEY_(\w+) =", block) if SHOWN.match(k)}
    return keys


def units(loc, mac, path=()):
    """Every text of a localization, by its place among the variations (("device", "iphone"), or
    ("plural", "one") under a substitution's name): a plain string unit is the place ()."""
    if not isinstance(loc, dict):
        return {path: None}
    found = {}
    if "stringUnit" in loc:
        found[path] = loc["stringUnit"]
    for kind, cases in loc.get("variations", {}).items():
        if not isinstance(cases, dict) or "other" not in cases:
            found[path + (kind, "other")] = None  # every variation needs its fallback
        if kind == "device" and mac and not (isinstance(cases, dict) and "mac" in cases):
            found[path + (kind, "mac")] = None  # else the Mac shows another device's text
        for case, sub in (cases.items() if isinstance(cases, dict) else ()):
            found.update(units(sub, mac, path + (kind, case)))
    for name, sub in loc.get("substitutions", {}).items():
        found.update(units(sub, mac, path + ("substitution", name)))
    if not found:
        found[path] = None
    return found


def where(path):
    return "/".join(path[1::2])


problems = []
catalogs = [(catalog, mac) for _, catalog, mac in TARGETS + INFO_PLISTS] + [(INTENT_TITLES[1], False)]
for catalog, mac in catalogs:
    strings = json.load(open(catalog))["strings"]
    for key, value in strings.items():
        if value.get("extractionState") == "stale":
            problems.append(f"{catalog}: stale: {key!r}")
        if value.get("shouldTranslate") is False:
            continue
        # A variation (by device, or plural) must be in both languages, translated and not empty.
        localizations = value.get("localizations", {})
        for lang in ("nl", "en"):
            if lang not in localizations:
                problems.append(f"{catalog}: no {lang}: {key!r}")
        langs = {lang: units(localizations[lang], mac) for lang in ("nl", "en") if lang in localizations}
        places = set().union(*langs.values()) if langs else set()
        for lang, found in langs.items():
            for place in sorted(places):
                unit = found.get(place)
                ok = unit and unit.get("state") == "translated" and unit.get("value", "").strip()
                if not ok:
                    at = f" ({where(place)})" if place else (" (plain text; the other language varies)" if len(found) > 1 else "")
                    problems.append(f"{catalog}: no {lang}{at}: {key!r}")
for sources, catalog, _ in TARGETS:
    strings = json.load(open(catalog))["strings"]
    for path in glob.glob(sources, recursive=True):
        for m in PATTERN.finditer(open(path).read()):
            key = m.group(1)
            if "\\(" in key:
                continue
            key = key.replace('\\"', '"')
            if key not in strings:
                problems.append(f"{path}: not in {catalog}: {key!r}")
titles = json.load(open(INTENT_TITLES[1]))["strings"]
for path in glob.glob(INTENT_TITLES[0], recursive=True):
    for m in TITLE.finditer(open(path).read()):
        if m.group(1) not in titles:
            problems.append(f"{path}: intent title not in {INTENT_TITLES[1]}: {m.group(1)!r}")
for info_plist, catalog, _ in INFO_PLISTS:
    strings = json.load(open(catalog))["strings"]
    for key in sorted(plist_keys(info_plist) - strings.keys()):
        problems.append(f"apps/apple/{info_plist}: not in {catalog}: {key!r}")
for p in problems:
    print(p)
print(f"check-strings: {len(problems)} problem(s)")
sys.exit(1 if problems else 0)
