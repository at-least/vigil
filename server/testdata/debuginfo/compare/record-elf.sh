#!/bin/sh
# Records, for every library build-elf.sh built under <corpus dir>, the addresses DebugInfo is compared at and what
# the NDK that built the library answers there: <lib>.addresses (each function symbol's first, middle and last
# instruction, from the symbol table, so no reader's DWARF chooses them) and <lib>.llvm-symbolizer.txt, written as
# ../record-llvm-symbolizer.sh writes its answers. Then compare.sh. Run on Linux:
#   server/testdata/debuginfo/compare/record-elf.sh <corpus dir>
set -eu
out=$(cd "${1:?usage: record-elf.sh <corpus dir>}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
list=$(mktemp)
trap 'rm -f "$list"' EXIT
# a file and no pipe, so a folder find cannot read ends the script
find "$out" -name '*.so' -path '*/ndk*' >"$list"
[ -s "$list" ] || { echo "no library under $out/ndk*: run $here/build-elf.sh $out first" >&2; exit 1; }
# shellcheck disable=SC2016 # the inner shell expands them
sort "$list" |
  xargs -P "$(nproc)" -I{} sh -c '
    set -eu
    so=$1
    [ -s "$so.llvm-symbolizer.txt" ] && { echo "kept $so.llvm-symbolizer.txt, recorded before; to record it again: rm $so.llvm-symbolizer.txt"; exit 0; }
    ndk=$(echo "$so" | sed "s|.*/ndk\([^/]*\)/.*|\1|")
    bin=${ANDROID_HOME:?the Android SDK}/ndk/$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin
    case $so in */arm64-v8a/*) align=4 ;; *) align=1 ;; esac
    # decimal, so any awk reads the values and sizes; on x86_64 any byte is an address
    "$bin/llvm-nm" --defined-only -S -t d "$so" >"$so.symbols.tmp"
    awk -v align="$align" "NF == 4 && \$3 ~ /^[tTwW]\$/ && \$2 + 0 > 0 {
      start = \$1 + 0; size = \$2 + 0
      print start; mid = start + int(size / 2); print mid - mid % align
      last = start + size - 1; print last - last % align
    }" "$so.symbols.tmp" | sort -nu | awk "{ printf \"0x%x\n\", \$1 }" >"$so.addresses"
    rm "$so.symbols.tmp"
    [ -s "$so.addresses" ] || { echo "$so: llvm-nm lists no function symbol with a size, so there is no address to ask at" >&2; exit 1; }
    "$bin/llvm-symbolizer" --obj="$so" --no-demangle --inlines --addresses --functions=linkage \
      <"$so.addresses" >"$so.raw.tmp"
    {
      printf "# llvm-symbolizer of the Android NDK %s (%s) on %s\n" "$ndk" \
        "$("$bin/llvm-symbolizer" --version | sed -n "s/.*LLVM version //p")" "${so##*/}"
      awk "BEGIN { RS = \"\"; FS = \"\n\" } {
        printf \"%s\", \$1
        for (i = 2; i < NF; i += 2) { sub(/:[0-9]+\$/, \"\", \$(i + 1)); printf \"\n\t%s\t%s\", \$i, \$(i + 1) }
        printf \"\n\"
      }" "$so.raw.tmp"
    } >"$so.llvm-symbolizer.tmp"
    rm "$so.raw.tmp"
    mv "$so.llvm-symbolizer.tmp" "$so.llvm-symbolizer.txt"
    echo "recorded $so.llvm-symbolizer.txt: $(wc -l <"$so.addresses") addresses"
  ' _ {}
