"""Places in a kept transcript (`apple-eval concat --keep DIR`) and what the references say there.

Each written word goes to the utterance whose time span it is in (the gaps between utterances
split at their middle); within an utterance, the reference is aligned with the words written.
Shared by correct.py and suggest.py.
"""
import difflib, json, re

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


def load(dir):
    """(transcript words, utterances, per utterance the indices of its words)."""
    transcript = json.load(open(f"{dir}/transcript.json", encoding="utf-8"))
    utterances = json.load(open(f"{dir}/utterances.json", encoding="utf-8"))
    words = transcript_words(transcript)
    per = [[] for _ in utterances]
    k = 0
    for i, w in enumerate(words):
        t = (w["start"] + w["end"]) / 2
        while k + 1 < len(utterances) and t > (utterances[k]["end"] + utterances[k + 1]["start"]) / 2:
            k += 1
        per[k].append(i)
    return words, utterances, per
