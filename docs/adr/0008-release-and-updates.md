# ADR 0008: Release and updates: Developer ID, notarization, Sparkle, released by GitHub

Status: accepted (December 2026). Changed before the first release (30 December 2026): GitHub makes the releases, in this repository. Before, they were made by hand on one Mac and published in a separate `wichert/NoteTaker-releases`, because the source was private then.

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

The source repository is public. So are its workflow logs and artifacts, and anyone can open a pull request. An update feed must be readable by every installed copy without credentials.

`wichert/McpDebugger`, another app of the same team, releases automatically from GitHub. The same flow here means one way to learn and maintain.

## Decision

### Signing and notarization
- The Release configuration signs with **Developer ID Application** for team RW4C3Y8FJF: manual signing, the hardened runtime, and a secure timestamp.
- **The entitlements** are the microphone, the calendar (ADR 0010), and iCloud and push for sync (ADR 0012), which need a provisioning profile. Not needed, and so absent:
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
- The scripts only name credentials: the certificate, the provisioning profile, and the notarization credentials stored as `notetaker`. They are in a keychain: a temporary one in the release workflow, the login keychain on a Mac.
- **Version numbers.**
  - `CFBundleShortVersionString` is `MARKETING_VERSION` in `apps/apple/Config/Version.xcconfig`, which release-please raises. It is a file of its own because Xcode doesn't keep the comment in the project file that release-please finds the line by.
  - `CFBundleVersion` is the commit count, set by the script. It always goes up, which Sparkle compares, and a build number maps back to a commit.

### Updates: Sparkle 2
- **Sparkle 2.10.1**, pinned exactly, is a Swift package of the app target only.
  - SttKit and NoteTakerUI stay free of it, so the iOS app and the tests don't carry it.
  - The updater (`SPUStandardUpdaterController`) and its menu item ("Zoeken naar updates…") are in `NoteTakerApp.swift`. They run only in Release builds, outside tests, with a public key set. A Debug build or a test run never looks for updates.
  - Sparkle's own UI comes with Dutch and English. It asks on the second launch whether to check automatically.
- **Update signing.** Every update ZIP is signed with an Ed25519 key, made once with Sparkle's `generate_keys`. The public half is `SUPublicEDKey` in Info.plist. Sparkle refuses an update without a valid signature, on top of the Developer ID check. The feed, with the release notes in it, is signed with the same key (`SURequireSignedFeed`, which needs `SUVerifyUpdateBeforeExtraction`).
- **The feed** is `appcast.xml`, a file of each GitHub release, next to the DMG and the ZIP. `SUFeedURL` is `…/releases/latest/download/appcast.xml`, which serves the newest published release's copy; drafts don't count.
  - It lists only that release (`scripts/appcast.sh`, Sparkle's `generate_appcast`). When a version needs a newer macOS than the one before, copies on the older macOS find nothing: then the feed has to list both.
  - The release notes are embedded. They are English, from the titles of merged pull requests.
- **No delta updates.** At about 25 MB, the full ZIP costs little, and deltas add a failure mode.

### Releasing from GitHub
- **What starts it:** merging the pull request that release-please keeps up to date (`release-please-config.json`). Titles of pull requests follow Conventional Commits (`pr-title.yml`), and the version and the notes come from them.
- **What it makes:** a tag and a draft release (`.github/workflows/release.yml`). A Mac runner builds, signs and notarizes the app, makes the feed, and adds the files to the draft.
- **A person publishes the draft,** after trying it. That replaces the question `make publish` asked. Published releases are immutable.
- **Tests first:** nothing is signed until CI has passed for that commit.
- **No caches:** what is signed is built in that job, from the tagged commit.
- **The secrets** are in the environment `release`, which only `main` can use. The job that signs uses no actions but `actions/checkout`, and uploads no artifacts: those are public too.
- **CI rehearses it** on every pull request, without secrets: `release.sh --unsigned` builds, checks and packages the app, and `scripts/rehearse-appcast.sh` makes and verifies a feed with a throwaway key.

## Consequences
- **GitHub holds the credentials.** Whoever takes over the account, or gets a change onto `main`, can sign software as Simplon B.V. and an update that installed copies accept.
  - The Developer ID certificate was already on GitHub, for McpDebugger.
  - Keeping only the update key on a Mac was considered: control of GitHub would then not be enough to push an update, for one extra step by hand per release. We chose the simpler flow.
- **The update key must be backed up** (`generate_keys -x`). Losing it strands installed copies, which then need a manual install.
- **The source has to stay public.** If it becomes private, installed copies can't read the feed any more. A last version with another `SUFeedURL` would have to come first.
- **iCloud's schema** (ADR 0012) can't be deployed or checked by the workflow. A person does that before publishing a version that needs it.
- **Not sandboxed.** If v2 adopts the sandbox, Sparkle needs its XPC installer services and the `SUEnableInstallerLauncherService` settings.
- **Pinned.** Updating Sparkle is a deliberate change: bump the pin, and check that `check-release.sh` still passes, since Sparkle's helpers are re-signed at export.
- **iOS** has no Sparkle; it updates through TestFlight or the App Store.
- **iOS distribution** (TestFlight first, then the App Store) is decided in ADR 0011. `scripts/release-ios.sh` builds, checks and, when asked, uploads it, by hand (`docs/release.md`). It can become a second job of the workflow once a first build has been uploaded.
