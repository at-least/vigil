#!/usr/bin/env bash
# Records what the Android NDK's llvm-symbolizer answers for every address of
# the fixtures' code (.text, __text), with the raw (mangled) names:
# llvm-symbolizer/<fixture>[.<arch>].txt, one address a line, then one
# "function<TAB>file:line" a function, the innermost first.
# lookupAnswersAsLLVMSymbolizerDoes compares DebugInfo with them. Run it again
# when a fixture is rebuilt. Each file is replaced once it is whole: where a step
# fails, it stays as it was.
set -euo pipefail
cd "$(dirname "$0")"
ndk=29.0.14206865
bin=${ANDROID_HOME:?the Android SDK}/ndk/$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin
# one that is missing or fails leaves no version, which is refused below, with all it printed
if said=$("$bin/llvm-symbolizer" --version 2>&1); then
  version=$(sed -n 's/.*LLVM version //p' <<<"$said")
else
  version=
fi
[ -n "$version" ] ||
  { echo "record-llvm-symbolizer.sh: no version read from $bin/llvm-symbolizer --version, which printed '$said': sdkmanager --install \"ndk;$ndk\"" >&2; exit 1; }
mkdir -p llvm-symbolizer
trap 'rm -f llvm-symbolizer/*.tmp' EXIT
record() {
  file=$1 arch=$2 step=$3
  out=llvm-symbolizer/$file${arch:+.$arch}.txt
  printf '# llvm-symbolizer of the Android NDK %s (%s) on %s%s\n' "$ndk" "$version" "$file" "${arch:+, $arch}" >"$out.tmp"
  # POSIX sh's arithmetic reads the hexadecimal sizes and addresses, so any awk does
  "$bin/llvm-objdump" ${arch:+--arch="$arch"} -h "$file" |
    while read -r _ name size address _; do
      case $name in .text | __text) ;; *) continue ;; esac
      a=$((0x$address)) end=$((0x$address + 0x$size))
      while [ "$a" -lt "$end" ]; do printf '0x%x\n' "$a"; a=$((a + step)); done
    done |
    "$bin/llvm-symbolizer" --obj="$file" ${arch:+--default-arch="$arch"} --no-demangle --inlines --addresses --functions=linkage |
    awk -f llvm-symbolizer-answers.awk >>"$out.tmp"
  addresses=$(grep -c '^0x' "$out.tmp") ||
    { echo "record-llvm-symbolizer.sh: $file has no address in .text or __text${arch:+ of $arch}, so $out is not written: build the fixture again, by its script under src/" >&2; exit 1; }
  mv "$out.tmp" "$out"
  echo "wrote $out: $addresses addresses"
}
record libnames.so "" 4
record libnames-zlib.so "" 4
record libnames-zstd.so "" 4
record libnames-thumb.so "" 2
record libandroidx.graphics.path.so "" 2
record relocated-arm64.o "" 4
record relocated-arm.o "" 2
record relocated-x86.o "" 1
record relocated-x86_64.o "" 1
record libshapes-dwarf4.so "" 4
record libshapes-dwarf5.so "" 4
record names.dSYM arm64 4
record names.dSYM x86_64 1
record SwiftApp.dSYM "" 4
record SwiftAppNoDebug "" 4
record SwiftShapes.dSYM "" 4
