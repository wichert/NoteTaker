#!/usr/bin/env python3
"""Suggestions (M6): how many are right, and how many of the transcript's errors they fix.

  apple-eval concat ... --keep DIR
  apple-eval suggest --dir DIR --out found.json [--vocabulary FILE]
  suggest.py DIR found.json [--min-gain G]

Each proposal found in the text (validated or not) is labelled with the reference there
(align.py):
  right   the new words are what was said,
  wrong   the old words were already what was said (the proposal would add an error),
  other   neither (a change from one error to another, or a place the alignment cannot tell).
Words are compared without case and punctuation, as wer.py does.

Reported: precision (right / labelled) of the model's raw proposals, of those that pass the
core's validation, and of the suggestions kept after the audio check, at the core's threshold
and at others (each proposal's gain is in found.json); the same for name spellings, and for
word-list proposals (ADR 0010, kind word_list) when found.json has any; recall
(word errors the kept suggestions fix / all word errors); WER before and after taking over every
suggestion; and the time per hour of audio.
"""
import argparse, json, sys

from align import align, load
from wer import edit_counts, normalize


def key(text):
    return normalize(text)


def label(p, words, utterances, per, where):
    """(right / wrong / other, the reference there) for a proposal at words[first:first + count]."""
    first, count = p["first"], p["count"]
    u = where.get(first)
    if u is None or where.get(first + count - 1) != u:
        return "other", None
    idx = per[u]
    ref = utterances[u]["ref"].split()
    spans = align(ref, [words[i]["text"] for i in idx])
    a, b = idx.index(first), idx.index(first) + count
    # The reference words written at or between these words.
    said = [r for r, s in enumerate(spans) if s and s[0] < b and (s[1] > a or (s[0] == s[1] and a <= s[0] < b))]
    if not said:
        return "other", None
    # Reference words aligned partly outside the proposal: the comparison is unfair.
    if any(spans[r][0] < a or spans[r][1] > b for r in said):
        # Reference words written partly outside these words ("Taipei IT Month" over "Taipae"):
        # right if the new letters are in them and the old ones not.
        said = " ".join(ref[said[0]:said[-1] + 1])
        letters = lambda t: "".join(key(t))
        new, old, region = letters(p["new"]), letters(p["old"]), letters(said)
        if new in region and old not in region:
            return "right", said + " (and more)"
        if old in region and new not in region:
            return "wrong", said + " (and more)"
        return "other", said + " (and more)"
    # Reference words with nothing written, just before or after: part of it too.
    lo, hi = said[0], said[-1]
    while lo > 0 and spans[lo - 1] and spans[lo - 1][0] == spans[lo - 1][1] == a:
        lo -= 1
    while hi + 1 < len(ref) and spans[hi + 1] and spans[hi + 1][0] == spans[hi + 1][1] == b:
        hi += 1
    said = " ".join(ref[lo:hi + 1])
    truth = key(said)
    if key(p["new"]) == truth:
        return "right", said
    if key(p["old"]) == truth:
        return "wrong", said
    return "other", said


def wer(words, utterances, per, replace, limit):
    """Word errors per utterance (those within the first `limit` words) after writing `replace`
    ({first: (count, new)})."""
    errors = n = 0
    for u, idx in zip(utterances, per):
        if idx and idx[-1] >= limit:
            break
        hyp = []
        skip = set()
        for i in idx:
            if i in skip:
                continue
            if i in replace:
                count, new = replace[i]
                hyp.append(new)
                skip.update(range(i, i + count))
            else:
                hyp.append(words[i]["text"])
        r = normalize(u["ref"])
        s, d, ins = edit_counts(r, normalize(" ".join(hyp)))
        errors += s + d + ins
        n += len(r)
    return errors, n


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("dir")
    ap.add_argument("found")
    ap.add_argument("--min-gain", type=float, help="the audio check's threshold (default: the run's)")
    ap.add_argument("--show", action="store_true", help="list every labelled proposal")
    args = ap.parse_args()
    words, utterances, per = load(args.dir)
    found = json.load(open(args.found, encoding="utf-8"))
    where = {i: u for u, idx in enumerate(per) for i in idx}
    min_gain = found["min_gain"] if args.min_gain is None else args.min_gain
    verdicts = [v for v in found["verdicts"] if v.get("first") is not None and v["first"] + v["count"] <= len(words)]
    for v in verdicts:
        v["label"], v["said"] = label(v, words, utterances, per, where)
    pct = lambda a, b: f"{100 * a / b:.1f}%" if b else "-"

    def line(name, items):
        c = {k: sum(v["label"] == k for v in items) for k in ("right", "wrong", "other")}
        print(f"  {name}: {len(items)}, right {c['right']} ({pct(c['right'], len(items))}),"
              f" wrong {c['wrong']}, other {c['other']}")

    raw = [v for v in found["verdicts"] if v["kind"] == "model"]
    print(f"{found['words']} words, {found['audio_s'] / 60:.1f} min of audio")
    print(f"model proposals: {len(raw)}; rejected before being looked up: {sum(v.get('first') is None for v in raw)}")
    reasons = {}
    for v in found["verdicts"]:
        reasons[v["verdict"]] = reasons.get(v["verdict"], 0) + 1
    print("  verdicts: " + ", ".join(f"{k} {n}" for k, n in sorted(reasons.items(), key=lambda kv: -kv[1])))
    for kind in ("model", "spelling", "word_list"):
        items = [v for v in verdicts if v["kind"] == kind]
        if kind == "word_list" and not items:
            continue  # the suggestion search itself makes none: only listed when a run has some
        print(f"{kind}:")
        line("found in the text", items)
        scored = [v for v in items if "gain" in v]
        line("valid (scored)", scored)
        line(f"kept (gain > {min_gain:g})", [v for v in scored if v["gain"] > min_gain])
        for g in (-5, -10, -15, -20, -30, -40):
            line(f"  if gain > {g}", [v for v in scored if v["gain"] > g])
    if args.show:
        for v in sorted(verdicts, key=lambda v: v["first"]):
            print(f"{v['label']:5} {v['kind']:9} {v.get('gain', float('nan')):7.1f} {v['verdict']:16}"
                  f" {v['old']!r} -> {v['new']!r} (said: {v['said']!r})")

    kept = [v for v in verdicts if "gain" in v and v["gain"] > min_gain]
    limit = found["words"]
    before, n = wer(words, utterances, per, {}, limit)
    after, _ = wer(words, utterances, per, {v["first"]: (v["count"], v["new"]) for v in kept}, limit)
    right = [v for v in kept if v["label"] == "right"]
    only_right, _ = wer(words, utterances, per, {v["first"]: (v["count"], v["new"]) for v in right}, limit)
    print(f"word errors: {before} of {n} words (WER {pct(before, n)})")
    print(f"  after taking over all {len(kept)} kept: {after} (WER {pct(after, n)})")
    print(f"  recall, errors the right ones fix: {before - only_right} ({pct(before - only_right, before)})")
    hours = found["audio_s"] / 3600
    print(f"time: {found['wall_s']:.0f} s ({found['model_s']:.0f} s model, {found['scoring_s']:.1f} s scoring),"
          f" {found['wall_s'] / 60 / hours:.1f} min per hour of audio")


if __name__ == "__main__":
    main()
