"""Builds a synthetic Dutch conversation from Multilingual LibriSpeech, for diarization tests.

usage:
  python3 -I eval/make_conversation.py [PARQUET] [--minutes 60 10] [--speakers 4] [--seed 1]

PARQUET defaults to eval/data/mls-nl/test-00000-of-00001.parquet (MLS Dutch test split, from
https://huggingface.co/datasets/facebook/multilingual_librispeech, CC-BY-4.0).

Speakers take turns of 1–3 utterances, with a random 0.2–1.0 s gap before each utterance and
never the same speaker twice in a row. Each utterance is trimmed to its speech (energy), and
the RTTM marks speech only: pauses of 0.5 s or more inside an utterance are left out.
Gaps hold faint noise (−70 dBFS) rather than digital silence. A fixed seed gives the same
conversation every time; shorter lengths are the start of the longest one, cut after the
utterance that crosses the length.

Writes, per length, into --out-dir (default: next to the parquet):
  conversation-60m.wav   16 kHz mono 16-bit
  conversation-60m.rttm  reference, speaker = MLS speaker id
  conversation-60m.json  speakers and utterances (start, end, speaker, id, transcript)

The MLS metadata on Hugging Face has no gender. With --speakers 4 the script estimates each
speaker's median pitch and picks two above and two below 165 Hz (most audio first), so the
mix is likely 2 female and 2 male. That is a guess from the audio, not metadata; --speaker-ids
picks them by hand.

Needs ffmpeg (to decode the Opus audio) and either the pyarrow module or the duckdb command
to read the parquet. Neither is installed by this script.
"""
import argparse
import base64
import json
import math
import os
import random
import shutil
import statistics
import subprocess
import sys
import tempfile
from array import array

SR = 16000
FRAME = SR // 100          # 10 ms energy frames
MIN_PAUSE_S = 0.5          # pauses inside an utterance at least this long are not speech
MIN_REGION_S = 0.1         # drop speech blips shorter than this
PAD_S = 0.05               # audio kept around the speech when trimming
NOISE_DBFS = -70.0
FEMALE_F0 = 165.0          # pitch threshold for the gender guess


def die(msg):
    sys.exit(f"make_conversation: {msg}")


# --- reading the parquet -------------------------------------------------------------------

class Parquet:
    """Reads MLS rows with pyarrow, or with the duckdb command if pyarrow is missing."""

    def __init__(self, path):
        self.path = path
        try:
            import pyarrow.parquet as pq  # noqa: F401
            self.backend = "pyarrow"
        except ImportError:
            self.duckdb = shutil.which("duckdb")
            if not self.duckdb:
                die("reading the parquet needs the Python module pyarrow or the duckdb command, and "
                    "neither was found.\nInstall one, for example `python3 -m pip install pyarrow` "
                    "or `brew install duckdb`, and run again.")
            self.backend = "duckdb"

    def _duckdb_rows(self, select, where=""):
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "rows.json")
            q = lambda s: "'" + s.replace("'", "''") + "'"
            sql = (f"COPY (SELECT {select} FROM read_parquet({q(self.path)}) {where}) "
                   f"TO {q(out)} (FORMAT json)")
            r = subprocess.run([self.duckdb, "-c", sql], capture_output=True, text=True)
            if r.returncode != 0:
                die(f"duckdb failed: {r.stderr.strip() or r.stdout.strip()}")
            with open(out, encoding="utf-8") as f:
                return [json.loads(line) for line in f if line.strip()]

    def metadata(self):
        """[{id, speaker_id, audio_duration, transcript}, ...]"""
        cols = ["id", "speaker_id", "audio_duration", "transcript"]
        if self.backend == "pyarrow":
            import pyarrow.parquet as pq
            return pq.read_table(self.path, columns=cols).to_pylist()
        return self._duckdb_rows(", ".join(cols))

    def audio(self, ids):
        """{id: encoded audio bytes} for the given row ids."""
        ids = set(ids)
        if self.backend == "pyarrow":
            import pyarrow.parquet as pq
            out = {}
            for batch in pq.ParquetFile(self.path).iter_batches(columns=["id", "audio"], batch_size=256):
                for row in batch.to_pylist():
                    if row["id"] in ids:
                        out[row["id"]] = row["audio"]["bytes"]
            return out
        in_list = ", ".join("'" + i.replace("'", "''") + "'" for i in sorted(ids))
        rows = self._duckdb_rows("id, to_base64(audio.bytes) AS b64", f"WHERE id IN ({in_list})")
        return {r["id"]: base64.b64decode(r["b64"]) for r in rows}


def decode(data: bytes, sr: int = SR) -> array:
    r = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", "pipe:0", "-f", "f32le",
                        "-ac", "1", "-ar", str(sr), "pipe:1"], input=data, capture_output=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.decode(errors="replace").strip())
    a = array("f")
    a.frombytes(r.stdout[: len(r.stdout) // 4 * 4])
    if sys.byteorder != "little":
        a.byteswap()
    return a


# --- speech regions and pitch ------------------------------------------------------------------

def frame_db(x, n):
    return [10 * math.log10(math.sumprod(f, f) / len(f) + 1e-12)
            for f in (x[i:i + n] for i in range(0, len(x) - n + 1, n))]


def speech_regions(x):
    """[(start_s, end_s), ...] of speech in one utterance, by frame energy."""
    db = frame_db(x, FRAME)
    if not db:
        return []
    loud = sorted(db)[int(0.95 * (len(db) - 1))]
    thr = max(loud - 35.0, -60.0)
    regions, start = [], None
    for i, d in enumerate(db + [-999.0]):
        if d > thr and start is None:
            start = i
        elif d <= thr and start is not None:
            regions.append([start, i])
            start = None
    merged = []
    for s, e in regions:
        if merged and s - merged[-1][1] < MIN_PAUSE_S * 100:
            merged[-1][1] = e
        else:
            merged.append([s, e])
    merged = [r for r in merged if r[1] - r[0] >= MIN_REGION_S * 100] or merged[:1]
    return [(s / 100, e / 100) for s, e in merged]


def median_f0(clips, sr=8000):
    """Median pitch (Hz) of voiced 40 ms frames, by normalised autocorrelation, 80–400 Hz."""
    n, hop, lags = int(0.04 * sr), int(0.02 * sr), range(sr // 400, sr // 80 + 1)
    f0s = []
    for x in clips:
        frames = [x[i:i + n] for i in range(0, len(x) - n + 1, hop)]
        if not frames:
            continue
        energies = [math.sumprod(f, f) for f in frames]
        floor = sorted(energies)[int(0.9 * (len(energies) - 1))] * 10 ** (-15 / 10)
        for f, en in zip(frames, energies):
            if en < floor or en <= 0:
                continue
            r = []
            for lag in lags:
                a, b = f[:-lag], f[lag:]
                den = math.sqrt(math.sumprod(a, a) * math.sumprod(b, b))
                r.append(math.sumprod(a, b) / den if den > 0 else 0.0)
            best = max(r)
            if best < 0.6:
                continue
            for i in range(1, len(r) - 1):  # first strong peak: avoids picking a sub-harmonic
                if r[i] >= 0.85 * best and r[i] >= r[i - 1] and r[i] >= r[i + 1]:
                    f0s.append(sr / lags[i])
                    break
    return statistics.median(f0s) if f0s else None


# --- building ----------------------------------------------------------------------------------

def pick_speakers(pq, meta, n, ids, minutes, rng_seed):
    by_spk = {}
    for row in meta:
        by_spk.setdefault(row["speaker_id"], []).append(row)
    if ids:
        missing = [s for s in ids if s not in by_spk]
        if missing:
            die(f"speaker(s) not in the parquet: {', '.join(missing)} (there are: {', '.join(sorted(by_spk))})")
        chosen = list(ids)
    else:
        if len(by_spk) < n:
            die(f"only {len(by_spk)} speakers in the parquet, {n} asked")
        chosen = None
    info = {}
    candidates = chosen or sorted(by_spk)
    # Pitch from up to 6 utterances per candidate (a fixed choice per seed).
    rng = random.Random(rng_seed)
    sample = {s: rng.sample(sorted(by_spk[s], key=lambda r: r["id"]), min(6, len(by_spk[s]))) for s in candidates}
    audio = pq.audio([r["id"] for rows in sample.values() for r in rows])
    for s in candidates:
        f0 = median_f0([decode(audio[r["id"]], 8000) for r in sample[s]])
        info[s] = {"speaker": s, "utterances": len(by_spk[s]),
                   "minutes": round(sum(r["audio_duration"] for r in by_spk[s]) / 60, 1),
                   "median_f0_hz": round(f0, 1) if f0 else None,
                   "gender_guess": None if f0 is None else ("f" if f0 >= FEMALE_F0 else "m")}
    if chosen is None:
        most = lambda g: sorted((s for s in candidates if info[s]["gender_guess"] == g),
                                key=lambda s: (-info[s]["minutes"], s))
        f, m = most("f"), most("m")
        chosen = f[: n // 2] + m[: n - n // 2]
        if len(chosen) < n:  # not enough of one guessed gender: fill up with the most audio
            rest = sorted((s for s in candidates if s not in chosen), key=lambda s: (-info[s]["minutes"], s))
            chosen += rest[: n - len(chosen)]
        chosen.sort(key=lambda s: (info[s]["gender_guess"] or "", s))
    need = max(minutes) / len(chosen) * 1.2
    for s in chosen:
        if info[s]["minutes"] < need:
            print(f"warning: speaker {s} has {info[s]['minutes']} min of audio, a fair share needs about "
                  f"{need:.0f}; they may run out", file=sys.stderr)
    return chosen, info, by_spk


def plan(by_spk, speakers, seed, gap, turn):
    """Endless (speaker, row, gap_s) stream: turns of 1–3 utterances, no speaker twice in a row.
    It uses its own random generator only, so the conversation does not depend on batching."""
    rng = random.Random(seed)
    queue = {}
    for s in speakers:
        rows = sorted(by_spk[s], key=lambda r: r["id"])
        rng.shuffle(rows)
        queue[s] = rows
    prev = None
    while True:
        choices = [s for s in speakers if s != prev and queue[s]]
        if not choices:
            return
        spk = rng.choice(choices)
        for _ in range(min(rng.randint(*turn), len(queue[spk]))):
            yield spk, queue[spk].pop(), rng.uniform(*gap)
        prev = spk


def build(pq, by_spk, speakers, total_s, seed, gap, turn, batch=80):
    noise_rng = random.Random(seed + 1_000_003)
    noise = 10 ** (NOISE_DBFS / 20)
    out, segments, utterances = array("f"), [], []
    pad = int(PAD_S * SR)
    stream = plan(by_spk, speakers, seed, gap, turn)
    while len(out) < total_s * SR:
        items = [it for _, it in zip(range(batch), stream)]
        if not items:
            print(f"warning: speakers ran out of audio at {len(out) / SR / 60:.1f} min", file=sys.stderr)
            break
        audio = pq.audio([row["id"] for _, row, _ in items])
        print(f"  {len(out) / SR / 60:5.1f} min", file=sys.stderr)
        for spk, row, gap_s in items:
            if len(out) >= total_s * SR:
                break
            x = decode(audio[row["id"]])
            regions = speech_regions(x)
            if not regions:
                continue
            a = max(0, int(regions[0][0] * SR) - pad)
            b = min(len(x), int(regions[-1][1] * SR) + pad)
            out.extend(noise_rng.gauss(0.0, noise) for _ in range(int(gap_s * SR)))
            t0 = len(out) / SR
            out.extend(max(-1.0, min(1.0, v)) for v in x[a:b])
            off = t0 - a / SR
            for s, e in regions:
                segments.append((round(off + s, 3), round(off + e, 3), spk))
            utterances.append({"start": round(t0, 3), "end": round(len(out) / SR, 3), "speaker": spk,
                               "id": row["id"], "transcript": row["transcript"]})
    return out, segments, utterances


def write_wav(path, samples, n):
    r = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "f32le", "-ar", str(SR), "-ac", "1",
                        "-i", "pipe:0", "-c:a", "pcm_s16le", path],
                       input=samples[:n].tobytes() if sys.byteorder == "little" else _swapped(samples[:n]))
    if r.returncode != 0:
        die(f"ffmpeg could not write {path}")


def _swapped(a):
    b = array("f", a)
    b.byteswap()
    return b.tobytes()


def label(minutes):
    return f"{minutes:g}m"


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n", 1)[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog=__doc__.split("\n\n", 1)[1])
    ap.add_argument("parquet", nargs="?", default=os.path.join(here, "data", "mls-nl", "test-00000-of-00001.parquet"))
    ap.add_argument("--minutes", type=float, nargs="+", default=[60, 10], help="lengths to write (60 10)")
    ap.add_argument("--speakers", type=int, default=4, help="number of speakers (4)")
    ap.add_argument("--speaker-ids", help="comma-separated MLS speaker ids instead of the automatic pick")
    ap.add_argument("--seed", type=int, default=1, help="random seed (1)")
    ap.add_argument("--gap", type=float, nargs=2, default=[0.2, 1.0], metavar=("MIN", "MAX"),
                    help="silence before each utterance, seconds (0.2 1.0)")
    ap.add_argument("--turn", type=int, nargs=2, default=[1, 3], metavar=("MIN", "MAX"),
                    help="utterances per turn (1 3)")
    ap.add_argument("--out-dir", help="output directory (default: next to the parquet)")
    ap.add_argument("--name", default="conversation", help="output file name prefix (conversation)")
    a = ap.parse_args()
    if not os.path.isfile(a.parquet):
        die(f"no parquet at {a.parquet}")
    if not shutil.which("ffmpeg"):
        die("decoding the MLS audio (Opus) needs ffmpeg, which was not found. Install it, for example "
            "`brew install ffmpeg`, and run again.")
    ids = [s.strip() for s in a.speaker_ids.split(",")] if a.speaker_ids else None
    n = len(ids) if ids else a.speakers
    if n < 2:
        die("a conversation needs at least 2 speakers")
    out_dir = a.out_dir or os.path.dirname(os.path.abspath(a.parquet))
    os.makedirs(out_dir, exist_ok=True)

    pq = Parquet(a.parquet)
    print(f"reading {a.parquet} ({pq.backend})", file=sys.stderr)
    meta = pq.metadata()
    speakers, info, by_spk = pick_speakers(pq, meta, n, ids, a.minutes, a.seed)
    for s in sorted(info, key=lambda s: (s not in speakers, s)):
        v = info[s]
        print(f"  {'*' if s in speakers else ' '} speaker {s:>6}: {v['minutes']:6.1f} min, {v['utterances']:5d} "
              f"utterances, median pitch {v['median_f0_hz']} Hz ({v['gender_guess'] or '?'})", file=sys.stderr)

    longest = max(a.minutes)
    samples, segments, utterances = build(pq, by_spk, speakers, longest * 60, a.seed, a.gap, a.turn)
    for minutes in sorted(set(a.minutes), reverse=True):
        # Cut after the first utterance that ends at or after the length.
        cut = next((u["end"] for u in utterances if u["end"] >= minutes * 60), utterances[-1]["end"])
        n_samples = min(len(samples), round(cut * SR))
        base = os.path.join(out_dir, f"{a.name}-{label(minutes)}")
        fid = os.path.basename(base)
        write_wav(base + ".wav", samples, n_samples)
        segs = [s for s in segments if s[1] <= cut]
        with open(base + ".rttm", "w", encoding="utf-8") as f:
            for s, e, spk in segs:
                f.write(f"SPEAKER {fid} 1 {s:.3f} {e - s:.3f} <NA> <NA> {spk} <NA> <NA>\n")
        utts = [u for u in utterances if u["end"] <= cut]
        per = {s: round(sum(e - b for b, e, k in segs if k == s) / 60, 2) for s in speakers}
        doc = {"source": os.path.basename(a.parquet), "seed": a.seed, "gap_s": a.gap, "turn": a.turn,
               "duration_s": round(n_samples / SR, 3), "speech_minutes": per,
               "speakers": [info[s] for s in speakers], "utterances": utts}
        with open(base + ".json", "w", encoding="utf-8") as f:
            json.dump(doc, f, ensure_ascii=False, indent=1)
        print(f"{base}.wav: {n_samples / SR / 60:.1f} min, {len(utts)} utterances, {len(segs)} RTTM segments; "
              f"speech per speaker (min): " + ", ".join(f"{s} {m}" for s, m in per.items()), file=sys.stderr)


if __name__ == "__main__":
    main()
