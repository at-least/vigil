#!/usr/bin/env bash
# Records, for every library build-elf.sh built under <corpus dir>, the addresses DebugInfo is compared at and what
# the NDK that built the library answers there: <lib>.addresses (each function symbol's first, middle and last
# instruction, from the symbol table, so no reader's DWARF chooses them) and <lib>.llvm-symbolizer.txt, written as
# ../record-llvm-symbolizer.sh writes its answers, both put in their place once both are whole. Then
# compare.sh. Run on Linux:
#   server/testdata/debuginfo/compare/record-elf.sh <corpus dir>
set -euo pipefail
out=$(cd "${1:?usage: record-elf.sh <corpus dir>}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
list=$(mktemp)
trap 'rm -f "$list"' EXIT
# a file and no pipe, so a folder find cannot read ends the script
find "$out" -name '*.so' -path '*/ndk*' >"$list"
[ -s "$list" ] || { echo "no library under $out/ndk*: run $here/build-elf.sh $out first" >&2; exit 1; }
# shellcheck disable=SC2016 # the inner shell expands them
sort "$list" |
  xargs -P "$(nproc)" -I{} bash -c '
    set -euo pipefail
    so=$1
    [ -s "$so.llvm-symbolizer.txt" ] && { echo "kept $so.llvm-symbolizer.txt, recorded before; to record it again: rm $so.llvm-symbolizer.txt"; exit 0; }
    ndk=$(echo "$so" | sed "s|.*/ndk\([^/]*\)/.*|\1|")
    bin=${ANDROID_HOME:?the Android SDK}/ndk/$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin
    case $so in */arm64-v8a/*) align=4 ;; *) align=1 ;; esac
    trap "rm -f \"\$so\".*.tmp" EXIT
    if said=$("$bin/llvm-symbolizer" --version 2>&1); then
      version=$(sed -n "s/.*LLVM version //p" <<<"$said")
    else
      version=
    fi
    [ -n "$version" ] || { echo "$so: no version read from $bin/llvm-symbolizer --version, which printed '\''$said'\'': sdkmanager --install \"ndk;$ndk\"" >&2; exit 1; }
    # decimal, so any awk reads the values and sizes; on x86_64 any byte is an address
    "$bin/llvm-nm" --defined-only -S -t d "$so" >"$so.symbols.tmp"
    awk -v align="$align" "NF == 4 && \$3 ~ /^[tTwW]\$/ && \$2 + 0 > 0 {
      start = \$1 + 0; size = \$2 + 0
      print start; mid = start + int(size / 2); print mid - mid % align
      last = start + size - 1; print last - last % align
    }" "$so.symbols.tmp" | sort -nu | awk "{ printf \"0x%x\n\", \$1 }" >"$so.addresses.tmp"
    [ -s "$so.addresses.tmp" ] || { echo "$so: llvm-nm lists no function symbol with a size, so there is no address to ask at" >&2; exit 1; }
    "$bin/llvm-symbolizer" --obj="$so" --no-demangle --inlines --addresses --functions=linkage \
      <"$so.addresses.tmp" >"$so.raw.tmp"
    {
      printf "# llvm-symbolizer of the Android NDK %s (%s) on %s\n" "$ndk" "$version" "${so##*/}"
      awk -f "$2/../llvm-symbolizer-answers.awk" "$so.raw.tmp"
    } >"$so.llvm-symbolizer.tmp"
    mv "$so.addresses.tmp" "$so.addresses"
    mv "$so.llvm-symbolizer.tmp" "$so.llvm-symbolizer.txt"
    echo "recorded $so.llvm-symbolizer.txt: $(wc -l <"$so.addresses") addresses"
  ' _ {} "$here"
