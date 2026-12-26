#!/usr/bin/env bash
# Writes swift-demangle's answers for <corpus dir>/names.txt ("#" lines are comments) to <corpus dir>/simplified.txt
# and no-sugar.txt in record-swift-demangle.sh's format, the names in chunks run side by side. A chunk the tool does
# not finish within a minute or within 1 GB (it crashes on some names, and on others never returns while its memory
# grows) is run again a name at a time, each ended after three seconds. Both files are replaced once both are whole: where
# a step fails, they stay as they were.
#   server/testdata/swiftdemangle/compare/record.sh <corpus dir>
set -euo pipefail
corpus=$(cd "${1:?usage: record.sh <corpus dir>}" && pwd)
. "$(dirname "$0")/toolchain.sh"
tool=$toolchain/bin/swift-demangle
work=$(mktemp -d "$corpus/record.XXXXXX")
trap 'rm -rf "$work"' EXIT
grep -q -v -e '^#' -e '^$' "$corpus/names.txt" || { echo "record.sh: $corpus/names.txt holds no name: run $(dirname "$0")/collect.sh $corpus first" >&2; exit 1; }
grep -v -e '^#' -e '^$' "$corpus/names.txt" | split -l 2000 -a 4 - "$work/chunk."
for mode in simplified no-sugar; do
  # shellcheck disable=SC2016
  printf '%s\n' "$work"/chunk.???? | xargs -P 8 -I{} bash -c '
    set -euo pipefail
    names=$1 tool=$2 mode=$3
    ulimit -v 1000000
    if timeout 60 xargs -d "\n" "$tool" "--$mode" --compact -- <"$names" >"$names.$mode" 2>/dev/null \
      && [ "$(wc -l <"$names.$mode")" -eq "$(wc -l <"$names")" ]; then
      paste "$names" "$names.$mode" | sed "s/\t/ ---> /" >"$names.$mode.lines"
    else
      echo "record.sh: --$mode did not finish ${names##*/} ($(wc -l <"$names") names): again, a name at a time" >&2
      while IFS= read -r name; do
        if answer=$(timeout 3 "$tool" "--$mode" --compact -- "$name" 2>/dev/null); then
          printf "%s ---> %s\n" "$name" "$answer"
        else
          printf "%s ---> <no answer>\n" "$name"
        fi
      done <"$names" >"$names.$mode.lines"
    fi' _ {} "$tool" "$mode"
  {
    printf '# swift-demangle --%s of Swift %s (Linux): a name, an arrow and the answer a line\n' "$mode" "$version"
    cat "$work"/chunk.????."$mode".lines
  } >"$work/$mode.txt"
  # the header, and an answer
  [ "$(grep -c -v ' ---> <no answer>$' "$work/$mode.txt")" -gt 1 ] ||
    { echo "record.sh: $tool --$mode answered none of the names: run it on one by hand to see why" >&2; exit 1; }
done
for mode in simplified no-sugar; do
  mv "$work/$mode.txt" "$corpus/$mode.txt"
  echo "wrote $corpus/$mode.txt: $(grep -c ' ---> ' "$corpus/$mode.txt") names, $(grep -c ' ---> <no answer>$' "$corpus/$mode.txt" || true) without an answer"
done
