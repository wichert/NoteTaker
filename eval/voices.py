"""Recognising the same person in another recording: test audio, and scores of voice profiles.

usage:
  python3 -I eval/voices.py prepare --parquet eval/data/mls-nl/test-00000-of-00001.parquet \
      [--ami eval/data/ami] --out DIR
  python3 -I eval/voices.py score DIR [--meetings EMBEDDINGS RTTMS]... [--json O.json]
  python3 -I eval/voices.py --self-test

`prepare` writes 16 kHz WAVs and their RTTMs (speaker = the reader's id) from the Dutch test split
of Multilingual LibriSpeech, in three conditions:
  DIR/clean/     as LibriVox published it, every stretch at the same loudness
  DIR/call/      300-3400 Hz and Opus at 16 kbit/s: a poor telephone or call connection
  DIR/room/      an echoing room (reverberation time 0.6 s, as much echo as direct sound) and a
                 fan 15 dB below the speech
and in each of them
  solo-<reader>-<book>-<track>.wav   one reader, one chapter file of one book
  talk-<n>-<book>-<book>.wav         a conversation of four readers; two of them (3798 and 4429,
                                     whose books these are) are in every conversation
With --ami also DIR/halves/<meeting>1.wav and <meeting>2.wav: each AMI meeting cut in two.

`apple-eval voices` turns the WAVs into embeddings (see eval/README.md). `score` reads
  DIR/<condition>/solo/*.json        the solo files, with --rttm
  DIR/<condition>/talk/*.json        the conversations, with the app's own speaker pass
  EMBEDDINGS/reference, EMBEDDINGS/app   real meetings (AMI), with --rttm and with the speaker pass
Meetings are told apart by file id. What follows a "-" in the id is the microphone: files of one
meeting from two microphones (ES2004a.wav, ES2004a-headset.wav) are never compared with each other.

A profile is the mean of a speaker's unit-length window embeddings; two are compared by cosine.
A proposal is the profile with the highest similarity, if it reaches the threshold and is the
margin above the next person's. Counts of trials are not counts of people: trials of one person
are not independent, so every bound is computed over people.

Needs ffmpeg and duckdb for `prepare` only. No other dependencies.
"""
import argparse
import base64
import glob
import json
import math
import os
import random
import subprocess
import sys
import tempfile
from array import array
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor

SR = 16000
LEVEL = 10 ** (-26 / 20)      # RMS of every file
SOLO_S = 400                  # most speech taken from one chapter file
SOLO_TRACKS = 3               # chapter files per reader and book
TALKS = 12                    # conversations
TALK_SPEAKER_S = 120          # speech per reader in a conversation
RECURRING = {"3798": ["2211", "4370", "4626", "4727"], "4429": ["3478", "3991", "4370"]}
OTHERS = ["880", "3034", "4396", "11290"]
CONDITIONS = ["clean", "call", "room"]
LENGTHS = [5, 15, 30, 60, 180]
THRESHOLDS = [0.4, 0.45, 0.5, 0.55, 0.6, 0.65, 0.7, 0.75, 0.8]
MARGINS = [0.0, 0.1]
MIN_SPEECH_S = 15             # a speaker heard less than this gets no profile and no proposal
MIXED = 0.8                   # below this share of one person, a speaker is two people taken for one


# --- making the audio --------------------------------------------------------------------------

def ffmpeg(*args, data=None):
    r = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", *args], input=data, capture_output=True)
    if r.returncode != 0:
        sys.exit("voices: ffmpeg: " + r.stderr.decode(errors="replace").strip())
    return r.stdout


def rows(parquet, select, where):
    with tempfile.TemporaryDirectory() as tmp:
        out = os.path.join(tmp, "rows.json")
        r = subprocess.run(["duckdb", "-c", f"COPY (SELECT {select} FROM read_parquet('{parquet}') {where}) "
                                            f"TO '{out}' (FORMAT json)"], capture_output=True, text=True)
        if r.returncode != 0:
            sys.exit(f"voices: duckdb: {r.stderr.strip()}")
        with open(out, encoding="utf-8") as f:
            return [json.loads(line) for line in f]


def decode(data):
    a = array("f")
    a.frombytes(ffmpeg("-i", "pipe:0", "-f", "f32le", "-ac", "1", "-ar", str(SR), "pipe:1", data=data))
    return a


def at_level(x, level=LEVEL):
    rms = math.sqrt(math.sumprod(x, x) / max(len(x), 1))
    return array("f", (s * level / rms for s in x)) if rms > 0 else x


def write_wav(path, x):
    ffmpeg("-f", "f32le", "-ar", str(SR), "-ac", "1", "-i", "pipe:0", "-c:a", "pcm_s16le", path, data=x.tobytes())


def write_file(folder, name, pieces, gap_s, rng):
    """`pieces` [(reader, samples)] with pauses between them, and the RTTM of who reads when."""
    audio, turns = array("f"), []
    for reader, x in pieces:
        start = len(audio)
        audio.extend(at_level(x))
        turns.append((start / SR, len(x) / SR, reader))
        audio.extend(rng.gauss(0, 1e-4) for _ in range(int(rng.uniform(*gap_s) * SR)))
    write_wav(os.path.join(folder, name + ".wav"), audio)
    with open(os.path.join(folder, name + ".rttm"), "w", encoding="utf-8") as f:
        for start, length, reader in turns:
            f.write(f"SPEAKER {name} 1 {start:.3f} {length:.3f} <NA> <NA> {reader} <NA> <NA>\n")


def degrade(clean, out):
    """The clean WAVs again as heard over a poor connection, and in an echoing room with a fan."""
    rng = random.Random(34)
    # Exponentially decaying noise, 60 dB in 0.6 s, with the energy of the direct sound (1).
    tail = [0.0] * 80 + [rng.gauss(0, 1) * 10 ** (-3 * i / (0.6 * SR)) for i in range(int(0.6 * SR))]
    energy = math.sqrt(math.sumprod(tail, tail))
    ir = array("f", [1.0] + [s / energy for s in tail])
    ir_path, fan_path = os.path.join(out, "room.f32"), os.path.join(out, "fan.f32")
    with open(ir_path, "wb") as f:
        f.write(ir.tobytes())
    fan, y = array("f"), 0.0
    for _ in range(60 * SR):
        y = 0.9 * y + rng.gauss(0, 1)
        fan.append(y)
    # The room doubles the energy, so the fan is 15 dB below that.
    with open(fan_path, "wb") as f:
        f.write(at_level(fan, LEVEL * math.sqrt(2) * 10 ** (-15 / 20)).tobytes())
    raw = ["-f", "f32le", "-ar", str(SR), "-ac", "1"]

    def both(path):
        name = os.path.basename(path)
        opus = ffmpeg("-i", path, "-af", "highpass=f=300:p=2,lowpass=f=3400:p=2", "-c:a", "libopus",
                      "-b:a", "16k", "-application", "voip", "-f", "ogg", "pipe:1")
        ffmpeg("-i", "pipe:0", "-ar", str(SR), "-ac", "1", os.path.join(out, "call", name), data=opus)
        ffmpeg("-i", path, *raw, "-i", ir_path, "-stream_loop", "-1", *raw, "-i", fan_path, "-filter_complex",
               "[0:a]aformat=sample_fmts=fltp[s];[s][1:a]afir=gtype=none:irnorm=-1[r];"
               "[r][2:a]amix=inputs=2:duration=first:normalize=0",
               "-ar", str(SR), "-ac", "1", os.path.join(out, "room", name))
        for condition in ("call", "room"):
            with open(path[:-4] + ".rttm", encoding="utf-8") as src, \
                    open(os.path.join(out, condition, name[:-4] + ".rttm"), "w", encoding="utf-8") as dst:
                dst.write(src.read())

    with ThreadPoolExecutor(4) as pool:
        list(pool.map(both, clean))
    os.remove(ir_path)
    os.remove(fan_path)


def halves(ami, out):
    """Each meeting in two files with their references, as if the same people met again: the same
    room, microphone and day, so the easiest case there is."""
    os.makedirs(out, exist_ok=True)
    for path in sorted(glob.glob(os.path.join(ami, "audio", "*.wav"))):
        name = os.path.basename(path).split(".")[0]
        turns = read_rttm(os.path.join(ami, "rttm", name + ".rttm"))
        middle = max(end for _, end, _ in turns) / 2
        for half, (start, stop) in enumerate(((0, middle), (middle, 1e9)), 1):
            ffmpeg("-ss", f"{start:.3f}", "-t", f"{min(stop - start, 1e5):.3f}", "-i", path, "-ar", str(SR), "-ac", "1",
                   os.path.join(out, f"{name}{half}.wav"))
            with open(os.path.join(out, f"{name}{half}.rttm"), "w", encoding="utf-8") as f:
                for a, b, person in turns:
                    a, b = max(a, start) - start, min(b, stop) - start
                    if b > a:
                        f.write(f"SPEAKER {name}{half} 1 {a:.3f} {b - a:.3f} <NA> <NA> {person} <NA> <NA>\n")


def prepare(parquet, out):
    for condition in CONDITIONS:
        os.makedirs(os.path.join(out, condition), exist_ok=True)
    clean = os.path.join(out, "clean")
    meta = rows(parquet, "id, speaker_id, chapter_id, original_path, begin_time, audio_duration", "")
    rng = random.Random(34)
    books = defaultdict(lambda: defaultdict(list))
    for m in sorted(meta, key=lambda m: m["id"]):
        books[m["speaker_id"], m["chapter_id"]][m["original_path"]].append(m)

    solo, talks = {}, []
    for (reader, book), tracks in sorted(books.items()):
        longest = sorted(tracks.values(), key=lambda t: -sum(m["audio_duration"] for m in t))[:SOLO_TRACKS]
        for n, track in enumerate(longest, 1):
            taken, total = [], 0.0
            for m in sorted(track, key=lambda m: m["begin_time"]):
                if total >= SOLO_S:
                    break
                taken.append(m["id"])
                total += m["audio_duration"]
            if total >= 60:
                solo[f"solo-{reader}-{book}-{n}"] = (reader, taken)
    unused = {}
    for key, tracks in books.items():
        unused[key] = [(m["id"], 0.0, m["audio_duration"]) for t in tracks.values() for m in t]
        rng.shuffle(unused[key])
    for n in range(TALKS):
        # Every pair of books of the two recurring readers once, with two of the other four.
        cast = {r: b[n % len(b)] for r, b in RECURRING.items()}
        for r in rng.sample(OTHERS, 2) if n % 2 == 0 else [r for r in OTHERS if r not in talks[-1][1]]:
            cast[r] = next(book for reader, book in books if reader == r)
        turns = []
        for reader, book in cast.items():
            total = 0.0
            while total < TALK_SPEAKER_S:
                # 2 to 15 s of an utterance; what is left of it is for a later turn.
                id_, start, end = unused[reader, book].pop()
                length = min(rng.uniform(2, 15), end - start)
                turns.append((reader, id_, start, length))
                total += length
                if end - start - length > 2:
                    unused[reader, book].insert(0, (id_, start + length, end))
        rng.shuffle(turns)
        talks.append((f"talk-{n + 1:02d}-{cast['3798']}-{cast['4429']}", cast, turns))

    wanted = {i for _, ids in solo.values() for i in ids} | {t[1] for _, _, turns in talks for t in turns}
    audio = {}
    listed = ", ".join(f"'{i}'" for i in sorted(wanted))
    for r in rows(parquet, "id, to_base64(audio.bytes) AS b64", f"WHERE id IN ({listed})"):
        audio[r["id"]] = decode(base64.b64decode(r["b64"]))
    for name, (reader, ids) in solo.items():
        write_file(clean, name, [(reader, audio[i]) for i in ids], (0.3, 0.8), rng)
    for name, _, turns in talks:
        write_file(clean, name, [(r, audio[i][int(s * SR):int((s + d) * SR)]) for r, i, s, d in turns],
                   (0.2, 0.8), rng)
    degrade(sorted(glob.glob(os.path.join(clean, "*.wav"))), out)
    print(f"{len(solo)} solo files and {len(talks)} conversations, in {len(CONDITIONS)} conditions: {out}")


# --- profiles ----------------------------------------------------------------------------------

def unit(v):
    norm = math.sqrt(math.sumprod(v, v))
    return [x / norm for x in v] if norm > 1e-6 else None


def mean(vectors):
    """The unit-length mean of unit-length vectors: a profile."""
    return unit([math.fsum(c) for c in zip(*vectors)])


def cosine(a, b):
    return math.sumprod(a, b)


def load(path):
    """An `apple-eval voices` file, its window embeddings at unit length."""
    with open(path, encoding="utf-8") as f:
        d = json.load(f)
    d["windows"] = [{**w, "v": unit(w["v"])} for w in d["windows"] if w["v"] and unit(w["v"])]
    d["centroids"] = {s: unit(v) for s, v in d["centroids"].items() if unit(v)}
    return d


def excerpt(windows, seconds, rng):
    """The profile of about `seconds` of consecutive speech, or None if there is less."""
    lengths = [w["end"] - w["start"] for w in windows]
    if sum(lengths) < seconds * 0.95:
        return None
    first, total, taken = rng.randrange(len(windows)), 0.0, []
    for k in range(len(windows)):
        i = (first + k) % len(windows)
        taken.append(windows[i]["v"])
        total += lengths[i]
        if total >= seconds * 0.95:
            break
    return mean(taken)


def upper(wrong, n, confidence=0.95):
    """One-sided Clopper-Pearson upper bound on a rate, `wrong` out of `n` independent trials."""
    if n == 0 or wrong >= n:
        return 1.0
    low, high = 0.0, 1.0
    for _ in range(60):
        p = (low + high) / 2
        at_most = math.fsum(math.comb(n, k) * p ** k * (1 - p) ** (n - k) for k in range(wrong + 1))
        low, high = (p, high) if at_most > 1 - confidence else (low, p)
    return high


def quantile(values, q):
    s = sorted(values)
    return s[min(len(s) - 1, int(q * len(s)))]


def spread(values):
    return (f"{math.fsum(values) / len(values):5.2f} [{quantile(values, 0.05):5.2f} {quantile(values, 0.95):5.2f}]"
            if values else "      -          ")


# --- the solo files: similarity by seconds of speech -------------------------------------------

RELATIONS = ["same recording", "same book, other chapter", "other book", "other person"]


def relation(a, b):
    if a["reader"] != b["reader"]:
        return "other person"
    if a["book"] != b["book"]:
        return "other book"
    return "same recording" if a["id"] == b["id"] else "same book, other chapter"


def solo_files(folder):
    out = []
    for path in sorted(glob.glob(os.path.join(folder, "solo-*.json"))):
        d = load(path)
        _, d["reader"], d["book"], _ = d["id"].split("-")
        # A profile comes from the first half, what it is compared with from the second: so in
        # one recording they never share audio.
        half = len(d["windows"]) // 2
        d["halves"] = d["windows"][:half], d["windows"][half:]
        out.append(d)
    return out


def similarities(profiles, news, lengths, draws=12):
    """{(relation, seconds in the profile, seconds in the new recording): [(cosine, readers)]}"""
    rng = random.Random(34)
    made = {}
    for side, files in enumerate((profiles, news)):
        for f in files:
            for seconds in sorted({pair[side] for pair in lengths}):
                made[side, f["id"], seconds] = [excerpt(f["halves"][side], seconds, rng) for _ in range(draws)]
    out = defaultdict(list)
    for a in profiles:
        for b in news:
            for p, n in lengths:
                for u, v in zip(made[0, a["id"], p], made[1, b["id"], n]):
                    if u and v:
                        out[relation(a, b), p, n].append((cosine(u, v), (a["reader"], b["reader"])))
    return out


def score_solo(root, report):
    files = {c: solo_files(os.path.join(root, c, "solo")) for c in CONDITIONS}
    files = {c: f for c, f in files.items() if f}
    if "clean" not in files:
        return
    clean = files["clean"]
    print(f"\n## One reader per file: {len(clean)} files, {len({f['reader'] for f in clean})} readers\n")
    print("Cosine similarity, clean: mean [5th 95th percentile] over trials, and the two extremes\n")
    grid = [(p, n) for p in LENGTHS for n in LENGTHS]
    sims = similarities(clean, clean, grid)
    print(f"{'profile':>8} {'new':>6}  " + "".join(f"{r:<26}" for r in RELATIONS) + "lowest other book, highest other person")
    for p, n in grid:
        print(f"{p:>6} s {n:>4} s  " + "".join(f"{spread([c for c, _ in sims[r, p, n]]):<26}" for r in RELATIONS)
              + f"{min(c for c, _ in sims['other book', p, n]):.2f}  {max(c for c, _ in sims['other person', p, n]):.2f}")
    report["solo_clean"] = {f"{r}|{p}|{n}": summary(sims[r, p, n]) for r in RELATIONS for p, n in grid}

    print("\nPer reader, 60 s against 60 s: lowest / mean across books, and the most alike other reader")
    per = defaultdict(lambda: defaultdict(list))
    for r in ("other book", "other person"):
        for c, (a, b) in sims[r, 60, 60]:
            per[a][r if a == b else b].append(c)
    for reader in sorted(per, key=int):
        own = per[reader].pop("other book", [])
        other, cs = max(per[reader].items(), key=lambda kv: math.fsum(kv[1]) / len(kv[1]))
        own_text = f"{min(own):.2f} / {math.fsum(own) / len(own):.2f}" if own else "one book   "
        print(f"  {reader:>6}  {own_text}   {other:>6}: mean {math.fsum(cs) / len(cs):.2f}, highest {max(cs):.2f}")

    voices = defaultdict(list)
    for f in clean:
        voices[f["reader"]] += [w["v"] for w in f["windows"]]
    pairs({r: mean(vs) for r, vs in voices.items()}, "readers, all their speech")

    print("\nBetween conditions, 60 s against 60 s: mean [5th 95th percentile]\n")
    print(f"{'profile':>8} {'new':>6}  " + "".join(f"{r:<26}" for r in RELATIONS))
    for a in files:
        for b in files:
            sims = similarities(files[a], files[b], [(60, 60)])
            print(f"{a:>8} {b:>6}  " + "".join(f"{spread([c for c, _ in sims[r, 60, 60]]):<26}" for r in RELATIONS))
            report[f"solo_{a}_{b}"] = {r: summary(sims[r, 60, 60]) for r in RELATIONS}


def pairs(voices, what):
    """How alike different people are, one number per pair of people."""
    names = sorted(voices)
    alike = sorted(((cosine(voices[a], voices[b]), a, b) for i, a in enumerate(names) for b in names[i + 1:]),
                   reverse=True)
    print(f"\n{len(alike)} pairs of different {what}: "
          + ", ".join(f"{sum(c >= t for c, _, _ in alike)} at {t} or more" for t in (0.4, 0.5, 0.6))
          + "; most alike " + ", ".join(f"{a}-{b} {c:.2f}" for c, a, b in alike[:3]))


def summary(trials):
    cs = [c for c, _ in trials]
    return {"trials": len(cs), "readers": len({r for _, pair in trials for r in pair}),
            **({"mean": math.fsum(cs) / len(cs), "p5": quantile(cs, 0.05), "p95": quantile(cs, 0.95),
                "min": min(cs), "max": max(cs)} if cs else {})}


# --- the conversations: from the app's speakers to a proposal -----------------------------------

def read_rttm(path):
    with open(path, encoding="utf-8") as f:
        return [(float(t[3]), float(t[3]) + float(t[4]), t[7]) for t in map(str.split, f) if t and t[0] == "SPEAKER"]


def speakers(d, reference):
    """[{person, purity, seconds, mean, centroid}] per speaker the app found with enough speech:
    who it mostly is, as a person naming it would say, and in which share of its windows."""
    found = defaultdict(list)
    for w in d["windows"]:
        found[w["speaker"]].append(w)
    out = []
    for label, windows in found.items():
        seconds = sum(w["end"] - w["start"] for w in windows)
        if seconds < MIN_SPEECH_S:
            continue
        by_person = defaultdict(float)
        for w in windows:
            heard = defaultdict(float)
            for start, end, person in reference:
                heard[person] += max(0.0, min(w["end"], end) - max(w["start"], start))
            most = max(heard, key=heard.get)
            if heard[most] > 0:
                by_person[most] += w["end"] - w["start"]
        person = max(by_person, key=by_person.get) if by_person else None
        if person:
            out.append({"person": person, "purity": by_person[person] / sum(by_person.values()), "seconds": seconds,
                        "mean": mean([w["v"] for w in windows]), "centroid": d["centroids"].get(label)})
    return out


def best(voice, gallery):
    """The best person of `gallery` {person: [profile, ...]}, their similarity, and the margin."""
    ranked = sorted(((max(cosine(voice, p) for p in ps), who) for who, ps in gallery.items() if ps), reverse=True)
    if not ranked:
        return None, -1.0, 0.0
    return ranked[0][1], ranked[0][0], ranked[0][0] - (ranked[1][0] if len(ranked) > 1 else -1.0)


def decide(trials, threshold, margin):
    """How many trials (of a speaker with a profile, `known`, or without) get what, and for whom."""
    count = defaultdict(int)
    wrong_people = set()
    for t in trials:
        proposed = t["cos"] >= threshold and t["margin"] >= margin
        if t["known"]:
            right = proposed and t["who"] == t["person"]
            count["known"] += 1
            count["right"] += right
            count["wrong"] += proposed and not right
        else:
            kind = "mixed" if t.get("mixed") else "unknown"
            count[kind] += 1
            count[kind + "_named"] += proposed
            count[kind + "_absent"] += proposed and not t.get("present")
        if proposed and t["who"] != t["person"] and not t.get("mixed"):
            wrong_people.add(t["person"])
    return count, wrong_people


def talk_trials(profiles_from, news_from, profile="mean", new_as="mean"):
    """Every speaker of every conversation against the profiles made from ONE other conversation:
    with their own profile among them (known; only if made from another book), and without.
    `mixed`: the speaker, or the profile it is most like, is two people the speaker pass merged."""
    trials = []
    for new in news_from:
        for old in profiles_from:
            if old["id"] == new["id"]:
                continue
            for s in new["speakers"]:
                gallery, two = defaultdict(list), set()
                for p in old["speakers"]:
                    if p[profile]:
                        gallery[p["person"]].append(p[profile])
                        if p["purity"] < MIXED:
                            two.add(p["person"])
                own = gallery.pop(s["person"], None)
                if not s[new_as] or not gallery:
                    continue
                who, cos, margin = best(s[new_as], gallery)
                trials.append({"person": s["person"], "known": False, "who": who, "cos": cos, "margin": margin,
                               "mixed": s["purity"] < MIXED or who in two, "present": who in new["people"]})
                if own and old["books"].get(s["person"]) not in (None, new["books"].get(s["person"])):
                    who, cos, margin = best(s[new_as], {**gallery, s["person"]: own})
                    trials.append({"person": s["person"], "known": True, "who": who, "cos": cos, "margin": margin,
                                   "mixed": s["purity"] < MIXED or who in two})
    return trials


def talks(root, condition):
    out = []
    for path in sorted(glob.glob(os.path.join(root, condition, "talk", "talk-*.json"))):
        d = load(path)
        _, _, a, b = d["id"].split("-")
        d["books"] = {"3798": a, "4429": b}
        reference = read_rttm(os.path.join(root, condition, d["id"] + ".rttm"))
        d["people"] = {p for _, _, p in reference}
        d["speakers"] = speakers(d, reference)
        out.append(d)
    return out


def sweep(trials, report, name):
    """Per threshold and margin what is proposed. The last column is over people: how many of them
    got somebody else's name at least once, merged speakers left out, and the bound on that.
    Merged: the speaker or the profile is two people; "absent" counts the names of people who are
    not in the recording at all."""
    people = {t["person"] for t in trials if not t.get("mixed")}
    known = {t["person"] for t in trials if t["known"]}
    print(f"\n{name}: {len(trials)} trials, {len(people)} people as strangers, {len(known)} as known")
    print(f"{'threshold':>9} {'margin':>6}  {'right':>11} {'wrong name':>10} {'stranger named':>14} "
          f"{'merged named (absent)':>22}  people given a wrong name")
    report[name] = []
    for margin in MARGINS:
        for threshold in THRESHOLDS:
            c, wrong = decide(trials, threshold, margin)
            print(f"{threshold:>9.2f} {margin:>6.2f}  {c['right']:>5}/{c['known']:<5} {c['wrong']:>10} "
                  f"{c['unknown_named']:>7}/{c['unknown']:<6} {c['mixed_named']:>6}/{c['mixed']:<5}{'(' + str(c['mixed_absent']) + ')':>8}    "
                  f"{len(wrong)} of {len(people)} (95%: < {100 * upper(len(wrong), len(people)):.0f}%)")
            report[name].append({"threshold": threshold, "margin": margin, **c, "wrong_people": sorted(wrong),
                                 "people": len(people)})


def score_talks(root, report):
    data = {c: talks(root, c) for c in CONDITIONS}
    data = {c: t for c, t in data.items() if t}
    if "clean" not in data:
        return
    print("\n## Conversations: the app's speakers against profiles from another conversation\n")
    for c, ts in data.items():
        found = [s for t in ts for s in t["speakers"]]
        print(f"{c:>6}: {len(ts)} conversations, {sum(len(t['people']) for t in ts)} readers in them, "
              f"{len(found)} speakers found, {sum(s['purity'] < MIXED for s in found)} of them two readers merged")
    every = []
    for a in data:
        for b in data:
            trials = talk_trials(data[a], data[b])
            every += trials
            known = [t for t in trials if t["known"]]
            own = [t["cos"] for t in known if t["who"] == t["person"]]
            print(f"  profile {a:>5}, new {b:>5}: own profile the best {len(own)}/{len(known)}, "
                  f"similarity {spread(own)}; the best of others for a stranger "
                  f"{spread([t['cos'] for t in trials if not t['known'] and not t['mixed']])}")
    sweep(talk_trials(data["clean"], data["clean"]), report, "clean to clean")
    sweep(every, report, "every condition to every condition")
    print("\nThe speaker pass's own embedding (`speakerDatabase`) instead of a mean of windows, clean:")
    for profile, new_as in (("mean", "mean"), ("mean", "centroid"), ("centroid", "centroid")):
        trials = talk_trials(data["clean"], data["clean"], profile, new_as)
        known = [t for t in trials if t["known"]]
        print(f"  profile {profile:>8}, new {new_as:>8}: own best {sum(t['who'] == t['person'] for t in known)}/{len(known)}, own "
              f"{spread([t['cos'] for t in known if t['who'] == t['person']])}, "
              f"stranger {spread([t['cos'] for t in trials if not t['known'] and not t['mixed']])}")
    several(data, report)


def several(data, report):
    """One mean per person, or every recording's own profile: profiles from up to n recordings,
    each of another book than the new one, in mixed conditions. Merged speakers are left out."""
    print("\nProfiles from several recordings: one mean per person, or each kept (the best counts)")
    rng = random.Random(34)
    everything = [(c, t) for c, ts in data.items() for t in ts]
    out = []
    for n in (1, 2, 3, 6):
        trials = {"one mean": [], "each kept": []}
        for condition, new in everything:
            for s in new["speakers"]:
                if s["person"] not in RECURRING or s["purity"] < MIXED:
                    continue
                for _ in range(10):
                    gallery = {}
                    for person in list(RECURRING) + OTHERS:
                        candidates = [p["mean"] for _, t in everything for p in t["speakers"]
                                      if p["person"] == person and p["purity"] >= MIXED and t["id"] != new["id"]
                                      and (person != s["person"] or t["books"][person] != new["books"][person])]
                        if len(candidates) >= n:
                            gallery[person] = rng.sample(candidates, n)
                    for how, g in (("each kept", gallery), ("one mean", {w: [mean(p)] for w, p in gallery.items()})):
                        for known in (True, False):
                            who, cos, margin = best(s["mean"], g if known else
                                                    {w: p for w, p in g.items() if w != s["person"]})
                            trials[how].append({"person": s["person"], "known": known, "who": who, "cos": cos,
                                                "margin": margin})
        for how, ts in trials.items():
            own = [t["cos"] for t in ts if t["known"] and t["who"] == t["person"]]
            other = [t["cos"] for t in ts if not t["known"]]
            print(f"  {n} recordings, {how:>9}: own {spread(own)}, lowest {min(own):.2f}; "
                  f"best of others {spread(other)}, highest {max(other):.2f}")
            out.append({"recordings": n, "how": how, "own_p5": quantile(own, 0.05), "stranger_p95": quantile(other, 0.95)})
    report["several"] = out


# --- real meetings (AMI) -----------------------------------------------------------------------

def meeting_and_microphone(id_):
    meeting, _, microphone = id_.partition("-")
    return meeting, microphone


def score_meetings(folder, rttms, report):
    files = {os.path.basename(p)[:-5]: load(p) for p in sorted(glob.glob(os.path.join(folder, "reference", "*.json")))}
    print(f"\n## Meetings in {folder}: {', '.join(files)}\n")
    out = report[f"meetings {folder}"] = {}
    rng = random.Random(34)
    voices, heard = [], defaultdict(list)
    for name, d in files.items():
        for person in sorted({w["speaker"] for w in d["windows"]}):
            windows = [w for w in d["windows"] if w["speaker"] == person]
            voices.append((name, person, windows[:len(windows) // 2], windows[len(windows) // 2:]))
            heard[person] += [w["v"] for w in windows]
    pairs({p: mean(vs) for p, vs in heard.items()}, "people, all their speech")
    print("\nThe reference's speakers, the same length on both sides: mean [5th 95th percentile] (people)")
    kinds = ["same person, same meeting", "same person, another meeting", "the same, other microphone",
             "other person"]
    print("       " + "".join(f"{k:<32}" for k in kinds))
    for seconds in LENGTHS:
        made = [([excerpt(a, seconds, rng) for _ in range(12)], [excerpt(b, seconds, rng) for _ in range(12)])
                for _, _, a, b in voices]
        sims = defaultdict(list)
        for (m, p, _, _), (firsts, _) in zip(voices, made):
            for (n, q, _, _), (_, lasts) in zip(voices, made):
                (meeting, mic), (other, other_mic) = meeting_and_microphone(m), meeting_and_microphone(n)
                if m != n and meeting == other:
                    continue  # the same speech from another microphone
                kind = kinds[3] if p != q else kinds[0] if m == n else kinds[1] if mic == other_mic else kinds[2]
                sims[kind] += [(cosine(u, v), (p, q)) for u, v in zip(firsts, lasts) if u and v]
        cells = [f"{spread([c for c, _ in sims[k]])} ({len({p for _, two in sims[k] for p in two})})" for k in kinds]
        print(f"{seconds:>4} s " + "".join(f"{c:<32}" for c in cells))
        out[seconds] = {k: summary(sims[k]) for k in kinds}

    # The app's speakers against the profiles of everybody in the other meetings, from one
    # microphone at a time: with their own among them if they were in one (known), and without.
    found = []
    for path in sorted(glob.glob(os.path.join(folder, "app", "*.json"))):
        name = os.path.basename(path)[:-5]
        reference = read_rttm(os.path.join(rttms, name + ".rttm"))
        found += [{**s, "id": name, "people": {p for _, _, p in reference}} for s in speakers(load(path), reference)]
    trials = []
    print(f"\nThe app's speakers ({MIN_SPEECH_S} s or more) against the profiles of the other meetings")
    microphones = sorted({meeting_and_microphone(s["id"])[1] for s in found})
    for s, microphone in ((s, m) for s in found for m in microphones):
        gallery, two = defaultdict(list), set()
        for p in found:
            meeting, mic = meeting_and_microphone(p["id"])
            if mic == microphone and meeting != meeting_and_microphone(s["id"])[0]:
                gallery[p["person"]].append(p["mean"])
                if p["purity"] < MIXED:
                    two.add(p["person"])
        own = gallery.pop(s["person"], None)
        line = f"  {s['id']:>10} {s['person']:>10}: {s['seconds']:4.0f} s, purity {s['purity']:.2f}"
        if len(microphones) > 1:
            line += f", profiles from {microphone or 'the first microphone'}"
        for known, g in ((False, gallery), (True, {**gallery, s["person"]: own})):
            if not g or known and not own:
                continue
            who, cos, margin = best(s["mean"], g)
            trials.append({"person": s["person"], "known": known, "who": who, "cos": cos, "margin": margin,
                           "mixed": s["purity"] < MIXED or who in two, "present": who in s["people"]})
            line += f"; {'with' if known else 'without'} own profile: {who} {cos:.2f}, margin {margin:.2f}"
        print(line)
    sweep(trials, out, "The app's speakers")


# --- self-test ---------------------------------------------------------------------------------

def self_test():
    assert abs(upper(0, 6) - (1 - 0.05 ** (1 / 6))) < 1e-6      # no error in 6: below 39%
    assert abs(upper(0, 2) - 0.776) < 1e-3
    assert abs(upper(1, 10) - 0.394) < 1e-3
    assert upper(3, 3) == 1.0
    a, b, c = [1.0, 0.0, 0.0], [0.0, 1.0, 0.0], unit([1.0, 1.0, 0.0])
    assert abs(cosine(mean([a, b]), c) - 1) < 1e-9
    who, cos, margin = best(a, {"a": [b, a], "c": [c]})
    assert who == "a" and abs(cos - 1) < 1e-9 and abs(margin - (1 - math.sqrt(0.5))) < 1e-9
    trials = [{"person": "x", "known": True, "who": "x", "cos": 0.8, "margin": 0.3},
              {"person": "x", "known": True, "who": "y", "cos": 0.7, "margin": 0.3},
              {"person": "z", "known": False, "who": "x", "cos": 0.6, "margin": 0.05}]
    n, wrong = decide(trials, 0.5, 0.0)
    assert (n["right"], n["wrong"], n["unknown_named"], wrong) == (1, 1, 1, {"x", "z"})
    n, wrong = decide(trials, 0.5, 0.1)
    assert (n["right"], n["wrong"], n["unknown_named"], wrong) == (1, 1, 0, {"x"})
    n, wrong = decide([{**trials[2], "mixed": True}], 0.5, 0.0)
    assert (n["mixed_named"], n["unknown"], wrong) == (1, 0, set())
    windows = [{"start": 3.0 * i, "end": 3.0 * i + 3, "speaker": "1", "v": a if i < 5 else b} for i in range(10)]
    assert excerpt(windows, 60, random.Random(1)) is None
    assert excerpt(windows, 30, random.Random(1)) is not None
    s = speakers({"windows": windows, "centroids": {}}, [(0, 24, "x"), (24, 30, "y")])
    assert len(s) == 1 and s[0]["person"] == "x" and abs(s[0]["purity"] - 0.8) < 1e-9
    print("voices: self-test passed")


def main():
    if "--self-test" in sys.argv[1:]:
        return self_test()
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="command", required=True)
    p = sub.add_parser("prepare")
    p.add_argument("--parquet", required=True)
    p.add_argument("--ami", help="folder with audio/ and rttm/ of AMI meetings")
    p.add_argument("--out", required=True)
    p = sub.add_parser("score")
    p.add_argument("dir")
    p.add_argument("--meetings", nargs=2, action="append", default=[], metavar=("EMBEDDINGS", "RTTMS"),
                   help="folder with reference/ and app/ of real meetings, and their RTTMs")
    p.add_argument("--json")
    args = ap.parse_args()
    if args.command == "prepare":
        if args.ami:
            halves(args.ami, os.path.join(args.out, "halves"))
        return prepare(args.parquet, args.out)
    report = {}
    score_solo(args.dir, report)
    score_talks(args.dir, report)
    for folder, rttms in args.meetings:
        score_meetings(folder, rttms, report)
    if args.json:
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(report, f, indent=1)


if __name__ == "__main__":
    main()
