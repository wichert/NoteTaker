#!/usr/bin/env python3
"""Word lists (M4): a term list from references, and how often its terms are written right.

  vocab.py names --tsv eval/data/fleurs-nl/test.tsv > names.txt
      Capitalized words inside sentences of the references (names, places, languages): a word
      list that occurs in the audio.
  vocab.py hits --list names.txt [--list more.txt] RESULT.json|RESULT.jsonl [...]
      For apple-eval results (concat: one JSON object; fleurs: one per line, summed): per term,
      how often the reference has it and how often the transcript wrote it exactly (case and
      hyphens included), counted per recording. Hit rate = written (at most as often as said) /
      said; extra = written more often than said (a term written where it was not said).
"""
import argparse, collections, json, re, sys


def words(text):
    return [re.sub(r"^[^\w]+|[^\w]+$", "", w) for w in text.split()]


def names(tsv):
    seen = collections.Counter()
    for line in open(tsv, encoding="utf-8"):
        c = line.rstrip("\n").split("\t")
        if len(c) < 3:
            continue
        raw = c[2].split()
        for i, w in enumerate(raw):
            if i == 0 or re.search(r"[.!?:]$", raw[i - 1]):
                continue  # a capital at the start of a sentence says nothing
            t = re.sub(r"^[^\w]+|[^\w]+$", "", w)
            if len(t) >= 3 and t[0].isupper():
                seen[t] += 1
    return sorted(seen)


def read_list(path):
    out = []
    for line in open(path, encoding="utf-8"):
        line = line.strip()
        if line and not line.startswith("#"):
            out.append(line.split("|")[0].strip())
    return out


def count(term, ws):
    """Occurrences of `term` (one or more words) in the word list `ws`, exactly."""
    parts = term.split()
    n = len(parts)
    return sum(ws[i:i + n] == parts for i in range(len(ws) - n + 1))


def hits(terms, results):
    said = written = extra = 0
    per = collections.defaultdict(lambda: [0, 0])
    for result in results:
        ref, hyp = words(result["ref"]), words(result["hyp"])
        for t in terms:
            r, h = count(t, ref), count(t, hyp)
            said += r
            written += min(r, h)
            extra += max(0, h - r)
            if r or h:
                per[t][0] += r
                per[t][1] += h
    per = {t: tuple(v) for t, v in per.items()}
    return {"said": said, "written": written, "extra": extra,
            "hit_rate": written / said if said else None, "per_term": per}


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    n = sub.add_parser("names")
    n.add_argument("--tsv", required=True)
    h = sub.add_parser("hits")
    h.add_argument("--list", action="append", required=True)
    h.add_argument("results", nargs="+")
    h.add_argument("--json", action="store_true")
    a = ap.parse_args()
    if a.cmd == "names":
        print("\n".join(names(a.tsv)))
        return
    terms = [t for path in a.list for t in read_list(path)]
    for path in a.results:
        text = open(path, encoding="utf-8").read()
        if path.endswith(".jsonl"):
            results = [json.loads(line) for line in text.splitlines() if line.strip()]
        else:
            results = [json.loads(text)]
        r = hits(terms, results)
        if a.json:
            print(json.dumps({"result": path, **r}, ensure_ascii=False))
        else:
            rate = "-" if r["hit_rate"] is None else f"{r['hit_rate']:.1%}"
            print(f"{path}: said {r['said']}, written {r['written']} ({rate}), extra {r['extra']}")


if __name__ == "__main__":
    main()
