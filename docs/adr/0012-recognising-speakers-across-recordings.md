# ADR 0012: Recognising the same person in another recording

Status: proposed (draft, December 2026). Research for issue 34; nothing of this is built.

## Context
Speakers are labelled per recording (ADR 0005). "Spreker 1" in one meeting has nothing to do with "Spreker 1" in the next, so a person names the same colleagues again in every recording.

The question: can the app keep a voice profile of a named speaker, and propose that name in a later recording? A wrong name in a report is worse than none, so it should rather propose nothing.

**What is there already:**
- **The speaker pass makes an embedding per speaker, and SttKit drops it.** FluidAudio's `DiarizationResult.speakerDatabase` holds one 256-number WeSpeaker embedding per speaker (the mean of its cluster). It is always filled. `FluidSpeakerEngine.diarize` returns only the turns.
  - With `exposeChunkEmbeddings` it also gives the embeddings behind that mean, one per 10-second window and speaker.
- **`embedSpans` gives the same kind of embedding for any stretch of audio.** The live labels use it (`RunEmbedding`), and `audio-16k.f32` stays with every recording. So a profile can also be made afterwards, from the text a person corrected.
- **No new model** or download is needed.

## Recommendation
**Go after more data. Don't build it yet.**
- The embeddings look good enough to go on: on read Dutch speech, the same reader in another book is far more alike than another reader, with one exception that matters (below).
- But we have **two** people in more than one recording, both reading aloud into their own microphone, and **none** in two real meetings. That cannot set a threshold for a feature whose main demand is "no wrong names".
- The privacy question (below) has to be answered by somebody qualified before this ships, whatever the measurements say.

The smallest next step, and what would make this a go or a no-go, are at the end.

## Measurements
`eval/voices.py` and `apple-eval voices`; how to run them and all conditions are in `eval/README.md`, "Voices across recordings". M1 Max, December 2026.

**The data:**
- **Dutch, read aloud** (Multilingual LibriSpeech, test split): 6 readers. Only 3798 (4 books) and 4429 (3 books) read more than one book.
- **AMI:** 4 real meetings in English, 16 people, one microphone on the table. Nobody is in two of them. Cut in half, they give "the same people met again" at its easiest: same room, microphone and day.
- **Two worse conditions, made from the Dutch audio:** *call* (300–3400 Hz, Opus at 16 kbit/s) and *room* (an echoing room with a fan).

A profile is the mean of the embeddings of about 3 s of speech each. Similarity is their cosine.

### Same person or not, by seconds of speech
Dutch, clean, as long a stretch in the profile as in the new recording. Mean, with the 5th percentile for the same person and the 95th for different people:

| Speech | Same recording | Same book, other chapter | Other book | Other person | Lowest, other book | Highest, other person |
|---|---|---|---|---|---|---|
| 5 s | 0.77 (0.61) | 0.72 (0.54) | 0.72 (0.56) | 0.14 (0.42) | 0.31 | 0.62 |
| 15 s | 0.87 (0.76) | 0.82 (0.70) | 0.82 (0.70) | 0.17 (0.48) | 0.55 | 0.65 |
| 30 s | 0.92 (0.84) | 0.86 (0.77) | 0.86 (0.78) | 0.18 (0.49) | 0.65 | 0.63 |
| 60 s | 0.95 (0.88) | 0.89 (0.79) | 0.89 (0.82) | 0.18 (0.51) | 0.71 | 0.63 |
| 180 s | 0.97 (0.93) | 0.91 (0.82) | 0.91 (0.85) | 0.18 (0.52) | 0.79 | 0.59 |

- **Measuring within one recording flatters.** Another chapter already costs 0.06, as much as another book.
- **Below 30 s the two groups overlap;** at 30 s they touch, and from 60 s there is a gap, here. The shorter side counts most: 180 s against 5 s is 0.81 on average with a low of 0.46.
- **The two readers differ.** At 60 s, 3798 never falls below 0.84 across books, 4429 falls to 0.71.
- **One pair of different readers is close:** 3034 and 3798, two voices of about the same pitch (some 210 Hz), are at 0.57 over all their speech, and up to 0.65 in short stretches. The other 14 pairs are at 0.32 or less.

In the AMI meetings, one meeting's first half of someone's speech against the second half is 0.56 at 5 s, 0.73 at 15 s, 0.82 at 30 s and 0.88 at 60 s: lower than reading aloud, although it is the same meeting. Of 120 pairs of different people, 5 are at 0.4 or more and none at 0.5.

### Worse sound
60 s against 60 s, the same reader in another book: mean (5th percentile).

| Profile from ↓, new recording → | clean | call | room |
|---|---|---|---|
| clean | 0.89 (0.81) | 0.83 (0.76) | 0.80 (0.69) |
| call | 0.83 (0.76) | 0.88 (0.81) | 0.77 (0.63) |
| room | 0.81 (0.72) | 0.78 (0.66) | 0.87 (0.78) |

- **What hurts is a difference between the two recordings,** not bad sound as such. A profile from a call finds the person in the next call.
- In the same echoing room, *different* people also become more alike (95th percentile 0.59, against 0.52 clean).

### From the app's own speakers to a proposal
12 made-up conversations of four readers, 2 minutes each, through the app's speaker pass. Every speaker is matched with the speakers of one other conversation: with their own profile among them (always from another book), and without it, as a stranger. All nine combinations of clean, call and room together:

| Threshold (margin 0.1) | Right name | Wrong name | Stranger given a name | People given a wrong name |
|---|---|---|---|---|
| 0.50 | 1692 of 1728 | 0 | 528 of 3876 | 3 of 6 |
| 0.60 | 1692 of 1728 | 0 | 122 of 3876 | 2 of 6 |
| 0.65 | 1692 of 1728 | 0 | 0 of 3876 | 0 of 6 |
| **0.70** | **1642 of 1728** | **0** | **0 of 3876** | **0 of 6** |
| 0.75 | 1495 of 1728 | 0 | 0 of 3876 | 0 of 6 |
| 0.80 | 1323 of 1728 | 0 | 0 of 3876 | 0 of 6 |

- **The threshold to start from is 0.70, with a margin of 0.1 to the next person.** The highest stranger is at 0.65, so 0.65 fits this data exactly; with embeddings of 10 s instead of 3 s it already lets 6 strangers through. 0.70 keeps some distance. It was picked on the data it is shown on, so it is a guess to be tested, not a result.
- **The margin** prevents the 4 wrong names there are without it, and costs 32 right ones.
- **The misses are not spread out.** All 50 below the threshold are reader 4429 between a call and an echoing room. All 36 stopped by the margin are reader 3798, against profiles from a conversation where 3798 and 3034 were taken for one person.
- **In the AMI halves,** the app's speakers find their own profile in 16 of 16 cases (8 people, at 0.79–0.98), and no stranger gets above 0.58. Across the whole AMI meetings no stranger gets above 0.47 (13 speakers). The room and microphone are the same between halves, so the 16 say little.

**Two people taken for one is a problem of its own, and no threshold solves it.** The table leaves those out. The speaker pass merged 3034 and 3798 in 8 of the 18 conversations they are both in, and in all 6 in the echoing room.
- A merged speaker is offered the name of either: 232 of 612 times at 0.70, still 114 at 0.80.
- 36 of those 232 are worse: the *profile* came from a merged speaker, and the name offered is of somebody who isn't in the recording at all.
- So the voices that are hard to tell apart between recordings are the ones already confused within one. A profile may only be made from speech a person has looked at, and it has to be easy to undo.

### One embedding per person, or several
Profiles from up to 6 recordings in mixed conditions, never from the book being tested:

| Recordings | One mean: same person, 5th percentile / highest stranger | Each kept, best counts |
|---|---|---|
| 1 | 0.72 / 0.65 | 0.72 / 0.65 |
| 2 | 0.77 / 0.65 | 0.79 / 0.65 |
| 3 | 0.81 / 0.64 | 0.83 / 0.65 |
| 6 | 0.83 / 0.64 | 0.89 / 0.65 |

More recordings help. Keeping each one is a little better than averaging, and it is needed anyway to unlearn one (below).

**The speaker pass's own embedding is good enough for the new recording:** compared with profiles made of windows, the right person is at 0.93 (0.94 with windows for both) and the best stranger at 0.66 instead of 0.62 (95th percentiles). Matching therefore costs no extra model run.

### What these numbers don't show
- **They are about 6 readers, and for "the same person elsewhere" about 2.** Thousands of trials with the same few people are not thousands of tests.
  - No stranger named among 6 people means, at 95% confidence, only that fewer than 39% of people would be. With the 10 AMI speakers that were not merged it is 0 of 16: fewer than 18%.
  - For missing somebody who has a profile, 2 people say practically nothing: 0 of 2 would still allow 78%.
  - These bounds suppose the people are a random draw. Volunteers reading for LibriVox are not a draw from anybody's meetings.
- **The chance of a wrong name grows with the number of profiles.** One of 15 Dutch pairs was close. Here a stranger met 2 to 4 profiles, in the AMI runs about 10. Somebody with 50 colleagues in the app has 50 chances per stranger. Relatives, and colleagues with the same accent and pitch, are not in the data.
- **Reading aloud is not talking.** No interruptions, laughter, short turns, colds, or a person walking about. AMI has those, but no person in a second meeting.
- **The hard case of a real meeting is missing:** the same person on a laptop's microphone one day, and through someone else's video call the next. *Call* and *room* are filters over the same clean voice, and in the real thing noise suppression and automatic gain also change it.
- **In a made-up conversation each reader brings a microphone of their own.** That makes the speakers of one conversation easier to tell apart than people around one table.
- **Dutch in meetings has not been measured at all,** nor has an iPhone (where the models run on the Neural Engine only).

## Decision (proposed, for if the data says go)

### What a profile is, and when it is made
- **A voice sample is one embedding of one speaker in one recording:** 256 numbers (1 KB), with the recording, the speaker's number in it, the seconds of speech, and the model it was made with. A **profile** is a person's name and their samples. No audio is copied.
- **Only from a speaker a person named,** and only if that person also chose to keep the voice (below). Never from an unnamed speaker, and never from a proposal nobody answered.
- **From the text as corrected:** the sentences the transcript gives to that speaker, embedded with `embedSpans`. Not from `speakerDatabase`, which holds what the speaker pass thought before anyone corrected it.
- **At least 60 s of speech** in which nobody else speaks. A new recording's speaker needs 30 s to be matched. Both to be confirmed.
- After the final pass only. Live labels stay "Spreker 1, 2, 3": 3 seconds are too few.

### Per context, not per library
- Profiles belong to a context (ADR 0010), and a recording is matched only with those of its own context.
- **Why:** contexts keep one client out of another client's meeting, and a name turning up in the wrong one would tell something. Fewer profiles also means fewer wrong names.
- **Trade-off:** a colleague in two contexts is named twice.
- Moving a recording to another context takes its samples along. Deleting a context deletes its profiles.

### Matching: propose, never set
- After diarization, each new speaker's embedding is compared with the samples in the context; a person's best sample counts. A name is proposed at 0.70 or more, and 0.1 above the next person.
- **One name goes to one speaker.** If two speakers match one person, only the best is proposed, or neither when they are close: the pass may have split one person, and merging is the user's decision.
- **It is pure arithmetic, so it goes in the core** (next to `speakers.rs`), with the thresholds. The host passes the embeddings.
- **A proposal is stored with the speaker in the transcript,** as `Transcript.suggestions` is (ADR 0007), and left out of the JSON when empty. Until someone accepts it, the speaker is "Spreker 2" everywhere, exports included.
- **Accepting** is naming the speaker: a person's act, undoable. **Refusing** is remembered for that speaker in that recording, and not proposed again.

### A wrong name: correcting and unlearning
- **Samples are never blended into one number.** Each stays tied to its recording and speaker, so taking one out leaves the profile exactly as if it had never been there.
- **A sample follows the transcript.** When the speaker gets another name, is merged, or gets or loses paragraphs or words (`set_speaker`, `give_words`), its sample is dropped and made again from the corrected text, for the new name. Undo does the same the other way.
- **Accepting a proposal adds a sample** only if that person's voice is being kept already. A name accepted by mistake therefore can teach the profile a wrong voice; correcting it takes that away again. Names it had led to in other recordings were each accepted by a person, and stay.

### The model it was made with
- Every sample carries a stamp: the embedding model's checksum (`provenance.json` has it) and how the windows are cut. **Samples with different stamps are never compared**: the numbers would mean nothing, without an error to show it.
- After a model update, samples are made again from `audio-16k.f32` of the recordings they came from, in the background. Until then that person isn't proposed.
- To be checked: whether a Mac (GPU) and an iPhone (Neural Engine) give the same numbers closely enough.

### Storage, deletion, backup, export
- **`voices.json` next to `contexts.json`,** written atomically, set aside when it can't be read, and never overwritten then, as `contexts.json`. Not in `recording.json`: a recording's folder may be copied or handed on.
- **Deleting a recording deletes its samples at once,** also when the recording itself goes to the Trash. A person without samples left is removed.
- **Left out of backups** (`isExcludedFromBackup`, as the models are on iOS). Otherwise a voice somebody deleted comes back with an old backup. The price is small: names and audio are in the backup, so the voices can be learned again.
- **Never exported,** not in a transcript, a diagnostic file or a measurement report. No sharing of profiles between people or devices.

### Off by default
- One setting, off. Turning it on learns nothing from older recordings.
- **Then still a choice per person:** keeping someone's voice is a separate tick when naming them, not ticked beforehand.
- **Turning it off deletes every kept voice.** "Off" that keeps them would not be what a person expects.

### What the UI says
Dutch first, no technical words; "stem", never "profiel", "biometrie" or a percentage. To be tried on people.

| Where | Dutch | English |
|---|---|---|
| Setting | Stemmen herkennen | Recognize Voices |
| Under it | Notulist kan de stem bewaren van iemand die je een naam geeft, en die naam de volgende keer voorstellen. De stemmen blijven op deze Mac. Vraag het de mensen eerst. | Notulist can keep the voice of someone you name, and suggest that name next time. The voices stay on this Mac. Ask people first. |
| When naming | Stem van Anna bewaren, om haar of hem de volgende keer te herkennen | Keep Anna's voice, to recognize them next time |
| At the speaker | Is dit Anna? · Ja · Nee | Is this Anna? · Yes · No |
| List in Settings | Bewaarde stemmen: Anna, uit 3 opnames | Kept voices: Anna, from 3 recordings |
| Delete one | Stem van Anna verwijderen? De naam blijft in je opnames staan. | Delete Anna's voice? The name stays in your recordings. |
| Turning it off | Alle bewaarde stemmen worden verwijderd. De namen in je opnames blijven staan. | All kept voices will be deleted. The names in your recordings stay. |

"Deze Mac" gets its device variations, as elsewhere.

## Privacy: a question to have answered, not an answer
This describes the question. It is not legal advice, and it was written without any.

- **A voice profile is made to tell who somebody is.** The GDPR calls personal data from technical processing of someone's physical or behavioural characteristics, with which they can be uniquely identified, biometric data (art. 4(14)). Processing it *for the purpose of uniquely identifying a person* falls under the special categories of art. 9: forbidden, unless one of its exceptions applies. Explicit consent is one.
- **The people it is about are not the user.** The user turns on a setting; it is their colleagues' and clients' voices that are kept. A tick by the user is not those people's consent. In a meeting with one's employer, whether consent is freely given is itself a question.
- **Keeping it on the device helps, but does not settle it.** Nothing reaches us or anyone else. The user, or their employer, may still be the one responsible. The exception for purely personal or household use (art. 2(2)(c)) may cover a family's recordings, and probably not meetings at work.
- **People can ask** what is kept about them, and have it deleted. The list with one delete per person is meant for that.

**To ask somebody qualified, before anything ships:**
1. Does the app need more than the tick and the sentence "Vraag het de mensen eerst", for instance a text the user can show or send?
2. What is our own role, as the maker of an app that keeps this only on the user's device?
3. Is matching itself allowed for people without a profile? To find out that somebody is a stranger, their voice is compared too.
4. Do Dutch rules (UAVG, art. 29 on biometric data) or an employer's works council add anything?
5. Do the labels *within* a recording (ADR 0005), which keep embeddings in the journal while recording, raise the same question?

## Alternatives
- **Offer the names, not the voice.** In "Naam geven", list the names used before in this context, and with "Agenda gebruiken" those of the invitation. It takes away the typing, though not the listening, needs no biometric data, and is never wrong by itself. **It is worth doing whatever happens here.**
- **Let the speaker pass know the voices beforehand** (enrolment, as FluidAudio has for Sortformer and LS-EEND). Those have a much higher error on meetings (ADR 0005), and a known voice would then steer who said what, unseen.
- **Score with PLDA instead of cosine** (`rho128`, which VBx uses itself). It may separate close voices better. Not measured; with two people across recordings a gain could not be seen anyway.
- **Set the name when very sure.** No: the merged speakers score high and are wrong.

## Next step
**1. Measure on people who really meet twice.** No app code; the tools are ready, and the commands are in `eval/README.md`.
- **The other AMI sessions of the same groups** (ES2004, IS1009, TS3003 and EN2002, b to d): with the four we have, 16 meetings with about 16 people in up to four each, from the table microphone and from the headsets.
- **Our own recordings, in Dutch:** at least 10 people in two or more meetings each, among them a video call and a meeting around a table. Private, never in the repository, and with those people's consent.

The rules are fixed now, before the data is seen: 60 s for a profile, 30 s for a match, 0.70 and 0.1.

| | |
|---|---|
| **Go** | No stranger and no known person given a wrong name, merged speakers left out, among 29 people or more (then fewer than 10% at 95% confidence); and the right name proposed for at least 70% of speakers with a profile |
| **No-go** | A wrong name for 2 people or more; or a threshold that avoids it proposes fewer than half |
| **In between** | Change the rule, then test it on people who were not used to choose it |

AMI's 16 people and 10 of our own are not 29. Getting there takes a few more groups; until then, the honest conclusion can only be "no reason to stop".

**2. Have the privacy questions answered.** This can start at once, and a "no" saves the rest.

**3. Offer earlier names in "Naam geven"** (the first alternative), as an issue of its own.

## Consequences
- Nothing changes in the app, the core or the library now.
- `apple-eval` depends on FluidAudio directly for `voices`, because SttKit leaves out the speaker pass's embeddings. If this is built, SttKit gets them out of `diarize`, and the tool can go back to SttKit only.
- If it is built, the app keeps data about people who don't use it. That is new: until now it only kept what was said.
