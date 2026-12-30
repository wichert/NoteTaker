# Releasing Notulist

- **The Mac app** is downloaded from this repository's [releases](https://github.com/wichert/NoteTaker/releases) and updates itself. GitHub builds, signs and notarizes it. The sections up to "When something goes wrong" are about it.
- **The iPhone and iPad app** goes through TestFlight, by hand: see "iPhone and iPad (TestFlight)" at the end.

ADR 0008 has the reasons. It works as in [McpDebugger](https://github.com/wichert/McpDebugger/blob/main/CONTRIBUTING.md#making-a-release).

## Making a release

1. **The release pull request.** Every change on `main` with a `feat` or `fix` title updates the pull request `chore(main): release X.Y.Z`. It raises the version (`apps/apple/Config/Version.xcconfig`, for the Mac, iPhone and iPad apps) and adds the changes to `CHANGELOG.md`. The first one appears after the first `feat` or `fix` on `main`: add what was made before that to its description.
   - Its description becomes the release notes, which people see in the update window. To word them better, edit the description right before merging: every later change on `main` writes it again. Change only the text below the heading `## X.Y.Z (date)`, and leave that heading and both `---` lines as they are: release-please finds the notes by them.
2. **Squash-merge it.** This tags the version and makes a draft release, titled "(not ready)". Then, in about 40 minutes:
   - the workflow waits until CI passes for that commit. Nothing is signed before that;
   - `scripts/release.sh` builds the app without CI's caches, checks it (`scripts/check-release.sh`), notarizes it, and checks the DMG and ZIP as Gatekeeper would;
   - `scripts/appcast.sh` makes and signs the update feed, `appcast.xml`;
   - the DMG (first installs), the ZIP and the feed (updates) are added to the draft.
3. **Check the draft** once "(not ready)" is gone from its title:
   - install the DMG on a clean Mac, or a new user account, and open it. It must open with no warning beyond "downloaded from the internet";
   - for the first release, and if a record in iCloud got new fields: is the schema in Production? See "iCloud, for sync".
4. **Publish it.** Installed copies see the update at their next check, about once a day, or with Notulist → Zoeken naar updates….

> [!IMPORTANT]
> Published releases are immutable: files and the tag can't be added, replaced or removed. Fix a mistake with a new version.

The feed holds the notes as they were when it was made. Changing them in the draft doesn't change the update window: the feed is signed.

### Pull request titles

Pull requests are squash-merged and their title becomes the commit message. The version and the notes are made from those, so titles follow [Conventional Commits](https://www.conventionalcommits.org/):

| Title | Effect |
| - | - |
| `feat: Search in all recordings` | New minor version, listed under Features |
| `fix: Keep the last word of a recording` | New patch version, listed under Bug Fixes |
| `feat!: …` | New major version, or minor version before 1.0 |
| `docs: …`, `test: …`, `refactor: …`, `ci: …`, `chore: …` | No release, not in the notes |

Write a `feat` or `fix` title for the people who use the app. A check on the pull request says if a title isn't right.

## Trying it without releasing

- **CI, on every pull request:** `scripts/release.sh --unsigned` builds, checks and packages the app without the certificate. `scripts/rehearse-appcast.sh` then makes and verifies a signed feed with a throwaway key, and checks that a wrong key is refused. Neither has secrets, and nothing is published.
- **On your Mac:** `make rehearse-appcast` does the same.
- **`make release`** makes the real thing on your Mac, signed and notarized, in `build/release/<version>/`. It uploads nothing. It needs the certificate, the notarization credentials and the profile in your own keychain, and a tree without changes.

What only a real release tries: importing the secrets, signing with them, notarization, and adding files to the draft.

### The DMG's window

`scripts/build-dmg.sh` makes the DMG, with the window it opens in: `scripts/dmg/` has its background, and a `DS_Store` with its size and the places of the icons. To change them, edit `background.svg` or the numbers in `make_layout.py`, eject any mounted Notulist DMG, and run:

```
scripts/dmg/make_layout.py
```

This needs `uv` and `librsvg`, both in Homebrew. Commit the files it makes: a release only copies them. `make release-unsigned` makes a DMG to look at, in `build/release/<version>-unsigned/`.

## One-time setup

### 1. Developer ID certificate

In Xcode → Settings → Accounts, pick the team RW4C3Y8FJF, then Manage Certificates… → + → **Developer ID Application**.
- This needs the Account Holder role, or an Admin with access to Developer ID certificates.
- `security find-identity -v -p codesigning` should then list `Developer ID Application: … (RW4C3Y8FJF)`.

McpDebugger signs with the same certificate.

For GitHub, export it with its private key: Keychain Access → My Certificates → right-click it → Export…, as a `.p12` file with a strong password.

### 2. Notarization key

1. In App Store Connect → Users and Access → Integrations → App Store Connect API, create a **Team key** with the **Developer** role. Make one for this repository only, so it can be revoked on its own.
2. Download the `.p8` file. It can be downloaded only once.
3. Note the **Key ID**, the 10 characters in the key's row.
4. Note the **Issuer ID**: one UUID for all your team keys, with a Copy button above the list.

For `make release` on your own Mac, store it in your keychain too, under the name `notetaker` (another name works if you set `NOTARY_PROFILE`):
```
xcrun notarytool store-credentials notetaker --key ~/path/AuthKey_<KEYID>.p8 --key-id <KEYID> --issuer <ISSUER-ID>
```

### 3. Update signing key (Sparkle)

Installed copies only accept a feed and an update signed with this key. It exists: the public half is `SUPublicEDKey` in `apps/apple/macOS/Info.plist`, the private half is in the login keychain of the Mac it was made on.

`make sparkle-tools` shows where Sparkle's tools are. From that folder:
- `generate_keys -p` prints the public key;
- `generate_keys -x <file>` writes the private key to a file, for GitHub and for a backup;
- `generate_keys -f <file>` imports a backup on another Mac.

> [!IMPORTANT]
> Keep a backup of the private key, somewhere safe. GitHub doesn't show a secret again, and if the key is lost, copies already installed can never be updated: they'd need a manual install.

### 4. iCloud, for sync (ADR 0012)

macOS starts an app with iCloud only if it has a provisioning profile. In the developer account, under Certificates, Identifiers & Profiles:
1. **Identifiers → `biz.simplon.notetaker`:** turn on **iCloud** with CloudKit and the container `iCloud.biz.simplon.notetaker`, and **Push Notifications**.
2. **Profiles → + → Distribution → Developer ID:** for that identifier and your Developer ID Application certificate. Name it exactly **`Notulist Developer ID`**: the Xcode project and `ExportOptions.plist` use that name.
3. Download it, and store it in GitHub ("Settings and secrets" below). For a signed build on your own Mac, also install it there with `scripts/mac-profile.py --install <file>`. That checks it first. Don't open it in the Finder: macOS then takes it for a system setting, and Xcode doesn't see it.

`scripts/mac-profile.py` says whether it's on this Mac, and right. Make a new one if the certificate or the identifier's capabilities change. Installed copies stop opening when the profile in them expires, so it warns a year ahead.

**The database's schema.** CloudKit has two environments with separate data: Development for `make app-run-icloud` and `make ios-device ICLOUD=YES`, Production for releases and TestFlight. Production has no record types until you deploy them, and without them sync fails in every release.
1. `make cloud-check` saves a record of every type, with every field it uses, in Development.
2. In the [CloudKit Console](https://icloud.developer.apple.com) → the container → Development → Schema → Record Types: check that `Recording`, `Audio`, `Context` and `Key` have the fields `schema`, `deleted` and `content` (**Encrypted** Bytes), and that `Recording` and `Audio` also have `file` (Asset). Remove test types that shouldn't go along, such as `Trial`. Leave `Users`: CloudKit makes that one itself in every container, and Notulist adds nothing to it.
3. **Deploy Schema Changes…** This can't be undone: a type or field in Production can't be removed, or be encrypted later.

Do this before the first release with sync, and again when a new version adds fields to a record. A new field inside `content` needs no deployment, but a higher `SyncRecord.schema` (see `CLAUDE.md`).

**Before the first release with sync,** also:
- run `eval/cloud/devices.py all` again on a Mac and an iPhone, and do what `docs/release/sync-runs.md` lists for a person (a locked iPhone, no wifi, the battery);
- once the schema is in Production: try the draft's app with sync on, on two Macs if you can. Everything until now ran in Development.

**A Development build on your own library** (`make app-run-icloud` without `ARGS`) keeps what it remembers of sync in a folder of its own, `Sync-Development`, so a release isn't confused by it. But it opens the same recordings, and its settings for what syncs count for the release too. Delete nothing in it that syncs in the release: the release doesn't hear of that, so other devices keep it.

### 5. Settings and secrets in GitHub

Do these before the release workflow is on `main`, in this order. If the environment doesn't exist when the workflow first runs, GitHub makes one that any branch can use.

1. **Settings → Environments → New environment `release`.** Under Deployment branches and tags: Selected branches and tags → add `main`, and nothing else. Workflows on other branches and in pull requests then can't read the secrets.
2. **Settings → General → Pull Requests:** squash merging only, with **Pull request title and description** as the default message.
3. **Settings → General → Releases:** enable release immutability.
4. **The secrets,** in that environment, not as repository secrets:

| Secret | Value | What it allows |
| - | - | - |
| `DEVELOPER_ID_P12` | the certificate with its private key, base64 | signing any Mac software as Simplon B.V. |
| `DEVELOPER_ID_P12_PASSWORD` | the password of that file | |
| `MAC_PROFILE` | the profile `Notulist Developer ID`, base64 | nothing by itself: it is in every copy of the app |
| `NOTARY_KEY` | contents of the `.p8` file | what the Developer role may do in App Store Connect, for all the team's apps |
| `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID` | that key's IDs | |
| `SPARKLE_PRIVATE_KEY` | contents of the file from `generate_keys -x` | signing updates that installed copies accept |
| `RELEASE_PLEASE_TOKEN` | the token below | changing this repository |

`gh` stores a file without showing it:
```
base64 -i certificate.p12 | gh secret set DEVELOPER_ID_P12 --env release
gh secret set DEVELOPER_ID_P12_PASSWORD --env release
base64 -i Notulist_Developer_ID.provisionprofile | gh secret set MAC_PROFILE --env release
gh secret set NOTARY_KEY --env release < AuthKey_<KEYID>.p8
gh secret set NOTARY_KEY_ID --env release
gh secret set NOTARY_ISSUER_ID --env release
gh secret set SPARKLE_PRIVATE_KEY --env release < sparkle.key
gh secret set RELEASE_PLEASE_TOKEN --env release
```
Without a file it asks for the value. Delete `certificate.p12` and `sparkle.key` afterwards; the backup of the update key stays somewhere safe.

**The token** lets release-please make the pull request, the tag and the draft. With the workflow's own token, the checks on that pull request would wait for approval. Make a [fine-grained token](https://github.com/settings/personal-access-tokens/new) for only this repository, with read and write on **Contents**, **Issues** (for labels) and **Pull requests**. When it expires, "Update release pull request" fails after every merge: make a new one, store it, and rerun the job.

Whoever can change `main` can use these secrets. Look at changes to `.github/`, `scripts/` and dependencies with that in mind.

## When something goes wrong

- **"Wait for CI" failed:** CI didn't pass for that commit. If a test failed without a reason in the change, it is flaky: fix it. Rerun CI, then the failed job.
- **"Build the Mac app" failed:** the release stays a draft titled "(not ready)". Rerun the failed job if the problem was temporary, such as a notarization timeout. Otherwise delete the draft, but not the tag, and merge a fix with a `fix: …` title, also when it only changes a script or the workflow: other titles give no new version. Its notes list only what came after the tag, so add those of the failed version to the new release pull request's description, below the version heading.
- **Notarization refused:** Apple's log is in the job's log. The usual cause is nested code without the hardened runtime or a timestamp; `scripts/check-release.sh` checks for both first.
- **"no provisioning profile", or something is wrong with it:** see "iCloud, for sync" above, and store the new one as `MAC_PROFILE`.
- **"the update is not signed":** `SPARKLE_PRIVATE_KEY` doesn't belong to `SUPublicEDKey`.
- **A signed app is ended at once when it's opened:** its profile may not allow the entitlements, or has expired. `scripts/check-release.sh` checks for this first.
- **A bad release is out:** publish a fixed version. Until then, copies that already updated stay on the bad one.
- **GitHub can't build, and a release can't wait:** on your Mac, check out the tag, run `make release`, then make the feed and add the files to the draft:
  ```
  gh release view v<version> --json body --jq .body | scripts/appcast.sh build/release/<version>
  gh release upload v<version> build/release/<version>/NoteTaker-<version>.{dmg,zip} build/release/<version>/appcast.xml
  gh release edit v<version> --title v<version>
  ```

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
3. **An App Store Connect API key.** Not the one for notarization, which is on GitHub and can do less.
   - **Role:** the script also signs with this key, and may make the profiles and the certificate with it. Use **Admin** for that, and keep this key on your Mac. A Developer key may only be enough for the upload.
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

1. **The numbers from a phone** (`docs/release/base-iphone.md`) and the sync runs (`docs/release/sync-runs.md`) come before the first build. Try that build with sync on, together with the released Mac app.
2. **Version.** The same as the Mac app (`apps/apple/Config/Version.xcconfig`): it is raised by the release pull request. The build number is the commit count, and it must be higher than that of the last upload of the same version: App Store Connect refuses the same or a lower number. So every upload needs a new commit, and uploads are made **from main only**: a branch has more commits than main has once it is squashed into it. `make ios-upload` refuses a commit that isn't on `origin/main`.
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
- **"The bundle version must be greater than the previously uploaded version":** a build with a higher number was uploaded before, from a branch for example. Wait until main has more commits, or merge the release pull request.
- **App Store Connect doesn't accept the build:** nothing was uploaded. Fix it, commit and run again.
- **The build doesn't appear in TestFlight:** it is being processed, or was refused after the upload. Apple then sends an e-mail with the reason.
- **A bad build is out:** expire it in TestFlight and upload a fixed one. Testers keep the bad one until they update.
