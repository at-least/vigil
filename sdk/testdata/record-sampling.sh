#!/usr/bin/env bash
# Writes sampling.json beside it: rates with the text each has in vigil's entry of a tracestate (`r:<rate>`, server/SPEC.md
# 5.4), the shortest decimal that reads back as the rate, in plain digits with no trailing zero. Python writes them, apart
# from the servers' SDK, whose tests read the file. Run from anywhere; it prints what it wrote.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
python3 -I - "$here/sampling.json" <<'PY'
import decimal, json, os, sys

def rate_text(rate):
    # repr is the shortest decimal that reads back as the rate; "f" writes it in plain digits
    text = format(decimal.Decimal(repr(rate)), "f")
    return text.rstrip("0").rstrip(".") if "." in text else text

rates = [1.0, 0.5, 0.1, 0.3, 2 / 3, 0.001, 0.0001, 1e-05, 1e-07, 1.5e-10, 0.123456789012345678]
with open(f"{sys.argv[1]}.tmp", "w") as out:
    json.dump({
        "made": "sdk/testdata/record-sampling.sh",
        "rateTexts": [{"rate": r, "text": rate_text(r)} for r in rates],
    }, out, indent=2)
    out.write("\n")
# the former file stays as it was where a step before this failed
os.replace(f"{sys.argv[1]}.tmp", sys.argv[1])
print(f"wrote {sys.argv[1]}: {len(rates)} rates")
PY
