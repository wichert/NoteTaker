# Sync trial

Sync between the Mac and the iPhone (ADR 0012, to be written) rests on two things Apple's
documentation doesn't settle. This app, for both devices, measures them before anything is built:

1. **iCloud.** How long does a change take to reach the other device, when the system decides when
   to send and fetch (`automatic`) and when the app does (`manual`)? Developers report slow
   automatic fetching on macOS.
2. **The recorder check.** A device that records says so nearby over Bonjour, on wifi and directly
   between devices (AWDL). Does the other one see it within the 1.5 seconds the app wants to wait,
   also when the iPhone is locked or there is no wifi? What does it cost in battery?

It is not part of the app. It keeps no sound, and logs only times and states: on the Mac in
`~/Library/Logs/SyncTrial/`, on the iPhone in the app's Documents.

## Running it

`run.sh check` compiles both apps and `run.sh local` tries the check with two copies on one Mac.
Neither needs an account, nor does `run.sh mac-check`: the Mac app without iCloud, which is enough
for the recorder check.

`run.sh mac` and `run.sh ios` are signed and use iCloud. **The first time, Xcode registers in the
developer account (team RW4C3Y8FJF):** the app ID `biz.simplon.notetaker.synctrial` with iCloud and
push, and the container `iCloud.biz.simplon.notetaker`. A container can't be deleted, so this is the
one the real app will use. The Mac itself has to be registered as a development device too. The
trial stays in its Development environment, in a zone `Trial`.

Both devices are signed in to the same iCloud account, with Bluetooth and wifi on. Give permission
for the microphone and the local network when asked.

| Run | Mac | iPhone | Then |
|---|---|---|---|
| Same wifi | `run.sh mac -Look YES` | `run.sh ios -Record YES` | 5 minutes unlocked, 10 locked |
| No wifi network | the same, not joined to a network (wifi stays on) | the same | 5 minutes unlocked, 10 locked |
| Other direction | `run.sh mac -Record YES` | `run.sh ios -Look YES` | 5 minutes, both with and without a network |
| iCloud, automatic | `run.sh mac -Cloud automatic` | `run.sh ios -Cloud automatic` | an hour, the iPhone locked for half of it |
| iCloud, manual | `run.sh mac -Cloud manual` | `run.sh ios -Cloud manual` | half an hour |
| Battery | – | `run.sh ios -Record YES`, then with `-Advertise NO` | an hour each, locked, off the charger; turn Record off at the end |

To take the iPhone off the wifi, tap wifi in Control Center: it leaves the network, but devices
can still find each other directly. With `-Readvertise 40` the iPhone announces itself under a new
name every 40 seconds, so the Mac can't have remembered it.

`run.sh report` fetches the iPhone's log and prints the tables; for that it has to be connected, or
on the Mac's network. Name a run with `-LogName run2.jsonl` on the iPhone and the Mac (and
`run2-cloud.jsonl` for a second Mac copy with iCloud), and print it with `run.sh report run2`.
iCloud and the recorder check can run at the same time, but not during a battery run.

## Results

**One Mac, two copies** (29 December 2026, macOS 27.3, `run.sh local`; this says nothing about
wifi or AWDL between two devices):

| The other copy | Looks | Found after |
|---|---|---|
| Has been recording for 2 seconds or more | 52 | 0.03–0.09 s |
| Started just now, or while looking | 2 | about 1 s after it started |
| Started 3 seconds after the last stop, while looking (7 times) | 7 | about 1 s after it started |
| The very first run on this Mac | 1 | 3.8 s |

- Bonjour takes about a second to announce a new service. So with two starts at once, 1.5 seconds
  leaves half a second to spare; between two devices that has to be measured.
- A device that stops is gone at once: no look found one that had stopped.
- The first run was slow once. It wasn't looked into; the app asks for the permission when sync is
  turned on, which also gets a first time out of the way.

**Mac and an iPhone simulator** (the same day, on that Mac, so again without a real connection): 10 of
10 looks found it, 9 of them within 1.5 seconds. The tenth began before the simulator's app did.

**Mac and iPhone, run 1** (29 December 2026, iPhone 17 Pro with iOS 27.3, the same wifi, 15 minutes,
the Mac looking every 5 seconds):

| iPhone | Looks | Found | Within 1.5 s | Median | Longest |
|---|---|---|---|---|---|
| Unlocked | 59 | 59 | 58 | 0.06 s | 4.6 s |
| Locked, recording | 119 | 119 | 119 | 0.05 s | 0.14 s |

- The slow one had begun before the iPhone was recording.
- Looking this often, the Mac may have remembered the iPhone. Run 2 checks that.

iCloud in automatic mode, with records of 2 MB (few, but clear enough):

| | n | Median | Longest |
|---|---|---|---|
| Saved, from the Mac / the iPhone | 4 / 3 | 10 s / 4 s | 12 s / 5 s |
| iPhone to Mac | 2 | 7.8 min | 10.5 min |
| Mac to iPhone | 2 | 3.5 min | 4.7 min |

- So the time goes into fetching: the system waits minutes before it does. The app has to ask for
  changes itself (manual mode).

**Run 2** (the same day; the iPhone under a new name every 42 seconds, on wifi for 6 minutes, then
taken off it for 12 with the screen locked; iCloud in manual mode, fetching once a minute):

- **On wifi** all 45 looks found the iPhone. 9 took 1.8 to 10.8 seconds. All of
  those were in the first 5 minutes, while test suites were running on the Mac; in the 13 minutes
  after, there were none.
- **Without wifi** a locked iPhone is seen directly: 9 of its 18 announcements certainly were. The other
  9 can't be judged. Without a goodbye on the wifi, the Mac remembered an announcement from
  before for at least 13 minutes, and the look stopped at that one.
- **So a look has to pass over announcements that weren't renewed, and go on.** The trial does now
  (`-MaxAge`).
- **iCloud, manual:** asking takes 0.6 to 0.9 seconds (median; once 23). From one device to the other
  took 37 to 47 seconds (median; 81 at most) with one fetch a minute, so nearly all of it is waiting for the next
  one. It also worked with the iPhone locked, off the wifi,
  while it was recording.

**Run 3** (the same day; as run 2, with old announcements passed over; the iPhone locked, and off the
wifi for 11 of the 12 minutes; nothing else running on the Mac):

| | Looks | Found | Median | Longest |
|---|---|---|---|---|
| All | 118 | 118 | 0.06 s | 1.06 s |
| Only directly, without wifi | 105 | 105 | 0.06 s | 1.06 s |
| The first look at each new announcement | 14 | 14 | 0.06 s | 0.98 s |

- So a locked iPhone that records is found without any network, within 1.5 seconds.
- In run 2 the other 9 announcements were hidden by the remembered one, not missed.

**Not measured:**
- a Mac that hasn't looked for hours (here it looked every 6 seconds);
- the other way round: the Mac records and the iPhone looks;
- distance and walls: the devices were near each other;
- a paused iPhone, and iCloud on a locked iPhone that isn't recording;
- a push while the engine is in manual mode;
- Developer ID signing and the Production environment;
- what announcing costs in battery.

These belong to the runs with the real app.
