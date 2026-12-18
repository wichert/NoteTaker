# ADR 0008: Release and updates: Developer ID, notarization, Sparkle from a public releases repository

Status: accepted (December 2026)

## Context
M7 makes Notulist installable by people other than its developers. The choices already made:
- **Distribution:** direct, with Developer ID, not the Mac App Store (M0).
- **Sandbox:** none in v1.
- **Updates:** automatic.
- **Platform:** macOS 27 on Apple silicon.

What the app needs at run time constrains the build:
- the microphone;
- a Rust static library prelinked to export only UniFFI symbols (ADR 0002);
- FluidAudio's Core ML models, downloaded once into Application Support;
- the system language model.

The source repository is private. An update feed must be readable by every installed copy without credentials.

## Decision

### Signing and notarization
- The Release configuration signs with **Developer ID Application** for team RW4C3Y8FJF: manual signing, the hardened runtime, and a secure timestamp.
- **The only entitlement is the microphone** (`com.apple.security.device.audio-input`). Not needed, and so absent:
  - library validation exceptions: everything is linked into the app or signed by the same team;
  - JIT;
  - dyld environment variables.
- `scripts/release.sh` archives and exports with `apps/apple/ExportOptions.plist` (method `developer-id`), then checks the result (`scripts/check-release.sh`) before anything is uploaded:
  - the signature (deep, strict), the team and the timestamp;
  - the hardened runtime, also on nested apps and XPC services;
  - no `get-task-allow` and no unexpected entitlements;
  - the bundle id, the version and the microphone prompt;
  - the update feed and key;
  - that `libstt_ffi` exports only UniFFI symbols.
- It then notarizes the app with `notarytool` and staples it. The DMG is signed, notarized and stapled on its own, so a first install opens without a network check. The result is checked with `spctl`, including a copy carrying the quarantine attribute, as a download would.
- Credentials never pass through the scripts. The certificate and the notarization profile (`notetaker`) live in the release Mac's login keychain, made once by hand (`docs/release.md`). The scripts only name them.
- **Version numbers.**
  - `CFBundleShortVersionString` is the project's `MARKETING_VERSION`, raised by hand.
  - `CFBundleVersion` is the commit count, set by the script. It always goes up, which Sparkle compares, and a build number maps back to a commit.

### Updates: Sparkle 2, from a public releases repository
- **Sparkle 2.10.1**, pinned exactly, is a Swift package of the app target only.
  - SttKit and NoteTakerUI stay free of it, so the iOS app and the tests don't carry it.
  - The updater (`SPUStandardUpdaterController`) and its menu item ("Zoeken naar updates…") are in `NoteTakerApp.swift`. They run only in Release builds, outside tests, with a public key set. A Debug build or a test run never looks for updates.
  - Sparkle's own UI comes with Dutch and English. It asks on the second launch whether to check automatically.
- **Update signing.** Every update ZIP is signed with an Ed25519 key, made once with Sparkle's `generate_keys` and kept in the release Mac's keychain. The public half is `SUPublicEDKey` in Info.plist. Sparkle refuses an update without a valid signature, on top of the Developer ID check.
- **The feed** is a GitHub Release in a public repository, `wichert/NoteTaker-releases`, holding only release files:
  - the DMG, the ZIP, `appcast.xml` and `SHA256SUMS`;
  - `SUFeedURL` is `…/releases/latest/download/appcast.xml`, which always serves the newest release's copy.
  
  The appcast is generated (`scripts/appcast.sh`, Sparkle's `generate_appcast`) from the checked-in `apps/apple/release/appcast.xml`, so every published version stays listed. Release notes are a short Markdown file per version, Dutch then English, embedded in the appcast.
- **Publishing is a separate, confirmed step** (`scripts/publish.sh`). `make release` uploads nothing.
- **No delta updates.** At about 25 MB, the full ZIP costs little, and deltas add a failure mode.

### What CI does
CI builds Release up to signing (`release.sh --unsigned`) and runs the checks that don't need the certificate. Release-only code, such as the updater, is then compiled on every push.

Signed builds are made on the release Mac. CI holds no signing secrets in v1.

## Consequences
- **One Mac makes releases.** Its keychain holds the certificate, the notarization profile and the update key.
  - The update key must be backed up (`generate_keys -x`). Losing it strands installed copies, which then need a manual install.
  - Moving releases to CI later means adding the certificate, an App Store Connect API key and the update key as secrets.
- **Not sandboxed.** If v2 adopts the sandbox, Sparkle needs its XPC installer services and the `SUEnableInstallerLauncherService` settings.
- **Pinned.** Updating Sparkle is a deliberate change: bump the pin, and check that `check-release.sh` still passes, since Sparkle's helpers are re-signed at export.
- **iOS** has no Sparkle; it will update through TestFlight or the App Store.
- **iOS distribution** (TestFlight first, then the App Store) is decided in ADR 0011. `scripts/release-ios.sh` builds, checks and, when asked, uploads it (`docs/release.md`).
