"""Word error rate for the spike's JSONL/JSON outputs. No dependencies.

usage:
  python3 wer.py utterances.jsonl [--field hyp|hyp_direct]   # per-utterance file (fleurs)
  python3 wer.py concat.json                                  # one long recording (concat)
"""
import json
import re
import sys
import unicodedata


def normalize(text: str) -> list[str]:
    """Lowercase, drop punctuation (keep in-word apostrophes and hyphens as spaces), split."""
    text = unicodedata.normalize("NFC", text).lower()
    text = text.replace("-", " ")
    text = re.sub(r"[^\w\s']", " ", text)
    text = re.sub(r"(?<!\w)'|'(?!\w)", " ", text)
    return text.split()


def edit_counts(ref: list[str], hyp: list[str]) -> tuple[int, int, int]:
    """(substitutions, deletions, insertions) via Levenshtein alignment."""
    prev = [(j, 0, 0, j) for j in range(len(hyp) + 1)]  # (cost, S, D, I)
    for i in range(1, len(ref) + 1):
        cur = [(i, 0, i, 0)]
        for j in range(1, len(hyp) + 1):
            if ref[i - 1] == hyp[j - 1]:
                cand = [prev[j - 1]]
            else:
                c, s, d, n = prev[j - 1]
                cand = [(c + 1, s + 1, d, n)]
            c, s, d, n = prev[j]
            cand.append((c + 1, s, d + 1, n))
            c, s, d, n = cur[j - 1]
            cand.append((c + 1, s, d, n + 1))
            cur.append(min(cand))
        prev = cur
    _, s, d, n = prev[-1]
    return s, d, n


def score(pairs):
    S = D = I = N = 0
    for ref, hyp in pairs:
        r, h = normalize(ref), normalize(hyp)
        s, d, i = edit_counts(r, h)
        S, D, I, N = S + s, D + d, I + i, N + len(r)
    return {"wer": (S + D + I) / max(N, 1), "sub": S, "del": D, "ins": I, "ref_words": N}


def main():
    path = sys.argv[1]
    field = sys.argv[sys.argv.index("--field") + 1] if "--field" in sys.argv else "hyp"
    if path.endswith(".jsonl"):
        rows = [json.loads(l) for l in open(path, encoding="utf-8") if l.strip()]
        res = score((r["ref"], r[field]) for r in rows)
        res["utterances"] = len(rows)
        res["audio_s"] = sum(r["audio_s"] for r in rows)
        res["engine_s"] = sum(r["engine_s"] for r in rows)
    else:
        doc = json.load(open(path, encoding="utf-8"))
        res = score([(doc["ref"], doc["hyp"])])
        res["audio_s"] = doc["audio_s"]
    res["field"] = field
    print(json.dumps(res))


if __name__ == "__main__":
    main()
