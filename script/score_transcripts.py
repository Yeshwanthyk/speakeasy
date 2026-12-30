#!/usr/bin/env python3
"""Score a transcript log (fixture_id, text JSONL) against a fixture manifest.

Mirrors speech-bench's wer-en-v1 lexical scoring closely enough to compare
before/after on the same transcripts: NFKC, lowercase, apostrophe folding,
punctuation removal, whitespace tokens. Prints WER, term recall, and
distractor hits, optionally split by a fixture id prefix (normal-/whisper-).
Usage: score_transcripts.py MANIFEST TRANSCRIPTS.jsonl [--show-diff]
"""
import json
import re
import sys
import unicodedata


def norm(text):
    text = unicodedata.normalize("NFKC", text).lower().replace("’", "'")
    return re.sub(r"[^\w\s']", " ", text).replace("'", "'").split()


def edits(ref, hyp):
    prev = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        cur = [i] + [0] * len(hyp)
        for j, h in enumerate(hyp, 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (r != h))
        prev = cur
    return prev[-1]


def contains(tokens, phrase):
    needle = norm(phrase)
    return any(tokens[i:i + len(needle)] == needle for i in range(len(tokens) - len(needle) + 1))


def main():
    manifest = {f["id"]: f for f in json.load(open(sys.argv[1]))["fixtures"]}
    texts = {j["fixture_id"]: j["text"] for j in map(json.loads, open(sys.argv[2]))}
    groups = {}
    for fid, text in texts.items():
        f = manifest[fid]
        ref, hyp = norm(f["reference"]), norm(text)
        for group in ("all", fid.split("-")[0]):
            g = groups.setdefault(group, [0, 0, 0, 0, 0, 0])
            g[0] += edits(ref, hyp); g[1] += len(ref)
            g[2] += sum(contains(hyp, t) for t in f.get("terms", [])); g[3] += len(f.get("terms", []))
            g[4] += sum(contains(hyp, t) for t in f.get("distractors", [])); g[5] += len(f.get("distractors", []))
        if "--show-diff" in sys.argv and ref != hyp:
            print(f"  {fid}: {text}")
    for name, (e, n, tr, tn, dh, dn) in sorted(groups.items()):
        print(f"{name:8} WER {100 * e / n:5.2f}%  terms {tr}/{tn} ({100 * tr / max(tn, 1):.0f}%)  distractor hits {dh}/{dn}")


if __name__ == "__main__":
    main()
