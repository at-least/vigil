#!/usr/bin/env bash
# Writes cuts.json beside it: texts, each with the most bytes of UTF-8 it may take and what is then sent of it. A text
# within the bound is sent as it is, one that ends as a cut one does too; of a longer one its beginning, whole code
# points, and after it how many bytes were left out, `+N_bytes`, all within the bound. The room for the note is that of
# the longest it can be, the one of all the text's bytes, so a cut text may be some bytes under its bound. Python
# computes it, apart from the server and from every SDK, whose tests read the file. Run from anywhere; it prints what
# it wrote. The file is replaced once it is whole: where a step fails, it stays as it was.
set -euo pipefail
cd "$(dirname "$0")"
trap 'rm -f cuts.json.tmp' EXIT
python3 -I - >cuts.json.tmp <<'PY'
import json, sys

def size(text):
    return len(text.encode("utf-8"))

def cut(text, limit):
    if size(text) <= limit:
        return text
    room = limit - size(f"+{size(text)}_bytes")
    kept = ""
    for point in text:
        if size(kept + point) > room:
            break
        kept += point
    return f"{kept}+{size(text) - size(kept)}_bytes"

cases = [
    ("", 30),
    ("x" * 30, 30),
    ("x" * 31, 30),
    # its note has a digit less than the one of all its bytes
    ("x" * 105, 30),
    # code points of two, three and four bytes, none of them cut in two
    ("é" * 40, 30),
    ("購" * 100, 30),
    ("a" + "😀" * 20, 30),
    # one character of a letter and its marks is many code points
    ("e" + "\u0301" * 40, 30),
    # cut before: within the bound it is not cut again
    (cut("購" * 100, 30), 30),
]
json.dump({
    "made": "sdk/testdata/record-cuts.sh: the beginning of a text past its bound and how many bytes were left out, "
            "all within the bound, in bytes of UTF-8",
    "cases": [{"text": text, "limit": limit, "cut": cut(text, limit)} for text, limit in cases],
}, sys.stdout, indent=2)
print()
PY
texts=$(grep -c '"cut": ' cuts.json.tmp) || { echo "record-cuts.sh: no text was cut" >&2; exit 1; }
mv cuts.json.tmp cuts.json
echo "wrote cuts.json: $texts texts"
