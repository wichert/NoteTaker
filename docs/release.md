# Releasing Notulist (macOS)

A release is a notarized DMG for first installs and a ZIP that installed copies update from (Sparkle). Both go in a GitHub Release of the public repository `wichert/NoteTaker-releases`. The source stays private. ADR 0008 has the reasons.

```
make release                      # build, check, notarize, package → build/release/<version>/
make appcast VERSION=<version>    # sign the ZIP for updates, add it to the appcast
make publish VERSION=<version>    # upload to wichert/NoteTaker-releases (asks first)
```

`make release-unsigned` builds and checks everything up to signing, with no certificate. CI runs it on every push.

## One-time setup

Do these once, on the Mac that makes releases. None of the secrets pass through a script: they stay in your login keychain, and the scripts use them by name.

### 1. Developer ID certificate

In Xcode → Settings → Accounts, pick the team RW4C3Y8FJF, then Manage Certificates… → + → **Developer ID Application**.
- This needs the Account Holder role, or an Admin with access to Developer ID certificates.
- `security find-identity -v -p codesigning` should then list `Developer ID Application: … (RW4C3Y8FJF)`.

### 2. Notarization credentials

Store them once under the profile name `notetaker` (another name works if you set `NOTARY_PROFILE`).

**With an App Store Connect API key (recommended):**
1. In App Store Connect → Users and Access → Integrations → App Store Connect API, create a **Team key** with the **Developer** role. Admin works too.
2. Download the `.p8` file. It can be downloaded only once: keep it safe, outside the repository.
3. Note the **Key ID**, the 10 characters in the key's row.
4. Note the **Issuer ID**: one UUID for all your team keys, with a Copy button above the list.
5. Run:
   ```
   xcrun notarytool store-credentials notetaker --key ~/path/AuthKey_<KEYID>.p8 --key-id <KEYID> --issuer <ISSUER-ID>
   ```

**Or with your Apple ID and an app-specific password.** Make the password at account.apple.com → Sign-In and Security → App-Specific Passwords, then:
```
xcrun notarytool store-credentials notetaker --apple-id <your Apple ID> --team-id RW4C3Y8FJF
```
It asks for the password.

`xcrun notarytool history --keychain-profile notetaker` checks that it works.

### 3. Update signing key (Sparkle)

Installed copies only accept an update signed with this key.
1. Run `make sparkle-tools` to see where Sparkle's tools are.
2. Run `generate_keys` from that folder. It keeps the private key in your login keychain and prints the public key.
3. Put the public key in `apps/apple/macOS/Info.plist` under `SUPublicEDKey`. Without one, a build never looks for updates and `make release` refuses to build.
4. **Back up the private key:** `generate_keys -x <file>`, kept somewhere safe. If it is lost, copies already installed can never be updated again; they'd need a manual install.

Later:
- `generate_keys -p` prints the public key again.
- `generate_keys -f <file>` imports a backup on another Mac.

### 4. The public releases repository

Create `wichert/NoteTaker-releases`, public, with a README.

`SUFeedURL` in Info.plist points to its latest release's `appcast.xml`: `https://github.com/wichert/NoteTaker-releases/releases/latest/download/appcast.xml`.

## Cutting a release

1. **Version.** Raise `MARKETING_VERSION` in the Xcode project: both configurations, for example `0.2.0`. The build number is set by the script: the commit count, so it always goes up, as Sparkle needs.
2. **Release notes.** Write `apps/apple/release/notes/<version>.md`: a few lines, in Dutch, then English. Installed copies show them in the update window.
3. **Commit.** `make release` refuses a tree with changes.
4. **`make release`** (about 15 minutes, most of it the notarization). It:
   - builds the Rust core and archives the app;
   - checks it: signature, hardened runtime, entitlements, nested code, Info.plist, the Rust library's exports (`scripts/check-release.sh`);
   - notarizes and staples the app and the DMG;
   - checks both with Gatekeeper, including a copy marked as downloaded.
5. **`make appcast VERSION=<version>`.** It signs the ZIP with your update key and adds the version to `apps/apple/release/appcast.xml`. Commit that file: it is the record of every published version.
6. **Install the DMG on a clean Mac**, or a new user account, and open it. It must open with no warning beyond "downloaded from the internet".
7. **`make publish VERSION=<version>`.** It asks before uploading the DMG, ZIP, `appcast.xml` and `SHA256SUMS` as release `v<version>`. Installed copies see the update at their next check, about once a day, or with Notulist → Zoeken naar updates….

## When something goes wrong

- **Notarization refused:** the log is in `build/release/<version>/notarize-app-log.json`. The usual cause is nested code without the hardened runtime or a timestamp; `scripts/check-release.sh` checks for both first.
- **A bad release is out:** publish a fixed version with a higher number. Deleting the GitHub release makes the previous one "latest" again, but copies that already updated stay on the bad one until the next update.
