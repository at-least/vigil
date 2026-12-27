#!/usr/bin/env bash
# Records what this Mac's swift-demangle answers for each name of names.txt
# ("#" lines are comments), one process a name, one at a time and ended after
# three seconds, since it crashes on some and on others never returns while
# its memory grows (run over many names at once with no limit, it took all of
# a Mac's memory and swap): swift-demangle/simplified.txt (--simplified, what
# Xcode and atos show) and swift-demangle/no-sugar.txt (--no-sugar, which
# writes Swift.Array<Swift.Int> for [Swift.Int]).
# Both are replaced once both are whole: where a step fails, they stay as they were.
# swiftDemangleAnswersTheSame compares the port with both. Run it again when the port moves to another Swift tag.
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d ./recording.XXXXXX)
trap 'rm -rf "$work"' EXIT
grep -v -e '^#' -e '^$' names.txt >"$work/names" ||
  { echo "record-swift-demangle.sh: no name read from $PWD/names.txt: restore it, git checkout -- $PWD/names.txt" >&2; exit 1; }
tool=$(xcrun -f swift-demangle)
# an xcrun or a swift that fails leaves no version, which is refused below, with all it printed
if said=$(xcrun swift --version 2>&1); then
  version=$(sed -n 's/.*\(Apple Swift version [0-9.]*\).*/\1/p' <<<"$said" | sed -n 1p)
else
  version=
fi
[ -n "$version" ] ||
  { echo "record-swift-demangle.sh: no version read from \`xcrun swift --version\`, which printed '$said': mend what it says" >&2; exit 1; }
for mode in simplified no-sugar; do
  printf '# swift-demangle --%s of %s: a name, an arrow and the answer a line\n' "$mode" "$version" >"$work/$mode.txt"
  while IFS= read -r name; do
    if answer=$(perl -e 'alarm 3; exec @ARGV or exit 127' "$tool" "--$mode" --compact -- "$name" 2>/dev/null); then
      printf '%s ---> %s\n' "$name" "$answer"
    else
      printf '%s ---> <no answer>\n' "$name"
    fi
  done <"$work/names" >>"$work/$mode.txt"
  # the header, and an answer
  [ "$(grep -c -v ' ---> <no answer>$' "$work/$mode.txt")" -gt 1 ] ||
    { echo "record-swift-demangle.sh: $tool --$mode answered none of the names: run it on one by hand to see why" >&2; exit 1; }
done
mkdir -p swift-demangle
for mode in simplified no-sugar; do
  out=swift-demangle/$mode.txt
  mv "$work/$mode.txt" "$out"
  echo "wrote $out: $(grep -c ' ---> ' "$out") names, $(grep -c ' ---> <no answer>$' "$out" || true) without an answer"
done
