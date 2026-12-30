# Sync on real iCloud: the runs

What was tried with the app itself (ADR 0012), on CloudKit's Development environment. What iCloud does, step by step, is `make cloud-check`; the trial before all this is in `research/spike/sync-trial`. Crashes and a full disk are in `crash-safety.md`.

**Where it stands (29 December 2026):**
- a Mac and an iPhone: every scenario passes, but iOS never woke the app in the background;
- two copies of the Mac app on one Mac: every scenario passes that doesn't need an iPhone;
- not tried: what a person has to do by hand (below), the Production environment, a Developer ID build and TestFlight.

## How to run them

```
make app-run-icloud ARGS="-LibraryFolder /tmp/a -ICloudZones Try-"   # builds the Mac app, signed for iCloud
make ios-device ICLOUD=YES                                          # builds it for the iPhone, and installs it
eval/cloud/devices.py list                                          # the scenarios
eval/cloud/devices.py all                                           # Mac and iPhone
eval/cloud/devices.py --two-macs --arg=-SyncEvery --arg=10 all      # two copies on this Mac
```

- **Nothing of the person's is touched.** Both apps get a library of their own and zones of their own (`Run…`), removed at the end. `-SyncRun YES` (Debug builds only, `SyncRun.swift`) makes the app do what the script writes in a file, and log what it shows.
- **What stays:** the recording that `delete` deletes is in the Mac's Trash (with `--two-macs`, twice), and on the iPhone the sound file `Documents/sync-input/talk.wav`.
- **The iPhone must be unlocked** when a run starts, and again after `background`. It asks once for the local network. `--wait 55` waits that many minutes for the unlock. Name the device with `IOS_DEVICE`: that also wakes a connection over wifi.
- The logs and `results.json` are in `build/cloud-devices/<time>/`.
- `kills` and `full` work with `--two-macs` only, and aren't in `all`. `background` is for the iPhone only.
- **Two copies on one Mac are one device to iCloud.** It doesn't notify the device a change came from, so no notification arrives between them. A change waits for the timer, which `-SyncEvery 10` sets to 10 seconds; without it, that's 3 minutes.

## A Mac and an iPhone

M1 Max and iPhone 17 Pro on the same wifi, both apps in front, sound from a file, and the usual fetch every 3 minutes. So what arrives within seconds was brought by a notification.

| Tried | Result |
|---|---|
| Recorded on the Mac, about 40 s | on the iPhone after Stop: text 27.3 s, sound 29.0 s. That includes the final pass on the Mac |
| Recorded on the iPhone, about 40 s | on the Mac after Stop: text 4.7 s, sound 5.8 s, the final pass included |
| The same recording changed on both while sync was off | the fix, the title, the speaker's name and the word for the list are all there, on both |
| A title changed on the Mac | on the iPhone after 5.1, 5.1 and 5.6 s, each with a notification |
| A title changed on the iPhone | on the Mac after 3.0, 5.1 and 4.5 s, each with a notification |
| "Opnemen" on the iPhone while the Mac records | refused three times out of three, with the Mac's name, after 0.2 to 0.4 s |
| "Opnemen" on the Mac while the iPhone records | refused three times out of three, with the iPhone's name, after 0.5 to 2.3 s |
| "Opnemen" on both at once (at most 0.3 s apart) | one goes on, all three times |
| Kept on this device again | the other one keeps it, as private, after 6.0 s |
| Deleted | gone on the other after 5.5 s |
| Both apps killed in turn, 8 times, while they sent and took in changes | the same on both, every fix there |
| The data in iCloud deleted | sync goes off on both, both keep all 10 recordings; turned on again, nothing has become private |

The iPhone's app wasn't opened by a person: a script gave the commands, and nothing was tapped.

**In the background, iOS didn't wake the app.** With another app in front, first one change in 2 minutes and then five changes in 5 minutes on the Mac brought no notification. The last change was there once the app was opened. iOS decides which silent notifications it passes on, and why it passed on none wasn't looked into. Until that's known, count on the iPhone catching up when it's opened.

## Two copies on one Mac

The same M1 Max, with sound from a file and a fetch every 10 seconds.

| Tried | Result |
|---|---|
| Recorded on one, 104 words | on the other: text after 7.0 and 11.0 s, sound within a second after that. Same text, and the right device's name |
| The same recording changed on both while sync was off | the fix, the title, the speaker's name and the word for the list are all there, on both |
| A title changed | on the other after 6.9 to 10.2 s (six times): the wait for the timer, for the most part |
| "Opnemen" while the other one records | refused all six times, with the other one's name, after 0.4 to 2.6 s; the other one goes on |
| "Opnemen" on both at once (at most 0.04 s apart) | one goes on, all three times |
| Kept on this device again | out of iCloud; the other copy keeps it, as private, after 9.3 s |
| Deleted | gone on the other after 5.8 s |
| The data in iCloud deleted | sync goes off on both, both keep all recordings; turned on again, nothing has become private |

**Notifications** do reach the Mac app: while `eval/cloud/check.sh` (another program) saved and deleted in iCloud, both copies got 20 in 38 seconds. How long one takes between two devices is still to be measured.

The first run, with the timer at its usual 3 minutes and no notifications possible, had the text on the other copy after 88 s.

The checks in the script were made stricter after these runs, and all of these scenarios passed again.

## What the runs found

- **No sound after a full disk had room again,** until the app was started anew (`crash-safety.md`, finding 15). Fixed.
- **A cancelled decode could hang.** The first refusal on the iPhone never ended: the sound file that stands in for the microphone was still being decoded. Stopping the reader from another thread while it was asked for the next buffer sometimes hung: 3 of 240 on the Mac. The app decodes imports the same way, and deleting one that is being read cancels it, so that could have held up the import queue until the app was started again. The decoder now stops the reader itself, between two buffers: none of 720 hung. Test: `aCancelledDecodeAlwaysEnds`.

## Still to do, by a person

The phone has to be locked, or off the wifi:
1. Record on the iPhone with the microphone, and lock it. "Opnemen" on the Mac is refused, with the iPhone's name. (The trial app was seen in all 119 looks with the iPhone locked, and in all 105 without wifi.)
2. The same with wifi off on the iPhone.
3. Stop, and leave the iPhone locked: when do text and sound arrive on the Mac?
4. Aeroplane mode on the iPhone, a change on both, and off again: both changes are there.
5. An hour of recording with sync on: what the battery loses, next to an hour with sync off.
6. With the app closed and Background App Refresh on for it (Settings → General): does a change from the Mac ever arrive before the app is opened?
