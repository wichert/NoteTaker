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
      --part before|after scores the part of a `live --vocabulary-at` run before or after the
      list was first used (its ref_before/hyp_before or ref_after/hyp_after).
  vocab.py coverage --names NAMES.txt --baseline NONE.json[l] --documents DOC.txt [...]
                    --list rules.txt [--list model.txt ...] [--json]
      How much words from documents can help (ADR 0010): the names (`names` above) that the
      baseline run without a list missed (written less often than said), those of them that
      occur in a document's text (`apple-eval terms --text DIR`: the most a list from the
      documents can gain), and per list (`apple-eval terms --out`, with or without --model) how
      many of those it holds, and its size.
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


def load_results(path, part=None):
    """apple-eval results (concat: one JSON object; fleurs: one per line), with `part`'s ref and
    hyp as theirs."""
    text = open(path, encoding="utf-8").read()
    if path.endswith(".jsonl"):
        results = [json.loads(line) for line in text.splitlines() if line.strip()]
    else:
        results = [json.loads(text)]
    if part:
        if any(f"ref_{part}" not in r for r in results):
            sys.exit(f"{path}: no ref_{part}/hyp_{part} (made by `apple-eval live --vocabulary-at`)")
        results = [{"ref": r[f"ref_{part}"], "hyp": r[f"hyp_{part}"]} for r in results]
    return results


def coverage(names, baseline, documents, lists):
    said, written = collections.Counter(), collections.Counter()
    for result in baseline:
        ref, hyp = words(result["ref"]), words(result["hyp"])
        for t in names:
            r = count(t, ref)
            said[t] += r
            written[t] += min(r, count(t, hyp))
    missed = [t for t in names if written[t] < said[t]]
    texts = [words(open(d, encoding="utf-8").read()) for d in documents]
    in_docs = [t for t in missed if any(count(t, ws) for ws in texts)]
    per_list = []
    for path in lists:
        held = set(read_list(path))
        per_list.append({"list": path, "size": len(held), "holds": sum(t in held for t in in_docs),
                         "holds_missed": sum(t in held for t in missed),
                         "lacks": [t for t in in_docs if t not in held]})
    return {"names": len(names), "missed": len(missed), "in_documents": len(in_docs),
            "in_documents_terms": in_docs, "lists": per_list}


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
    h.add_argument("--part", choices=("before", "after"),
                   help="the part of a `live --vocabulary-at` run before or after the list was used")
    c = sub.add_parser("coverage", help="how many missed names a list from the documents holds")
    c.add_argument("--names", required=True, help="the names said (vocab.py names)")
    c.add_argument("--baseline", required=True, help="a run without a list (.json or .jsonl)")
    c.add_argument("--documents", nargs="+", required=True, help="document texts (apple-eval terms --text)")
    c.add_argument("--list", action="append", required=True, help="a list from the documents (apple-eval terms --out)")
    c.add_argument("--json", action="store_true")
    a = ap.parse_args()
    if a.cmd == "names":
        print("\n".join(names(a.tsv)))
        return
    if a.cmd == "coverage":
        r = coverage(read_list(a.names), load_results(a.baseline), a.documents, a.list)
        if a.json:
            print(json.dumps(r, ensure_ascii=False))
            return
        print(f"{r['names']} names, {r['missed']} missed without a list, {r['in_documents']} of those in the documents")
        for l in r["lists"]:
            print(f"{l['list']}: {l['size']} words, holds {l['holds']} of the {r['in_documents']}"
                  f" ({l['holds_missed']} of all {r['missed']} missed)")
        return
    terms = [t for path in a.list for t in read_list(path)]
    for path in a.results:
        r = hits(terms, load_results(path, a.part))
        if a.json:
            print(json.dumps({"result": path, **r}, ensure_ascii=False))
        else:
            rate = "-" if r["hit_rate"] is None else f"{r['hit_rate']:.1%}"
            print(f"{path}: said {r['said']}, written {r['written']} ({rate}), extra {r['extra']}")


if __name__ == "__main__":
    main()
