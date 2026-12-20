#!/bin/sh
# Builds, on a Mac with Xcode, a thin arm64 macOS executable from main.swift, optimized and with DWARF, and its dSYM;
# ../../SwiftShapes.dSYM is its DWARF file. Then record-llvm-symbolizer.sh (Linux) and record-atos.sh (a Mac) record it.
#   src/swift-shapes/build.sh <out dir>
set -eu
# refused when unset: swiftc would then write the macros' expansions to a folder no map below names
tmp=${TMPDIR:?the folder swiftc writes macro expansions to, which the DWARF would name: export TMPDIR=\$(getconf DARWIN_USER_TEMP_DIR)}
tmp=${tmp%/}
out=${1:?usage: build.sh <out dir>}
mkdir -p "$out"
# the caller's folder, before the cd below; absolute, as the compiler writes it into the DWARF
out=$(cd "$out" && pwd -P)
cd "$(dirname "$0")"
# compiled to an object file in the out dir, then linked: dsymutil reads the DWARF from the object file, which a
# one-step swiftc writes to a temporary directory and deletes. The macros' expansions are files of $TMPDIR, mapped too.
swiftc -target arm64-apple-macos14 -O -g -Xfrontend -no-clang-module-breadcrumbs -debug-prefix-map "$PWD"=/build/swift-shapes \
  -debug-prefix-map "$out"=/build/out -debug-prefix-map "$tmp"=/build/tmp \
  -module-name SwiftShapes -parse-as-library -c main.swift -o "$out/SwiftShapes.o"
swiftc -target arm64-apple-macos14 "$out/SwiftShapes.o" -o "$out/SwiftShapes"
dsymutil "$out/SwiftShapes" -o "$out/SwiftShapes.dSYM"
dwarfdump --uuid "$out/SwiftShapes.dSYM"
