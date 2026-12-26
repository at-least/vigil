# shellcheck shell=sh disable=SC2034 # the sourcing script reads both
# Sourced by the scripts beside it: $version is the Swift on PATH, $toolchain its usr directory as swiftly installs it.
# a swift that is missing or fails leaves no version, which is refused below in a script of pipefail too
version=$(swift --version 2>&1 | sed -n 's/.*Swift version \([0-9.]*\).*/\1/p' | sed -n 1p) || version=
[ -n "$version" ] || {
  echo "toolchain.sh: no version read from \`swift --version\` ($(command -v swift || echo "no swift on PATH")): put" \
    "swiftly's swift first on PATH (. ~/.local/share/swiftly/env.sh)" >&2
  exit 1
}
toolchain=$HOME/.local/share/swiftly/toolchains/$version/usr
[ -x "$toolchain/bin/swift-demangle" ] || {
  echo "toolchain.sh: no swift-demangle at $toolchain/bin: the swift on PATH ($(command -v swift || echo none)) says" \
    "version '$version', which swiftly has not installed there: swiftly install $version" >&2
  exit 1
}
