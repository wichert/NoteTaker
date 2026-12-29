# Releasing Notulist

- **The Mac app** is downloaded from a public repository and updates itself. The sections up to "When something goes wrong" are about it.
- **The iPhone and iPad app** goes through TestFlight: see "iPhone and iPad (TestFlight)" at the end.

A Mac release is a notarized DMG for first installs and a ZIP that installed copies update from (Sparkle). Both go in a GitHub Release of the public repository `wichert/NoteTaker-releases`. The source stays private. ADR 0008 has the reasons.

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

### 5. iCloud, for sync (ADR 0012)

macOS starts an app with iCloud only if it has a provisioning profile. In the developer account, under Certificates, Identifiers & Profiles:
1. **Identifiers → `biz.simplon.notetaker`:** turn on **iCloud** with CloudKit and the container `iCloud.biz.simplon.notetaker`, and **Push Notifications**.
2. **Profiles → + → Distribution → Developer ID:** for that identifier and your Developer ID Application certificate. Name it exactly **`Notulist Developer ID`**: the Xcode project and `ExportOptions.plist` use that name.
3. Download it, and install it with `scripts/mac-profile.py --install <file>`. That checks it first. Don't open it in the Finder: macOS then takes it for a system setting, and Xcode doesn't see it.

`scripts/mac-profile.py` says whether it's there and right. Make a new one if the certificate or the identifier's capabilities change. Installed copies stop opening when the profile in them expires, so it warns a year ahead.

**The database's schema.** CloudKit has two environments with separate data: Development for `make app-run-icloud` and `make ios-device ICLOUD=YES`, Production for releases and TestFlight. Production has no record types until you deploy them, and without them sync fails in every release.
1. `make cloud-check` saves a record of every type, with every field it uses, in Development.
2. In the [CloudKit Console](https://icloud.developer.apple.com) → the container → Development → Schema → Record Types: check that `Recording`, `Audio`, `Context` and `Key` have the fields `schema`, `deleted` and `content` (**Encrypted** Bytes), and that `Recording` and `Audio` also have `file` (Asset). Remove test types that shouldn't go along, such as `Trial`.
3. **Deploy Schema Changes…** This can't be undone: a type or field in Production can't be removed, or be encrypted later.

Do this before the first release with sync, and again when a new version adds fields to a record. A new field inside `content` needs no deployment, but a higher `SyncRecord.schema` (see `CLAUDE.md`).

**Before the first release with sync,** also:
- run `eval/cloud/devices.py all` again on a Mac and an iPhone, and do what `docs/release/sync-runs.md` lists for a person (a locked iPhone, no wifi, the battery);
- once the schema is in Production: a signed release on a Mac and a TestFlight build on an iPhone, with sync on in both. Everything until now ran in Development.

**A Development build on your own library** (`make app-run-icloud` without `ARGS`) keeps what it remembers of sync in a folder of its own, `Sync-Development`, so a release isn't confused by it. But it opens the same recordings, and its settings for what syncs count for the release too. Delete nothing in it that syncs in the release: the release doesn't hear of that, so other devices keep it.

## Cutting a release

1. **Version.** Raise `MARKETING_VERSION` in the Xcode project: both configurations, for example `0.2.0`. The build number is set by the script: the commit count, so it always goes up, as Sparkle needs.
2. **Release notes.** Write `apps/apple/release/notes/<version>.md`: a few lines, in Dutch, then English. Installed copies show them in the update window.
3. **Commit.** `make release` refuses a tree with changes.
4. **`make release`** (about 15 minutes, most of it the notarization). It:
   - builds the Rust core and archives the app;
   - checks it: signature, hardened runtime, entitlements, iCloud and its profile, nested code, Info.plist, the Rust library's exports (`scripts/check-release.sh`);
   - notarizes and staples the app and the DMG;
   - checks both with Gatekeeper, including a copy marked as downloaded.
5. **`make appcast VERSION=<version>`.** It signs the ZIP with your update key and adds the version to `apps/apple/release/appcast.xml`. Commit that file: it is the record of every published version.
6. **Install the DMG on a clean Mac**, or a new user account, and open it. It must open with no warning beyond "downloaded from the internet".
7. **`make publish VERSION=<version>`.** It asks before uploading the DMG, ZIP, `appcast.xml` and `SHA256SUMS` as release `v<version>`. Installed copies see the update at their next check, about once a day, or with Notulist → Zoeken naar updates….

## When something goes wrong

- **Notarization refused:** the log is in `build/release/<version>/notarize-app-log.json`. The usual cause is nested code without the hardened runtime or a timestamp; `scripts/check-release.sh` checks for both first.
- **"no provisioning profile", or something is wrong with it:** see "iCloud, for sync" above.
- **A signed app is ended at once when it's opened:** its profile may not allow the entitlements, or has expired. `scripts/check-release.sh` checks for this first.
- **A bad release is out:** publish a fixed version with a higher number. Deleting the GitHub release makes the previous one "latest" again, but copies that already updated stay on the bad one until the next update.

## iPhone and iPad (TestFlight)

```
make ios-release-unsigned   # build and check, without signing; CI runs it on every push
make ios-release            # signed IPA, checked → build/release-ios/<version>/; uploads nothing
make ios-upload             # the same, then validate and upload to TestFlight (asks first)
```

ADR 0011 has the reasons. **Not done yet (December 2026):** no signed IPA has been exported, and nothing has been uploaded. The steps after the archive are written, but haven't run for real.

### One-time setup

1. **The app's identifiers.** `biz.simplon.notetaker` (the app) and `biz.simplon.notetaker.activity` (its Live Activity) must be in the team's developer account, under Certificates, Identifiers & Profiles → Identifiers. Automatic signing adds them if they are missing. The app's needs iCloud and Push Notifications, and CloudKit's schema must be in Production: see "iCloud, for sync" above.
2. **The app record.** In App Store Connect → Apps → + → New App: platform iOS, bundle ID `biz.simplon.notetaker`, primary language Dutch, a name and an SKU of your choice. The Live Activity needs no record of its own: it is inside the app.
3. **An App Store Connect API key.** The one made for notarization (above) works if its role allows enough.
   - **Role:** the script also signs with this key, and may make the profiles and the certificate with it. Use **Admin** for that. A Developer key may only be enough for the upload.
   - **Place:** `~/.appstoreconnect/private_keys/AuthKey_<KEYID>.p8`, readable only by you (`chmod 600`). Never in the repository.
   - **Name it** in the shell that makes the release:
     ```
     export ASC_KEY_ID=<KEYID> ASC_ISSUER_ID=<ISSUER-ID>
     ```
   - `make ios-release` works without a key: it then signs with the account in Xcode → Settings → Accounts.
4. **The Apple Distribution certificate.** Automatic signing makes one, if the account or key has the right to. Or make it by hand: Xcode → Settings → Accounts → Manage Certificates… → + → **Apple Distribution**.
5. **The testers.** In App Store Connect → the app → TestFlight, make an **internal** group and add the testers. They must be users of the team in App Store Connect. Internal builds need no review by Apple.

Export compliance needs no answer per build: `ITSAppUsesNonExemptEncryption` is false in `apps/apple/iOS/Info.plist`, because the app uses only Apple's own encryption (HTTPS, iCloud, CryptoKit). Change it if that changes.

### Cutting a TestFlight build

1. **The numbers from a phone** (`docs/release/base-iphone.md`) and the sync runs (`docs/release/sync-runs.md`) come before the first build.
2. **Version.** The same `MARKETING_VERSION` as the Mac app. The build number is the commit count, and it must be higher than that of the last upload of the same version: App Store Connect refuses the same or a lower number. So every upload needs a new commit, and uploads are made **from main only**: a branch has more commits than main has once it is squashed into it. `make ios-upload` refuses a commit that isn't on `origin/main`.
3. **Commit.** The script refuses a tree with changes.
4. **`make ios-release`** to see that it builds. The result is `NoteTaker-<version>-<build>.ipa`. `scripts/check-release-ios.sh` checks it:
   - bundle IDs, versions, permission texts, background modes, iPad orientations;
   - the Live Activity is in it once, with the app's version;
   - every system function Apple wants a reason for is declared in the privacy manifest;
   - code for devices only, no Sparkle, no measuring mode, the Rust library's exports;
   - signed by our team for the App Store, not for development;
   - iCloud and push, in Production.
5. **`make ios-upload`.** It builds and checks again, has App Store Connect validate the build, and asks before uploading.
6. **In TestFlight,** wait until the build is processed, then give it to the internal group. A build can be tested for 90 days.

### When it goes wrong

- **"No profiles for 'biz.simplon.notetaker' were found"** (and the same for `.activity`), at the export: there is no App Store profile. We saw this in a trial without `-allowProvisioningUpdates`. The script does pass it, so Xcode can make the profiles. If the error stays, the account or key has no right to: check its role, and steps 1 and 4 above.
- **"--upload needs an App Store Connect API key"** or **"no App Store Connect API key at …":** `ASC_KEY_ID` or `ASC_ISSUER_ID` isn't set, or the file isn't in its place.
- **A check fails on the privacy manifest:** new code uses a function that needs a reason. Add it to `apps/apple/iOS/PrivacyInfo.xcprivacy`. The check knows the reasons Apple defines (`scripts/check-release-ios.sh`): App Store Connect refuses any other.
- **"The bundle version must be greater than the previously uploaded version":** a build with a higher number was uploaded before, from a branch for example. Raise `MARKETING_VERSION` (the Mac app's too), or wait until main has more commits.
- **App Store Connect doesn't accept the build:** nothing was uploaded. Fix it, commit and run again.
- **The build doesn't appear in TestFlight:** it is being processed, or was refused after the upload. Apple then sends an e-mail with the reason.
- **A bad build is out:** expire it in TestFlight and upload a fixed one. Testers keep the bad one until they update.
