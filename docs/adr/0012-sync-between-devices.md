# ADR 0012: Sync between a person's devices, through iCloud

Status: proposed (draft, December 2026; mockups in `docs/design/mockups-sync.html`)

## Context
Each device has its own library (ADR 0011, "No sync in v1"). A meeting recorded on the iPhone can't be corrected on the Mac, and nothing keeps two devices from recording the same meeting.

**What is wanted:**
- a recording can be made on either device, and read, played and corrected on the other;
- only one device records at a time;
- a person decides what leaves the device. Today the app says that nothing does.

**Not in this step:** new features on the iPhone. It edits what it can today: titles, speakers' names, a paragraph's speaker, contexts and word lists. Fixing words and suggestions stay on the Mac; their results show on the iPhone.

## What was measured
The trial app is `research/spike/sync-trial`; its README has the runs and all numbers.

- **iCloud works for a Mac app and an iOS app with one container,** both signed for development. Developer ID and the Production environment are still to be tried. Saving a change of 2 MB takes 3 to 13 seconds.
- **Left to itself, the system fetches too late.** With `CKSyncEngine` in automatic mode a saved change reached the Mac after 5 and 10 minutes, and the iPhone after 2 and 5.
- **A device that records is found nearby, with or without wifi.** On the same wifi, the Mac found the iPhone in all 178 looks, 119 of them with the iPhone locked. Without wifi it found a locked iPhone in all 105, directly. That took 0.06 seconds (median) and 1.06 at most.
- **A busy device looks slower.** While test suites ran on the Mac, 9 of 45 looks took 1.8 to 10.8 seconds.
- **A device that leaves the wifi without a goodbye is remembered** by the system for at least 13 minutes. An announcement counts only if it was renewed lately.
- **Asking for changes is quick:** under a second, median. With a fetch a minute, a change was on the other device within about 80 seconds, also on a locked iPhone while it records. A locked iPhone that isn't recording wasn't tried.
- **The app itself, on real iCloud:** two copies on one Mac pass every scenario that doesn't need an iPhone (`docs/release/sync-runs.md`). A Mac and an iPhone pass every one, with a change on the other in 3 to 6 seconds while both apps are in front.
- **Wi-Fi Aware can't be used:** Apple marks the framework unavailable on macOS.

## Decision (proposed)

### 1. The person's own iCloud, off by default
- Sync uses CloudKit's **private database** of the person's iCloud account, in the container `iCloud.biz.simplon.notetaker`. There is no server of ours, and we can't read anything.
- It is **off** until it's turned on in Settings ("Synchroniseren via iCloud").
- **What syncs is chosen per context, as a privacy setting:** "Alleen op dit apparaat bewaren", on until the person turns it off. A recording follows its context or has its own setting.
- **The setting is the person's,** like the title, the context and the recording's own words. A recording or import that finishes keeps what was chosen meanwhile, on disk and in memory (`RecordingStore.save`, `AppModel.replace`). Whether it's sent is decided after that save.
- **Words of a private recording don't leak through its context.** In a context that syncs, "Onthouden in" then starts at "Deze opname", and its words don't count for the context's suggested words.
- **The texts promise no more than is true.** The setting is about sync: "worden niet gesynchroniseerd", not "gaan niet naar iCloud", because an iPhone's own iCloud backup does hold its recordings. iCloud data is end-to-end encrypted only with Advanced Data Protection.

### 2. What is stored
Two custom zones, so the text can be fetched before the sound:

| Zone | Record | Content |
|---|---|---|
| `Library` | `Recording` (id) | The shared part of `recording.json`, in `encryptedValues`, with the device it was made on; `transcript.json` as a `CKAsset` (it can pass the 1 MB limit of a record) |
| `Library` | `Context` (id) | Name, language, words and ignored words, in `encryptedValues` |
| `Library` | `Key` | One random key shared by the person's devices, in `encryptedValues`, for the recorder check. It's the first thing saved, and what makes the zones. Its record name is fixed: a device uses a key it made only once iCloud has saved it, and else takes the one that is there |
| `Sound` | `Audio` (id) | The compact sound (AAC in `.m4a`, about 14 MB an hour). An edit never sends it again, and the text comes first |

- Every record has these fields: `schema` (a number), `deleted`, `content` (encrypted: JSON, compressed, with `editedAt` in it). `Recording` and `Audio` also have `file` (an asset). The app leaves a record with a newer schema alone, and says that it needs an update.
- **Only recordings that are ready are sent.** These stay on the device: `audio-16k.f32`, the journal, `state`, `failure`, `audioFileName`, and `applied` and `midway`. The last two hold the context's whole word list, which may be private; another device searches for its own words.
- **An imported original stays too, and is never replaced.** An imported `.m4a` is called `audio.m4a` as well, so the compact copy is made in `Sync/` and removed once it's sent.
- **No live text on other devices.** The text changes all the time until the final pass, so that would send everything twice.
- **Until the sound is there,** everything that plays or exports it is off. An open page turns it on when the sound arrives.
- A device that needs the 16 kHz sound of a received recording (the search for the same mistake, suggestions) makes it from the `.m4a`. A Mac looks for suggestions once the sound is there, unless the recording says a device already did.
- **No sound is fetched or made while this device records, or with less than 500 MB free.** A recording must never stop because sync filled the disk. The text does come.

**Contexts and recordings**
- Contexts are taken in before recordings.
- A recording whose context isn't known here is shown in the first context, as now, but doesn't use its words or its privacy setting. It isn't searched, and isn't sent until a person moves it or gives it a setting of its own. Deleting it does count for all devices, since it is in iCloud, and the question says so.
- A context that was synced here and is missing without having been deleted (a damaged `contexts.json`) is asked for again.
- Of a context that doesn't sync, neither the name nor the words go along with a recording that does. A suggestion names the document its word came from only if that name is sent anyway: with the recording's own words, or with a context that syncs.
- **A recording that another device made in a context that is private here isn't taken in.** Taking it in would mean taking it out of iCloud for everyone. It comes once the context syncs here. A recording that is here already and is moved to such a context elsewhere stays, and only this device stops syncing it.
- **What is sent is what is on disk, and only if the screen says that it syncs.** So a choice to keep something here counts at once, also when it couldn't be saved.

**Deleted is not the same as no longer synced**
- **A person deletes a recording:** an emptied record marked `deleted` stays, and the `Audio` record goes. Other devices delete theirs too (to the Trash on the Mac), with the base and any version kept beside it.
- **A person's edit that isn't synced yet beats that:** the recording comes back. Losing work is worse than deleting twice. What the app wrote by itself (suggestions, words it searched for) doesn't count as an edit, and doesn't change `editedAt`. A merge that holds an edit nobody has seen yet gets an `editedAt` of its own, a second later than the newest, so that a deletion elsewhere doesn't take it for the version it knew.
- **A person deletes something that is kept on this device:** a copy that is still in iCloud really goes, without a mark, so the other devices keep theirs. The note of a deletion says which of the two it is. If another device let it sync again since, nothing goes.
- **Something that was kept on this device while it was deleted elsewhere stays,** also when a person lets it sync here later: then it's sent again.
- **Deleting while sync is off** is passed on once it's on again, and the question says so. The same goes for keeping something on this device.
- **A deleted context** is marked too. Another device deletes only the recordings that are marked themselves. If others are left in the context, or one is being recorded, the context stays, on that device only. The deletions of its recordings are sent before its own, or a device that looks in between would keep them all.
- **Sync is turned off for a recording or context:** its record is really gone. Another device that has a base for it but finds no record sets its own copy to "Alleen op dit apparaat bewaren", also when it has an edit to send or starts from scratch. It never sends it as new. It does that once: what the person there chooses after that counts. The device that took it out remembers only that there is no record, so letting it sync again at once just works. The base stays, so the versions can be merged if sync is turned on again. A copy that already arrived can't be taken back, and the app says so before it's turned off, also when moving a recording to a private context does it.
- **A sound that was on its way** when its recording was taken out or deleted elsewhere goes too: the device that sent it asks for the recording once more after the upload, and whoever hears of the removal removes the sound again.
- **Data deleted and begun anew is recognized by the `Key`.** When another device has already turned sync on again, iCloud only says that the cursor is too old, and gives new records the same versions as old ones (both seen with `make cloud-check`). Everything not sent again yet would then look like taken out by a person, and become private here. So each round first asks whether iCloud still has the same key, and a device gets or makes the key before it takes in or sends anything else. Only saving a new key makes the zones, so an upload that is going on stops when the person deletes the data.
- **A whole zone is gone** (the person deleted the app's data in iCloud, or reset their encrypted data): sync goes off on this device and says why. The library stays, though Apple's sample code clears it. The bases, the `Key` and the cursors go, and nothing is sent until the person turns sync on again.
- **Another iCloud account:** the same. The app keeps the account's id with the bases. Signing out only pauses; the same account goes on where it was.

### 3. The app asks for changes itself
With plain CloudKit operations (`CloudTransport`), not `CKSyncEngine`. The engine keeps its own cursor and moves it on when a change was handed over, also if that couldn't be saved here; and with `automaticallySync` off, the app does the rest itself anyway. So the app has to:
- **Send** a change within seconds of saving it, and again at each fetch if that failed, no sooner than iCloud allows.
- **Fetch** before it sends, when it opens or comes to the front, and every few minutes while it's in use. A push is a bonus: iCloud sends a silent one for each change, and the app then fetches. With both apps in front, that brings a change over in 3 to 6 seconds. With the iPhone's app in the background, iOS passed on none in the runs, so an iPhone catches up when the app is opened. The device a change came from gets none, and two copies of the app on one Mac are one device in this. One that starts the app without a window does nothing: the library isn't open then.
- **Fetch a sound only when it's missing.** Changes in the `Sound` zone come without the sound itself, or a device would get back every one it had sent.
- **Check the account at the start of each round.** If someone signs in or out halfway, that round stops, so nothing goes to an account that wasn't looked at.
- **Let a long upload make way.** Sending a whole library can take hours. When another round is waiting, the running one stops after the text or sound it's busy with. The next one first fetches and takes out what became private, and then goes on.
- **Go on when iCloud is full,** with everything that needs no room: fetching, deleting and taking out. Sending is tried again after 15 minutes, or when something was removed. If even the mark of a deletion doesn't fit, the recording's sound goes first to make room. Should an edit elsewhere then bring the recording back, a device that has the sound sends it again; if none had fetched it yet, it comes back without sound.
- **Not depend on its memory of what it was doing.** At launch, and when sync is turned on, everything that syncs is compared with its base, and differences are sent. A deletion is noted in `Sync/` before the folder goes, until iCloud has it. It is never concluded from a missing file.
- **On the iPhone,** sending belongs to the background job of a final pass or import, which ends after the text and sound are sent. If iOS ends that job first, the rest goes when the app is next opened, and the recording's page says so.

**Nothing gets lost in between**
- Sync starts only when this copy of the app holds the library's lock and has read the recordings and contexts, also when a push starts it without a window.
- The base and the cursor are saved only after every change that came in is known to be on disk. The saves sync asks for (`AppModel.changeContexts`, `changeRecording`) report their errors. If one fails, both stay as they were, and the app fetches again.

### 4. One recorder at a time: a check between nearby devices
Devices in different places hardly ever record the same meeting. So the check is local, and needs no internet.

- **While recording, also when paused,** a device announces a Bonjour service through Network.framework with `includePeerToPeer`: on the wifi, and directly between devices (AWDL) without one. It stops at Stop, not after the final pass.
- **Its TXT record** has the device's id and name, when the recording started and the time now, renewed every minute, encrypted with the shared `Key`. Someone else's Notulist is ignored. The service has a random name for each recording. Others nearby can still see that a device is recording, and possibly which, through its host name; Settings says so. Check with `dns-sd -L` what is really shown.
- **"Opnemen" starts recording at once, and looks around for the first 2 seconds.** Waiting first would miss the start of a meeting, and a phone locked in those seconds couldn't start at all. If another of the person's devices records, the new recording stops and goes as if it never was (a continued one goes back to interrupted; one that was prepared goes back to its sheet, with its words), and the app says "ada neemt al op. Stop daar eerst." That holds for all recordings, also those that don't sync.
- **Two starts at once:** both see each other, and the lower device id goes on. An announcement says when its own first look is over ("settled"); one that is, or that started more than 4 seconds earlier, goes on whatever its id.
- **The look goes on until 30 seconds after the start,** for a busy device that finds the other one late. After the first 2 seconds a recording isn't stopped any more: both go on, and the screen says "Wichert's iPhone neemt ook op", and keeps looking until that one has stopped.
- **A paused iPhone in the background can't be seen:** iOS suspends the app. So a recording that goes on, by a person or after a call, announces itself and looks again for 30 seconds, without being stopped.
- **It can't check** (no permission, no key yet, nothing heard): it records. A missed meeting is worse than two recordings.
- **An announcement that wasn't renewed for 3 minutes** counts as gone: a crash, or a device that left the network. The look passes it over and goes on, since the system remembers such announcements much longer.
- "Stop" during the look ends the recording as always.
- The permission for the local network is asked when sync is turned on, not at the start of a meeting.

**Why 2 seconds:** twice the longest look on a quiet Mac, and room for two starts at once, since Bonjour needs about a second to announce a new service.

**Two devices recorded at the same time after all.** Each recording is whole and has its own id, sound and text; only the device that made it transcribes it. Nothing is merged or stopped. If two recordings of different devices overlap for more than half of the shorter one, each page says "Tegelijk opgenomen met ada", with a link. For this `recording.json` keeps the stretches in which it really recorded, without the pauses; imports and older recordings have none, and say nothing. Which one to keep is the person's choice.

### 5. The recording's device
`Recording.device` holds an id and the name at that moment, for every new recording and import, synced or not. It's shown with the facts: "Opgenomen met Wichert's iPhone", "Geïmporteerd op ada".
- iOS gives an app only "iPhone" as the name, without an entitlement Apple grants on request. So Settings has "Naam van dit apparaat", which can be changed.
- The id is random and left out of backups: a phone restored from another one is another device.

### 6. Two devices edited the same recording: a three-way merge
Each device keeps the version it last synced, the **base**, with the record's system fields. A device that finds a newer version than its base in iCloud merges, and saves the result only if iCloud hasn't changed again (the change tag in those fields). When iCloud refuses a save, its error comes without the other transcript, so the app fetches the record again before it merges.

`Transcript::merge(base, mine, theirs, prefer)` in the core (`merge.rs`). "Theirs" is iCloud's version. `prefer` is the side with the latest `editedAt`; on a tie, the higher device id.

0. **Shortcuts.** If only one side changed, that side is the result. If the segments differ in number or time (transcribed again, which can't happen today), the preferred side is, and the other version is kept beside it as a file. The same goes without a base (a library copied before sync was on), unless both are equal.
1. **Changes.** Each side's words are compared with the base as one list, not per segment, because a fix can cross segments. Words are equal if their text, times and `edited` are. What lies between equal words is a change. It's split into the edits it was made of: an edit's words begin when the first word they replace did, and end when the last one did. So a fix next to a removed word is a change of its own.
2. **Words.** A change on one side only is made. Changes that touch are both made. Where changes overlap, the preferred side's words are taken for the whole range.
3. **Speakers of words.** Per word, three-way: what one side changed counts; if both did, the preferred one's. A replaced word follows the first word it replaces.
4. **New speakers.** Someone is new on a side if nobody there has kept that number for a word that had it. So a freed number given to someone else is a new person.
   - New speakers of both sides are the same person if they have the same name, or no two names and most of their words in common. Otherwise they are two people.
   - Theirs keep their number, since other devices already have that version. Mine get another one only if theirs is taken.
5. **Merged speakers.** If a side gave all words of speaker x to y, in two or more turns, then what the other side gave to x meanwhile is y's too. One moved turn isn't a merge. Of opposite merges only the preferred one counts.
6. **Nobody had a speaker yet.** The first words given to someone make everybody else speaker 1. That isn't a person's change of all those words, so it doesn't conflict with a choice on the other side.
7. **Sentences.** Whether one ends between two words is decided three-way per gap, so an end stays when the word that had it is removed. A change of speaker always ends one.
8. **Suggestions and ignored ones.** As sets. One that a side ignored doesn't come back because the other side had found it too, and there is one per place: a word list's first, then the preferred side's.

**So something is lost only when both sides changed the same words, the same word's speaker, or the same name.** Then the latest edit wins.

- **Title, context and privacy setting:** three-way per field. **Word lists:** per word.
- **Undo uses the same merge:** base is the transcript after the change, theirs the one before it, mine the one now, and mine is preferred. It takes back that change only, and keeps what came later, from this device or another. One exception: removed words whose neighbours on both sides have been removed since stay away.
- **While a person is busy with an edit** of a recording (the fix window, naming or choosing a speaker), a change that comes in for it waits until the edit is made or cancelled. The places of words and the numbers of speakers in that window are those of the text it was opened on. iOS doesn't tell when a menu is open, so there a speaker chosen in a menu is given in the text the menu was made from, and merged. A number may be someone else's by then: a speaker is whoever says most of their words now.

### 7. Turning it on
- **Contexts with the same name on both devices** ("Algemeen" always is): the app asks whether they are one. Merging says that the recordings here will sync too. Never silently. The context that was in iCloud first keeps its id; the other id stays in `contexts.json` as another name for it, saved before anything else changes. Words with the same text become one.
- **To try it without iCloud:** a Debug build with a library of its own (`-LibraryFolder`) takes `-SyncFolder <folder>`, a stand-in for iCloud that two copies of the app can share. With `-ICloudZones <prefix>` instead, and a build signed for it, they use iCloud itself, in zones of their own.
- **Missing:** a build without the iCloud entitlement, a library given with `-LibraryFolder` (except on that stand-in), and a `contexts.json` that can't be read have no sync.

### 8. Builds
- macOS won't start an ad hoc signed app with iCloud entitlements, and CloudKit ends an app that lacks them. So one build setting, `NOTETAKER_ICLOUD`, chooses the entitlements, the provisioning profile and the value in `Info.plist` that says whether sync is there. It's `NO`, except in signed releases, `make app-run-icloud` and `make ios-device ICLOUD=YES`. Those last two use CloudKit's Development environment, which has other data; what they remember of sync is in `Sync-Development`, apart from a release's `Sync`.
- **`make cloud-check` tries out on iCloud itself what sync counts on** (`SyncTransportCheck`). The unit tests run the same check on `FakeCloud`, so the two stay alike.
- Releases need a Developer ID provisioning profile. The CloudKit schema goes to Production before the first TestFlight or Developer ID build with sync, after a record of each type with every field it uses was saved in Development (`make cloud-check`): fields can't be removed or encrypted later.

## Alternatives
- **A folder in iCloud Drive.** Simpler, but conflicts are per file, and downloads and deletions are out of our hands.
- **A lock in iCloud for recording.** Needs internet at the start of a meeting, and the trial shows how late a change can arrive.
- **The latest version wins, without a merge.** A word fixed on the Mac would be lost to a name given on the iPhone.
- **A CRDT for the transcript.** Merges anything, but every edit, file and version would have to be stored in its form. The base and two versions are enough for one person with a few devices.

## Consequences
- "Alles blijft op deze Mac" and "je opnames verlaten je Mac nooit" are no longer always true. The permission texts (both `InfoPlist.xcstrings`, both `Info.plist`, the project file) and the README drop the promise. In the app it's shown only where it holds; on the recording screen, by that recording's setting.
- The person needs iCloud space: about 14 MB for an hour of recording.
- Containers can't be deleted: `iCloud.biz.simplon.notetaker` exists since December 2026.
- `Transcript::merge` is in the core, so a web or Windows host can use it with another transport.

## Next steps (not in this step)
- Live text of a recording on another device.
- Fixing words on the iPhone (ADR 0011).
- Sharing a context with someone else.
