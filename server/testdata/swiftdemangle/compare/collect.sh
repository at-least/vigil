#!/usr/bin/env bash
# Writes <corpus dir>/names.txt: every Swift symbol (a name starting $s, $S, $e or _ before one) defined in the
# toolchain's own libraries and programs and in each further binary named, sorted and unique. Run on Linux:
#   server/testdata/swiftdemangle/compare/collect.sh <corpus dir> [<ELF or Mach-O file>...]
# names.txt is replaced once it is whole: where a step fails, it stays as it was.
# llvm-nm reads Mach-O as well as ELF; the NDK's is used when no other is on PATH.
set -euo pipefail
corpus=${1:?usage: collect.sh <corpus dir> [<ELF or Mach-O file>...]}
shift
. "$(dirname "$0")/toolchain.sh"
nm=$(command -v llvm-nm || printf '%s\n' "${ANDROID_HOME:-}"/ndk/*/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-nm | tail -1)
[ -x "$nm" ] || {
  ndk=$(sed -n 's/^ndk=//p' "$(dirname "$0")/../../debuginfo/record-llvm-symbolizer.sh")
  echo "collect.sh: no llvm-nm on PATH, and none in an NDK of ANDROID_HOME (${ANDROID_HOME:-unset}):" \
    "set ANDROID_HOME to the folder of an Android SDK, and there: sdkmanager --install \"ndk;$ndk\"" >&2
  exit 1
}
echo "collect.sh: $toolchain and $# files named, read by $nm" >&2
for file in "$@"; do
  [ -f "$file" ] || { echo "collect.sh: $file is no file" >&2; exit 1; }
done
mkdir -p "$corpus"
work=$(mktemp -d "$corpus/collect.XXXXXX")
trap 'rm -rf "$work"' EXIT
# swift_symbols <file>: its Swift names, from either of its tables; none where it has no table or is no binary, as the
# scripts of the toolchain's bin are
swift_symbols() {
  for table in --no-sort -D; do
    "$nm" "$table" --defined-only "$1" 2>/dev/null || true
  done | awk '{ print $NF }' | { grep -E '^_?\$[sSe]' || [ $? -eq 1 ]; }
}
: >"$work/all"
for file in "$toolchain"/lib/swift/linux/*.so "$toolchain"/lib/swift/host/*.so "$toolchain"/lib/swift/host/compiler/*.so \
  "$toolchain"/lib/*.so "$toolchain"/bin/*; do
  # a pattern that matched nothing, or a folder
  [ -f "$file" ] || continue
  swift_symbols "$file" >"$work/one"
  if [ -s "$work/one" ]; then cat "$work/one" >>"$work/all"; else echo "${file#"$toolchain"/}" >>"$work/none"; fi
done
[ ! -s "$work/none" ] || echo "collect.sh: no Swift symbol in $(tr "\n" " " <"$work/none")" >&2
for file in "$@"; do
  swift_symbols "$file" >"$work/one"
  [ -s "$work/one" ] || { echo "collect.sh: $file defines no Swift symbol $nm can read: give the file before it is stripped" >&2; exit 1; }
  cat "$work/one" >>"$work/all"
done
[ -s "$work/all" ] || {
  echo "collect.sh: $nm lists no Swift symbol in any file of $toolchain, so $corpus/names.txt is not written: run" \
    "$nm --defined-only -D on a file of $toolchain/lib/swift/linux to see why" >&2
  exit 1
}
LC_ALL=C sort -u "$work/all" >"$work/names.txt"
mv "$work/names.txt" "$corpus/names.txt"
echo "wrote $corpus/names.txt: $(wc -l <"$corpus/names.txt") names"
