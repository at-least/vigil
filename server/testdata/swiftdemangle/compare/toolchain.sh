# shellcheck shell=sh disable=SC2034 # the sourcing script reads both
# Sourced by the scripts beside it: $version is the Swift on PATH, $toolchain its usr directory as swiftly installs it.
# one that is missing or fails leaves no version, which is refused below, with all it printed
if said=$(swift --version 2>&1); then
  version=$(printf '%s\n' "$said" | sed -n 's/.*Swift version \([0-9.]*\).*/\1/p' | sed -n 1p)
else
  version=
fi
[ -n "$version" ] || {
  echo "toolchain.sh: no version read from \`swift --version\` ($(command -v swift || echo "no swift on PATH"))," \
    "which printed '$said': put swiftly's swift first on PATH (. ~/.local/share/swiftly/env.sh)" >&2
  exit 1
}
toolchain=$HOME/.local/share/swiftly/toolchains/$version/usr
[ -x "$toolchain/bin/swift-demangle" ] || {
  echo "toolchain.sh: no swift-demangle at $toolchain/bin: the swift on PATH ($(command -v swift || echo none)) says" \
    "version '$version', which swiftly has not installed there: swiftly install $version" >&2
  exit 1
}
