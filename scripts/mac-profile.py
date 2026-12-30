#!/usr/bin/env python3
"""The Mac app's Developer ID provisioning profile: macOS only starts an app with iCloud
entitlements if it has one (ADR 0012, docs/release.md).

  scripts/mac-profile.py          finds "Notulist Developer ID" among the installed profiles and
                                  checks it, with a certificate in this Mac's keychain
  scripts/mac-profile.py FILE     checks this one (the app's embedded.provisionprofile)
  scripts/mac-profile.py --install FILE
                                  checks a downloaded one and puts it where Xcode looks. Opening it
                                  in the Finder doesn't: macOS takes it for one of its own settings
"""
import datetime
import glob
import hashlib
import os
import plistlib
import shutil
import subprocess
import sys

NAME = "Notulist Developer ID"  # also in the Xcode project and ExportOptions.plist
TEAM = "RW4C3Y8FJF"
APP_ID = f"{TEAM}.biz.simplon.notetaker"
CONTAINER = "iCloud.biz.simplon.notetaker"
FOLDERS = ["~/Library/Developer/Xcode/UserData/Provisioning Profiles", "~/Library/MobileDevice/Provisioning Profiles"]


def read(path):
    out = subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True)
    try:
        return plistlib.loads(out.stdout)
    except plistlib.InvalidFileException:
        return None


def problems(p, identities=None):
    """What is wrong with a profile. `identities`: the certificates it has to have one of."""
    e = p.get("Entitlements", {})

    def values(key):
        v = e.get(key, [])
        return v if isinstance(v, list) else [v]

    if e.get("com.apple.application-identifier") != APP_ID:
        yield f"it is for {e.get('com.apple.application-identifier')}, not {APP_ID}"
    if not p.get("ProvisionsAllDevices"):
        yield "it is not a Developer ID profile (only for some Macs)"
    if CONTAINER not in values("com.apple.developer.icloud-container-identifiers"):
        yield f"it doesn't have the iCloud container {CONTAINER}"
    if not {"CloudKit", "*"} & set(values("com.apple.developer.icloud-services")):
        yield "it doesn't have CloudKit"
    if "Production" not in values("com.apple.developer.icloud-container-environment"):
        yield "it doesn't have CloudKit's Production environment"
    if "production" not in values("com.apple.developer.aps-environment"):
        yield "it doesn't have push notifications (production)"
    # Installed copies don't open any more after that day.
    if p["ExpirationDate"] < datetime.datetime.now() + datetime.timedelta(days=365):
        yield f"it expires within a year, on {p['ExpirationDate']:%Y-%m-%d}"
    if identities is not None and not any(
            hashlib.sha1(c).hexdigest().upper() in identities for c in p.get("DeveloperCertificates", [])):
        yield "this Mac's keychain has no Developer ID certificate that is in it"


def certificates():
    found = subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True)
    return [word for word in found.stdout.split() if len(word) == 40]


def main():
    args = sys.argv[1:]
    install = args[:1] == ["--install"]
    if install:
        args = args[1:]
        if len(args) != 1:
            sys.exit("usage: scripts/mac-profile.py --install FILE")
    if args:
        path, found = args[0], read(args[0]) if os.path.isfile(args[0]) else None
        if found is None:
            sys.exit(f"no provisioning profile at {path}")
        wrong = list(problems(found, certificates() if install else None))
        if install and found.get("Name") != NAME:
            wrong.append(f'its name has to be "{NAME}"')
    else:
        installed = [(f, read(f)) for d in FOLDERS for f in glob.glob(os.path.expanduser(d) + "/*.provisionprofile")]
        named = sorted(((f, p) for f, p in installed if p and p.get("Name") == NAME), key=lambda x: x[1]["CreationDate"])
        if not named:
            sys.exit(f'no provisioning profile "{NAME}" on this Mac: make it once, docs/release.md')
        path, found = named[-1]
        wrong = list(problems(found, certificates()))
    if wrong:
        sys.exit(f'the provisioning profile "{found.get("Name")}": ' + "; ".join(wrong))
    if install:
        folder = os.path.expanduser(FOLDERS[0])
        os.makedirs(folder, exist_ok=True)
        shutil.copy(path, os.path.join(folder, found["UUID"] + ".provisionprofile"))
    print(f'"{found["Name"]}", until {found["ExpirationDate"]:%Y-%m-%d}')


main()
