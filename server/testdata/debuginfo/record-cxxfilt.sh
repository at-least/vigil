#!/usr/bin/env bash
# Records what GNU binutils' c++filt (addr2line -C's demangler) answers for
# every name llvm-symbolizer found in the C and C++ fixtures: c++filt.txt, a
# name, an arrow and the answer a line. namesDemangleAsCxxfiltDoes
# compares DebugInfo's names with them. Run it after record-llvm-symbolizer.sh.
# The file is replaced once it is whole: where a step fails, it stays as it was.
set -euo pipefail
cd "$(dirname "$0")"
trap 'rm -f c++filt.txt.tmp' EXIT
version=$(c++filt --version | sed -n 1p)
printf '# %s: a name, an arrow and the answer a line\n' "$version" >c++filt.txt.tmp
cat llvm-symbolizer/libnames.so.txt llvm-symbolizer/names.dSYM.*.txt |
  awk -F '\t' '/^\t/ { print $2 }' | sort -u | while IFS= read -r name; do
  answer=$(c++filt -- "$name")
  printf '%s ---> %s\n' "$name" "$answer"
done >>c++filt.txt.tmp
names=$(grep -c ' ---> ' c++filt.txt.tmp) ||
  { echo "record-cxxfilt.sh: no name in $PWD/llvm-symbolizer: run record-llvm-symbolizer.sh first" >&2; exit 1; }
mv c++filt.txt.tmp c++filt.txt
echo "wrote c++filt.txt: $names names"
