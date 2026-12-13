#!/usr/bin/env python3
"""Fixes (M5): does fixing a name once find its other wrong places?

  apple-eval concat ... --keep DIR
  correct.py tasks --dir DIR > tasks.json
      For each name (as vocab.py names finds them) the references have at least twice and the transcript gets
      wrong at least once: a fix of its first wrong place, as a person would make it, and where
      the name is in the transcript (per reference occurrence: the transcript's words there, by
      place among all words).
  apple-eval correct --dir DIR --tasks tasks.json --out found.json
  correct.py score --tasks tasks.json found.json
      Per other wrong place of the name: proposed or not, and checked (fixed by default) or not,
      split into the same words as the fixed place and words misheard differently. A proposal
      where the reference has no such name is false. Also: the name written right before the
      fix, and after it with the checked proposals.

Places in the transcript are found by aligning each utterance's reference with the words
written in its time span (utterances.json).
"""
import argparse, difflib, json, re, sys

EDGE = re.compile(r"^([^\w]*)(.*?)([^\w]*)$", re.S)


def norm(w):
    return re.sub(r"^[^\w]+|[^\w]+$", "", w).lower()


def transcript_words(transcript):
    out = []
    for seg in transcript["segments"]:
        for sentence in seg["sentences"]:
            for w in sentence["words"]:
                out.append(w)
    return out


def align(ref, hyp):
    """For each reference word, the hypothesis words it was written as (a range)."""
    m = difflib.SequenceMatcher(None, [norm(w) for w in ref], [norm(w) for w in hyp], autojunk=False)
    spans = [None] * len(ref)
    for op, i1, i2, j1, j2 in m.get_opcodes():
        if op == "equal" or (op == "replace" and i2 - i1 == j2 - j1):
            for k in range(i2 - i1):
                spans[i1 + k] = (j1 + k, j1 + k + 1)
        elif op == "replace":
            for k in range(i1, i2):
                spans[k] = (j1, j2)
        elif op == "delete":
            for k in range(i1, i2):
                spans[k] = (j1, j1)
    return spans


def occurrences(dir):
    """Per name: each reference occurrence as (first, count) of transcript words."""
    transcript = json.load(open(f"{dir}/transcript.json", encoding="utf-8"))
    utterances = json.load(open(f"{dir}/utterances.json", encoding="utf-8"))
    words = transcript_words(transcript)
    # Each written word goes to its utterance: the gaps between them split at their middle.
    per = [[] for _ in utterances]
    k = 0
    for i, w in enumerate(words):
        t = (w["start"] + w["end"]) / 2
        while k + 1 < len(utterances) and t > (utterances[k]["end"] + utterances[k + 1]["start"]) / 2:
            k += 1
        per[k].append(i)
    bare = lambda w: re.sub(r"^[^\w]+|[^\w]+$", "", w)
    # The names vocab.py names finds: capitalized, not at the start of a sentence...
    names = set()
    for u in utterances:
        ref = u["ref"].split()
        for r, w in enumerate(ref):
            if r > 0 and not re.search(r"[.!?:]$", ref[r - 1]) and len(bare(w)) >= 3 and bare(w)[0].isupper():
                names.add(bare(w))
    # ... and their places, at the start of a sentence too.
    found = {}
    for u, idx in zip(utterances, per):
        ref = u["ref"].split()
        hyp = [words[i]["text"] for i in idx]
        spans = align(ref, hyp)
        for r, w in enumerate(ref):
            name = bare(w)
            if name not in names:
                continue
            a, b = spans[r]
            first = idx[a] if a < len(idx) else (idx[-1] + 1 if idx else 0)
            found.setdefault(name, []).append((first, b - a))
    return words, found


def tasks(args):
    words, found = occurrences(args.dir)
    out = []
    for name, places in sorted(found.items()):
        if len(places) < 2:
            continue
        info = []
        for first, count in places:
            text = " ".join(w["text"] for w in words[first:first + count])
            core = EDGE.match(text).group(2) if count else ""
            info.append({"first": first, "count": count, "text": text, "right": core == name})
        wrong = [p for p in info if not p["right"] and p["count"] > 0]
        if not wrong:
            continue
        fix = wrong[0]
        prefix, core, suffix = EDGE.match(fix["text"]).groups()
        if not core:
            continue
        out.append({
            "name": name,
            "edit": {"first": fix["first"], "count": fix["count"], "text": prefix + name + suffix,
                     "wrong": core, "right": name},
            "places": info,
        })
    json.dump(out, sys.stdout, ensure_ascii=False, indent=1)
    print(f"{len(out)} fixes ({sum(norm(t['edit']['wrong']) == norm(t['name']) for t in out)} of case only)", file=sys.stderr)


def overlaps(a, b):
    return a["first"] < b["first"] + b["count"] and b["first"] < a["first"] + a["count"]


def count(tasks, results):
    c = {k: 0 for k in ["fixes", "same", "same_found", "same_checked", "other", "other_found", "other_checked",
                        "false", "false_checked", "said", "right_before", "right_after"]}
    seconds = []
    for r in results:
        t = tasks[r["name"]]
        fixed = t["edit"]
        key = [norm(w) for w in fixed["wrong"].split()]
        c["fixes"] += 1
        seconds.append(r["seconds"])
        for p in r["proposals"]:
            if not any(overlaps(p, place) for place in t["places"] if place["count"]):
                c["false"] += 1
                c["false_checked"] += p["checked"]
        for place in t["places"]:
            c["said"] += 1
            c["right_before"] += place["right"]
            if place["first"] == fixed["first"] or place["right"]:
                c["right_after"] += 1
                continue
            if not place["count"]:
                continue  # not written at all: nothing to select or propose
            kind = "same" if [norm(w) for w in place["text"].split()] == key else "other"
            props = [p for p in r["proposals"] if overlaps(p, place)]
            c[kind] += 1
            c[kind + "_found"] += bool(props)
            hit = any(p["checked"] and EDGE.match(p["new"]).group(2) == t["name"] for p in props)
            c[kind + "_checked"] += hit
            c["right_after"] += hit
    return c, seconds


def score(args):
    tasks = {t["name"]: t for t in json.load(open(args.tasks, encoding="utf-8"))}
    results = json.load(open(args.found, encoding="utf-8"))
    case_only = lambda r: norm(tasks[r["name"]]["edit"]["wrong"]) == norm(r["name"])
    pct = lambda a, b: f"{100 * a / b:.1f}%" if b else "-"
    for label, subset in [("all fixes", results),
                          ("fixes of letters", [r for r in results if not case_only(r)]),
                          ("fixes of case only", [r for r in results if case_only(r)])]:
        c, seconds = count(tasks, subset)
        print(f"{label}: {c['fixes']} ({c['said']} places of those names, {pct(c['right_before'], c['said'])} written right)")
        for kind, what in [("same", "same words"), ("other", "misheard differently")]:
            print(f"  other wrong places, {what}: {c[kind]}, proposed {c[kind + '_found']} ({pct(c[kind + '_found'], c[kind])}),"
                  f" checked {c[kind + '_checked']} ({pct(c[kind + '_checked'], c[kind])})")
        print(f"  false proposals: {c['false']} ({c['false_checked']} checked)")
        print(f"  name written right after the fix and the checked proposals: {pct(c['right_after'], c['said'])}")
        if seconds:
            print(f"  search time per fix: mean {sum(seconds) / len(seconds):.2f} s, max {max(seconds):.2f} s")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("tasks")
    t.add_argument("--dir", required=True)
    s = sub.add_parser("score")
    s.add_argument("--tasks", required=True)
    s.add_argument("found")
    args = ap.parse_args()
    tasks(args) if args.cmd == "tasks" else score(args)


if __name__ == "__main__":
    main()
