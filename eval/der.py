"""Diarization error rate (DER) and speaker-label stability. No dependencies.

usage:
  python3 -I eval/der.py REF HYP [--collar 0.25] [--uem FILE] [--stability 600] [--json]
  python3 -I eval/der.py --self-test

REF and HYP are each a label file or a directory of them. Two files are compared with each
other; two directories are matched by file id. A label file is either
  - an RTTM:      SPEAKER <file-id> <chan> <start> <duration> <NA> <NA> <speaker> <NA> <NA>
  - a text file:  <start> <end> <name>   (one segment per line; the file id is the file name
                  without its extension; times in seconds or as m:ss / h:mm:ss; the name may
                  contain spaces; tab-separated works too, so Audacity labels can be used)
Lines starting with # are comments. In a directory, *.rttm and *.txt files are read.

Scoring follows NIST md-eval: no scoring within ±collar seconds of every reference segment
boundary (pyannote.metrics calls this collar=2×0.25), and a one-to-one speaker mapping that
maximises the total overlap (Hungarian algorithm), computed on the scored time. Errors are
given as a share of scored reference speaker time:
  missed speech    reference speakers beyond the number of hypothesis speakers
  false alarm      hypothesis speakers beyond the number of reference speakers
  confusion        speakers that are present on both sides but not mapped to each other
Both "overlap scored" and "overlap skipped" (time with 2+ reference speakers left out) are
reported.

Stability (--stability BLOCK_S, default 600): with the overlap-skipped scoring and mapping,
for each reference speaker and each block of BLOCK_S seconds, the share of their speech that
carries their main (mapped) label. Only speech the hypothesis gives some label counts, so
missed speech does not count as instability. Blocks with less than --stability-min seconds of
that speaker are shown in brackets and left out of the minimum.
"""
import argparse
import json
import math
import os
import sys
from collections import defaultdict

RTTM_OTHER_TYPES = {"SPKR-INFO", "SEGMENT", "NOSCORE", "NO_RT_METADATA", "LEXEME", "NON-LEX",
                    "NON-SPEECH", "FILLER", "EDIT", "IP", "SU", "CB", "A/P", "STRING", "NORTTM"}


# --- reading -----------------------------------------------------------------------------

def parse_time(tok: str) -> float:
    """Seconds from '12.5', '1:02.5' or '1:02:03'."""
    secs = 0.0
    for part in tok.split(":"):
        secs = secs * 60 + float(part)
    if not math.isfinite(secs):
        raise ValueError(f"not a time: {tok!r}")
    return secs


def file_id_of(path: str) -> str:
    name = os.path.basename(path)
    return name.rsplit(".", 1)[0] if "." in name else name


def parse_labels(lines, default_id: str, where: str = "<labels>") -> dict:
    """{file id: [(start, end, speaker), ...]} from RTTM or `start end name` lines."""
    out = defaultdict(list)
    for lineno, line in enumerate(lines, 1):
        s = line.strip()
        if not s or s.startswith("#") or s.startswith(";"):
            continue
        tok = s.split()
        try:
            if tok[0] == "SPEAKER":
                if len(tok) < 8:
                    raise ValueError("an RTTM SPEAKER line needs at least 8 fields")
                fid, start, end, spk = tok[1], float(tok[3]), float(tok[3]) + float(tok[4]), tok[7]
            elif tok[0] in RTTM_OTHER_TYPES:
                continue
            else:
                parts = s.split(None, 2)
                if len(parts) < 3:
                    raise ValueError("expected `start end name`")
                fid, start, end, spk = default_id, parse_time(parts[0]), parse_time(parts[1]), parts[2].strip()
            if not (math.isfinite(start) and math.isfinite(end)) or end < start:
                raise ValueError(f"bad segment {start}..{end}")
        except ValueError as e:
            raise ValueError(f"{where}:{lineno}: {e}") from None
        if end > start:
            out[fid].append((start, end, spk))
    return dict(out)


def read_labels(path: str) -> dict:
    with open(path, encoding="utf-8-sig") as f:
        return parse_labels(f, file_id_of(path), path)


def read_input(path: str) -> dict:
    if not os.path.isdir(path):
        return read_labels(path)
    out = defaultdict(list)
    for name in sorted(os.listdir(path)):
        if name.endswith((".rttm", ".txt")) and not name.startswith("."):
            for fid, segs in read_labels(os.path.join(path, name)).items():
                out[fid].extend(segs)
    return dict(out)


def read_uem(path: str) -> dict:
    """{file id: [(start, end), ...]} from `file chan start end` lines (file or directory)."""
    paths = ([os.path.join(path, n) for n in sorted(os.listdir(path)) if n.endswith(".uem")]
             if os.path.isdir(path) else [path])
    out = defaultdict(list)
    for p in paths:
        with open(p, encoding="utf-8-sig") as f:
            for line in f:
                tok = line.split()
                if len(tok) >= 4 and not tok[0].startswith("#"):
                    out[tok[0]].append((float(tok[2]), float(tok[3])))
    return dict(out)


# --- timeline ------------------------------------------------------------------------------

def timeline(ref, hyp, collar=0.25, uem=None):
    """Elementary intervals [(start, end, ref speakers, hyp speakers, excluded), ...].

    `excluded` is True inside a collar or outside the UEM. A speaker counts once even if their
    own segments overlap."""
    events = defaultdict(list)
    for s, e, spk in ref:
        events[s].append(("r", spk, 1))
        events[e].append(("r", spk, -1))
        if collar > 0:
            for b in (s, e):
                events[b - collar].append(("c", None, 1))
                events[b + collar].append(("c", None, -1))
    for s, e, spk in hyp:
        events[s].append(("h", spk, 1))
        events[e].append(("h", spk, -1))
    if uem is not None:
        for s, e in uem:
            events[s].append(("u", None, 1))
            events[e].append(("u", None, -1))
    times = sorted(events)
    active = {"r": defaultdict(int), "h": defaultdict(int)}
    in_collar = in_uem = 0
    out = []
    for i, t in enumerate(times):
        for kind, key, delta in events[t]:
            if kind == "c":
                in_collar += delta
            elif kind == "u":
                in_uem += delta
            else:
                active[kind][key] += delta
        if i + 1 == len(times):
            break
        r = frozenset(k for k, v in active["r"].items() if v > 0)
        h = frozenset(k for k, v in active["h"].items() if v > 0)
        if not r and not h:
            continue
        excluded = in_collar > 0 or (uem is not None and in_uem <= 0)
        out.append((t, times[i + 1], r, h, excluded))
    return out


# --- mapping ---------------------------------------------------------------------------------

def assign_min_cost(cost):
    """Hungarian algorithm: column for each row of an n×m cost matrix, n <= m, minimal total."""
    n, m = len(cost), len(cost[0])
    inf = float("inf")
    u, v, p, way = [0.0] * (n + 1), [0.0] * (m + 1), [0] * (m + 1), [0] * (m + 1)
    for i in range(1, n + 1):
        p[0], j0 = i, 0
        minv, used = [inf] * (m + 1), [False] * (m + 1)
        while True:
            used[j0] = True
            i0, delta, j1 = p[j0], inf, 0
            for j in range(1, m + 1):
                if not used[j]:
                    cur = cost[i0 - 1][j - 1] - u[i0] - v[j]
                    if cur < minv[j]:
                        minv[j], way[j] = cur, j0
                    if minv[j] < delta:
                        delta, j1 = minv[j], j
            for j in range(m + 1):
                if used[j]:
                    u[p[j]] += delta
                    v[j] -= delta
                else:
                    minv[j] -= delta
            j0 = j1
            if p[j0] == 0:
                break
        while j0:
            j1 = way[j0]
            p[j0] = p[j1]
            j0 = j1
    cols = [-1] * n
    for j in range(1, m + 1):
        if p[j]:
            cols[p[j] - 1] = j - 1
    return cols


def optimal_mapping(overlap: dict) -> dict:
    """{ref speaker: hyp speaker}, one-to-one, maximising summed overlap {(ref, hyp): seconds}."""
    refs = sorted({r for r, _ in overlap})
    hyps = sorted({h for _, h in overlap})
    if not refs or not hyps:
        return {}
    flip = len(refs) > len(hyps)
    rows, cols = (hyps, refs) if flip else (refs, hyps)
    w = (lambda a, b: overlap.get((b, a), 0.0)) if flip else (lambda a, b: overlap.get((a, b), 0.0))
    picked = assign_min_cost([[-w(a, b) for b in cols] for a in rows])
    mapping = {}
    for i, j in enumerate(picked):
        a, b = rows[i], cols[j]
        if w(a, b) > 0:
            r, h = (b, a) if flip else (a, b)
            mapping[r] = h
    return mapping


# --- scoring ---------------------------------------------------------------------------------

def scored_intervals(intervals, skip_overlap: bool):
    return [(s, e, r, h) for s, e, r, h, x in intervals
            if not x and not (skip_overlap and len(r) > 1)]


def score(intervals, skip_overlap: bool) -> dict:
    scored = scored_intervals(intervals, skip_overlap)
    overlap = defaultdict(float)
    for s, e, r, h in scored:
        for a in r:
            for b in h:
                overlap[a, b] += e - s
    mapping = optimal_mapping(overlap)
    total = missed = fa = conf = 0.0
    for s, e, r, h in scored:
        d, nr, nh = e - s, len(r), len(h)
        correct = sum(1 for a in r if mapping.get(a) in h)
        total += d * nr
        missed += d * max(0, nr - nh)
        fa += d * max(0, nh - nr)
        conf += d * (min(nr, nh) - correct)
    return {"scored_s": total, "missed_s": missed, "false_alarm_s": fa, "confusion_s": conf,
            "mapping": mapping}


def rates(res: dict) -> dict:
    t = res["scored_s"]
    f = (lambda x: x / t) if t > 0 else (lambda x: 0.0 if x == 0 else float("inf"))
    out = {"der": f(res["missed_s"] + res["false_alarm_s"] + res["confusion_s"]),
           "missed": f(res["missed_s"]), "false_alarm": f(res["false_alarm_s"]),
           "confusion": f(res["confusion_s"])}
    return out


def stability(intervals, mapping: dict, block: float, min_s: float) -> dict:
    """Per reference speaker: main label, share on it per block, and the minimum share."""
    acc = defaultdict(lambda: [0.0, 0.0])  # (speaker, block) -> [labelled, on main label]
    for s, e, r, h in scored_intervals(intervals, skip_overlap=True):
        if len(r) != 1 or not h:
            continue
        (spk,) = r
        on_main = mapping.get(spk) in h
        t = s
        while t < e:
            k = int(t // block)
            end = min(e, (k + 1) * block)
            a = acc[spk, k]
            a[0] += end - t
            if on_main:
                a[1] += end - t
            t = end
    speakers = {}
    for spk in sorted({k[0] for k in acc}):
        blocks = []
        for k in sorted(b for (sp, b) in acc if sp == spk):
            labelled, main = acc[spk, k]
            blocks.append({"block": k, "start_s": k * block, "labelled_s": labelled,
                           "share": main / labelled, "counted": labelled >= min_s})
        counted = [b["share"] for b in blocks if b["counted"]]
        speakers[spk] = {"label": mapping.get(spk), "blocks": blocks,
                         "min_share": min(counted) if counted else None}
    mins = [v["min_share"] for v in speakers.values() if v["min_share"] is not None]
    return {"block_s": block, "min_s": min_s, "speakers": speakers,
            "min_share": min(mins) if mins else None}


def evaluate(ref, hyp, collar=0.25, uem=None, block=600.0, min_s=10.0) -> dict:
    iv = timeline(ref, hyp, collar, uem)
    res = {"ref_speakers": len({s for *_, s in ref}), "hyp_speakers": len({s for *_, s in hyp})}
    for name, skip in (("overlap_scored", False), ("overlap_skipped", True)):
        r = score(iv, skip)
        r.update(rates(r))
        res[name] = r
    if block:
        res["stability"] = stability(iv, res["overlap_skipped"]["mapping"], block, min_s)
    return res


def total_of(results: dict) -> dict:
    out = {}
    for name in ("overlap_scored", "overlap_skipped"):
        t = {k: sum(r[name][k] for r in results.values())
             for k in ("scored_s", "missed_s", "false_alarm_s", "confusion_s")}
        t.update(rates(t))
        out[name] = t
    return out


# --- output ------------------------------------------------------------------------------------

def pct(x) -> str:
    return "—" if x is None else ("inf" if x == float("inf") else f"{100 * x:.2f}%")


def mmss(s: float) -> str:
    return f"{int(s // 60)}:{int(s % 60):02d}"


def print_report(results: dict, total: dict, collar: float, out=sys.stdout):
    w = max([len("total")] + [len(k) for k in results])
    print(f"DER, collar ±{collar:g} s around reference boundaries", file=out)
    for name, title in (("overlap_scored", "overlap scored"), ("overlap_skipped", "overlap skipped")):
        print(f"\n{title}", file=out)
        print(f"{'file':<{w}}  {'ref spk':>7}  {'hyp spk':>7}  {'scored':>9}  {'missed':>7}  "
              f"{'false al':>8}  {'confusion':>9}  {'DER':>7}", file=out)
        rows = list(results.items())
        if len(results) > 1:
            rows.append(("total", dict(total, ref_speakers=None, hyp_speakers=None)))
        for fid, r in rows:
            s = r[name]
            spk = lambda n: "" if n is None else str(n)
            print(f"{fid:<{w}}  {spk(r['ref_speakers']):>7}  {spk(r['hyp_speakers']):>7}  "
                  f"{s['scored_s']:>8.1f}s  {pct(s['missed']):>7}  {pct(s['false_alarm']):>8}  "
                  f"{pct(s['confusion']):>9}  {pct(s['der']):>7}", file=out)
    for fid, r in results.items():
        st = r.get("stability")
        if not st:
            continue
        print(f"\nstability, {fid}: share of each speaker's labelled speech on their main label, "
              f"per {st['block_s']:g} s (overlap skipped; [x] = under {st['min_s']:g} s)", file=out)
        nblocks = 1 + max((b["block"] for v in st["speakers"].values() for b in v["blocks"]), default=-1)
        sw = max([len("speaker")] + [len(s) for s in st["speakers"]])
        lw = max([len("label")] + [len(str(v["label"])) for v in st["speakers"].values()])
        print(f"{'speaker':<{sw}}  {'label':<{lw}}  " +
              "  ".join(f"{mmss(k * st['block_s']):>9}" for k in range(nblocks)) + f"  {'min':>7}", file=out)
        for spk, v in st["speakers"].items():
            cells = {b["block"]: (pct(b["share"]) if b["counted"] else f"[{pct(b['share'])}]")
                     for b in v["blocks"]}
            print(f"{spk:<{sw}}  {str(v['label']):<{lw}}  " +
                  "  ".join(f"{cells.get(k, ''):>9}" for k in range(nblocks)) +
                  f"  {pct(v['min_share']):>7}", file=out)
        print(f"lowest: {pct(st['min_share'])}", file=out)


# --- self-test ---------------------------------------------------------------------------------

def self_test():
    import itertools
    import random

    failures = []

    def check(name, got, want, tol=1e-9):
        ok = (got is None and want is None) or (got is not None and want is not None and abs(got - want) <= tol)
        print(f"{'ok  ' if ok else 'FAIL'} {name}: {got!r} (want {want!r})")
        if not ok:
            failures.append(name)

    def der(ref, hyp, collar, skip=False):
        return evaluate(ref, hyp, collar, block=0)["overlap_skipped" if skip else "overlap_scored"]

    # 1. Identical and relabelled hypotheses score 0.
    ref = [(0, 10, "A"), (10, 20, "B"), (15, 25, "A")]
    check("identical", der(ref, ref, 0.25)["der"], 0.0)
    check("relabelled", der(ref, [(s, e, {"A": "x", "B": "y"}[k]) for s, e, k in ref], 0.25)["der"], 0.0)

    # 2. One label for two speakers: half the time is confusion, with and without collar.
    #    Collar 0.25: scored A 0.25–9.75 and B 10.25–19.75, 19 s, 9.5 s confused.
    ref = [(0, 10, "A"), (10, 20, "B")]
    r = der(ref, [(0, 20, "x")], 0)
    check("merged speakers, collar 0", r["confusion"], 0.5)
    r = der(ref, [(0, 20, "x")], 0.25)
    check("merged speakers, collar 0.25: scored", r["scored_s"], 19.0)
    check("merged speakers, collar 0.25: confusion", r["confusion_s"], 9.5)

    # 3. Shifted hypothesis: ref A 0–10, hyp 2–12.
    #    Collar 0: 2 s missed, 2 s false alarm of 10 s. Collar 0.25: scored 0.25–9.75 (9.5 s),
    #    missed 0.25–2 (1.75 s), false alarm 10.25–12 (1.75 s).
    r = der([(0, 10, "A")], [(2, 12, "x")], 0)
    check("shift, collar 0: missed", r["missed"], 0.2)
    check("shift, collar 0: false alarm", r["false_alarm"], 0.2)
    check("shift, collar 0: DER", r["der"], 0.4)
    r = der([(0, 10, "A")], [(2, 12, "x")], 0.25)
    check("shift, collar 0.25: missed s", r["missed_s"], 1.75)
    check("shift, collar 0.25: false alarm s", r["false_alarm_s"], 1.75)
    check("shift, collar 0.25: DER", r["der"], 3.5 / 9.5)

    # 4. Overlap: A 0–10, B 5–15; hyp x 0–10, y 10–15. Overlap 5–10 has one hyp speaker:
    #    scored 20 s, 5 s missed (25%). Skipping overlap: 0–5 and 10–15 are both right (0%).
    ref, hyp = [(0, 10, "A"), (5, 15, "B")], [(0, 10, "x"), (10, 15, "y")]
    check("overlap scored", der(ref, hyp, 0)["der"], 0.25)
    check("overlap skipped", der(ref, hyp, 0, skip=True)["der"], 0.0)
    check("overlap skipped: scored", der(ref, hyp, 0, skip=True)["scored_s"], 10.0)
    #    Collar 0.25 with overlap: exclusions ±0.25 at 0, 5, 10, 15; scored 2×4.5 + 2×4.5 = 18 s
    #    (A 0.25–4.75, 5.25–9.75; B 5.25–9.75, 10.25–14.75), missed 5.25–9.75 = 4.5 s.
    r = der(ref, hyp, 0.25)
    check("overlap scored, collar 0.25: scored", r["scored_s"], 18.0)
    check("overlap scored, collar 0.25: DER", r["der"], 0.25)

    # 5. Optimal, not greedy mapping. Overlaps A–x 6, A–y 5, B–x 5. Greedy takes A–x (6) and
    #    leaves B unmapped: 10 s confused. Optimal A–y, B–x (10): 6 s confused of 16 s.
    ref = [(0, 11, "A"), (11, 16, "B")]
    hyp = [(0, 6, "x"), (6, 11, "y"), (11, 16, "x")]
    r = der(ref, hyp, 0)
    check("hungarian: confusion s", r["confusion_s"], 6.0)
    check("hungarian: DER", r["der"], 6 / 16)
    check("hungarian: mapping", float(r["mapping"] == {"A": "y", "B": "x"}), 1.0)

    # 6. More hypothesis than reference speakers: A 0–10 split over x 0–7 and y 7–10:
    #    A→x, 3 s confused (30%).
    check("split speaker", der([(0, 10, "A")], [(0, 7, "x"), (7, 10, "y")], 0)["der"], 0.3)

    # 7. A speaker's own overlapping segments count once; empty hypothesis is all missed.
    check("self-overlap counts once", der([(0, 10, "A"), (5, 12, "A")], [(0, 12, "x")], 0)["der"], 0.0)
    check("empty hypothesis", der([(0, 10, "A")], [], 0)["missed"], 1.0)

    # 8. UEM: only 0–5 scored; hyp speech outside it does not count.
    r = evaluate([(0, 10, "A")], [(0, 10, "x"), (20, 30, "y")], 0, uem=[(0, 5)], block=0)
    check("uem: scored", r["overlap_scored"]["scored_s"], 5.0)
    check("uem: DER", r["overlap_scored"]["der"], 0.0)

    # 9. Stability: A speaks 0–1200; label x until 700, then y. Blocks of 600 s: block 0 is
    #    100% x, block 1 has 100 of 600 s on x.
    st = evaluate([(0, 1200, "A")], [(0, 700, "x"), (700, 1200, "y")], 0, block=600)["stability"]
    sp = st["speakers"]["A"]
    check("stability: label", float(sp["label"] == "x"), 1.0)
    check("stability: block 0", sp["blocks"][0]["share"], 1.0)
    check("stability: block 1", sp["blocks"][1]["share"], 100 / 600)
    check("stability: min", st["min_share"], 100 / 600)
    #    Unlabelled (missed) speech does not count; short blocks are left out of the minimum.
    st = evaluate([(0, 605, "A")], [(0, 300, "x"), (600, 605, "y")], 0, block=600, min_s=10)["stability"]
    check("stability: missed speech ignored", st["speakers"]["A"]["blocks"][0]["share"], 1.0)
    check("stability: short block not counted", st["min_share"], 1.0)

    # 10. Parsing: RTTM, `start end name` with spaces and m:ss, comments; file id from name.
    rttm = parse_labels(["SPEAKER mtg 1 0.37 1.39 <NA> <NA> MEO015 <NA> <NA>",
                         "SPKR-INFO mtg 1 <NA> <NA> <NA> unknown MEO015 <NA> <NA>"], "x")
    check("rttm parse", float(rttm == {"mtg": [(0.37, 0.37 + 1.39, "MEO015")]}), 1.0)
    txt = parse_labels(["# comment", "0 12.5 Jan de Vries", "1:02.5\t1:05\tAnna", ""], "meeting-01")
    check("text parse", float(txt == {"meeting-01": [(0.0, 12.5, "Jan de Vries"), (62.5, 65.0, "Anna")]}), 1.0)
    try:
        parse_labels(["5 4 A"], "x", "bad.txt")
        failures.append("reject end < start")
        print("FAIL reject end < start")
    except ValueError as e:
        print(f"ok   reject end < start: {e}")

    # 11. Hungarian against brute force on random rectangular matrices.
    rng = random.Random(1)
    bad = 0
    for _ in range(300):
        n, m = rng.randint(1, 5), rng.randint(1, 6)
        ov = {(f"r{i}", f"h{j}"): rng.choice([0, rng.random()]) for i in range(n) for j in range(m)}
        got = sum(ov[k] for k in optimal_mapping(ov).items())
        rs, hs = [f"r{i}" for i in range(n)], [f"h{j}" for j in range(m)]
        if n <= m:
            best = max(sum(ov[r, h] for r, h in zip(rs, p)) for p in itertools.permutations(hs, n))
        else:
            best = max(sum(ov[r, h] for r, h in zip(p, hs)) for p in itertools.permutations(rs, m))
        bad += abs(got - best) > 1e-9
    check("hungarian = brute force (300 random cases, mismatches)", float(bad), 0.0)

    print(f"\n{'all passed' if not failures else f'{len(failures)} FAILED: ' + ', '.join(failures)}")
    return 0 if not failures else 1


# --- main ----------------------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n", 1)[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog=__doc__.split("\n\n", 1)[1])
    ap.add_argument("ref", nargs="?", help="reference RTTM/text file or directory")
    ap.add_argument("hyp", nargs="?", help="hypothesis RTTM/text file or directory")
    ap.add_argument("--collar", type=float, default=0.25, help="seconds on each side of a reference boundary (0.25)")
    ap.add_argument("--uem", help="UEM file or directory: score only these regions")
    ap.add_argument("--stability", type=float, default=600.0, metavar="BLOCK_S",
                    help="block length for label stability, seconds (600; 0 = off)")
    ap.add_argument("--stability-min", type=float, default=10.0, metavar="S",
                    help="leave blocks with less speech of a speaker out of the minimum (10)")
    ap.add_argument("--json", action="store_true", help="print JSON instead of tables")
    ap.add_argument("--self-test", action="store_true", help="run the built-in tests")
    a = ap.parse_args()
    if a.self_test:
        sys.exit(self_test())
    if not a.ref or not a.hyp:
        ap.error("give REF and HYP (or --self-test)")

    ref, hyp = read_input(a.ref), read_input(a.hyp)
    uem = read_uem(a.uem) if a.uem else None
    if not os.path.isdir(a.ref) and not os.path.isdir(a.hyp) and len(ref) == 1 and len(hyp) <= 1:
        (fid,) = ref
        pairs = [(fid, ref[fid], next(iter(hyp.values()), []))]
    else:
        for fid in sorted(ref.keys() - hyp.keys()):
            print(f"warning: no hypothesis for {fid}; skipped", file=sys.stderr)
        for fid in sorted(hyp.keys() - ref.keys()):
            print(f"warning: no reference for {fid}; skipped", file=sys.stderr)
        pairs = [(fid, ref[fid], hyp[fid]) for fid in sorted(ref.keys() & hyp.keys())]
    if not pairs:
        sys.exit("nothing to score")

    results = {}
    for fid, r, h in pairs:
        u = None
        if uem is not None:
            u = uem.get(fid) or (next(iter(uem.values())) if len(uem) == 1 else None)
            if u is None:
                print(f"warning: no UEM for {fid}; scoring all of it", file=sys.stderr)
        results[fid] = evaluate(r, h, a.collar, u, a.stability, a.stability_min)
    total = total_of(results)
    if a.json:
        print(json.dumps({"collar_s": a.collar, "files": results, "total": total}, indent=1))
    else:
        print_report(results, total, a.collar)


if __name__ == "__main__":
    main()
