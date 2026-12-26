# llvm-symbolizer's --addresses --inlines output as the recorded answers hold it, for record-llvm-symbolizer.sh and
# compare/record-elf.sh: the address a line, then a "function<TAB>file:line" a function, the innermost first;
# an address that llvm-symbolizer knows nothing of ("??" at "??:0") has no function under it.
BEGIN { RS = ""; FS = "\n" }
{
  printf "%s", $1
  # the column after the line is dropped
  for (i = 2; i < NF; i += 2) {
    sub(/:[0-9]+$/, "", $(i + 1))
    if ($i != "??" || $(i + 1) != "??:0") printf "\n\t%s\t%s", $i, $(i + 1)
  }
  printf "\n"
}
