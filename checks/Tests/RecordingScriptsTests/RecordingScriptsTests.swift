#if os(Linux)
  import Foundation
  import ProcessRunner
  import TestFolder
  import Testing

  /// A script of a testdata folder that writes recordings, run on a copy with stand-ins for the tools it asks: whole at first, and
  /// then with one of them failing.
  struct Recording: Sendable, CustomTestStringConvertible {
    /// The folder that is copied, of server/testdata where `of` names no other, and the script in it.
    var of = "server/testdata"
    var folder: String
    var script: String
    /// What the script is given, `corpus` a folder beside the copy.
    var arguments: [String] = []
    /// Makes the tools in `bin`, first on the PATH, and what the script reads. It runs where the copy, `bin` and `corpus` are.
    /// What else is on the PATH is `machinesTools`.
    var makes: String
    /// Has one step of the script fail.
    var breaks: String
    /// The recordings, from where `makes` runs.
    var writes: [String]
    /// What the script says of what it wrote, and what it says where that step failed, in part.
    var says: String
    var refuses = "made to fail"
    var testDescription: String { "\(folder)/\(script): \(breaks)" }
  }

  /// The tools of the machine's own that the scripts and the stand-ins find on the PATH, and no other: one that a case makes a
  /// stand-in for in `makes` is not among them, so that the script finds none where the case takes the stand-in away.
  private let machinesTools = """
    awk basename bash cat cp cut dirname find grep ln mkdir mktemp mv nproc paste perl python3 rm sed sort split tail timeout tr \
    uniq wc xargs
    """

  private let nameList = "printf '# a comment\\n$s1aD\\n$s1bD\\n' >"
  /// An `xcrun` and a perl that find and run the stand-in.
  private let macsSwiftDemangle = """
    cat >bin/xcrun <<'END'
    #!/bin/sh
    [ "$1" = -f ] && { command -v "$2"; exit; }
    echo 'Apple Swift version 9.9 (made up)'
    END
    printf '#!/bin/sh\\nfor name do :; done\\necho "answer of $name"\\n' >bin/swift-demangle
    chmod +x bin/*
    \(nameList)swiftdemangle/names.txt
    """
  /// The toolchain as swiftly installs it, of one library and a swift-demangle that has a tree for each name.
  private let toolchain = """
    usr=home/.local/share/swiftly/toolchains/9.9/usr
    mkdir -p $usr/bin $usr/lib/swift/linux corpus
    printf '#!/bin/sh\\necho "Swift version 9.9 (made up)"\\n' >bin/swift
    echo library >$usr/lib/swift/linux/libone.so
    printf '#!/bin/sh\\necho "0 T \\$s1bD"\\necho "1 T \\$s1aD"\\necho "2 T main"\\n' >bin/llvm-nm
    cat >$usr/bin/swift-demangle <<'END'
    #!/bin/sh
    mode=$1
    shift 2
    [ "$mode" != --tree-only ] || { for name do printf 'Demangling for %s\\nkind=Global\\n' "$name"; done; exit; }
    shift
    for name do echo "answer of $name"; done
    END
    chmod +x bin/* $usr/bin/*
    \(nameList)corpus/names.txt
    """
  /// An NDK whose llvm-symbolizer answers each address with one function, and whose other tools list one of each.
  private let ndk = """
    for version in 29.0.14206865 made; do
      tools=sdk/ndk/$version/toolchains/llvm/prebuilt/linux-x86_64/bin
      mkdir -p $tools
      cat >$tools/llvm-symbolizer <<'END'
    #!/bin/sh
    [ "$1" != --version ] || { echo 'LLVM version 9.9'; exit; }
    while read -r address; do printf '%s\\nf\\n/a.c:1:1\\n\\n' "$address"; done
    END
      printf '#!/bin/sh\\necho "0 .text 8 10 TEXT"\\necho "1 __text 8 10 TEXT"\\n' >$tools/llvm-objdump
      printf '#!/bin/sh\\necho "16 8 T f"\\n' >$tools/llvm-nm
      chmod +x $tools/*
    done
    mkdir -p corpus/ndkmade/arm64-v8a
    echo library >corpus/ndkmade/arm64-v8a/libone.so
    """

  /// The cmdline-tools' retrace, which answers each case with nothing.
  private let retrace = """
    mkdir -p sdk/cmdline-tools/latest/bin
    printf '#!/bin/sh\\necho "Retrace 9.9 (made up)"\\n' >sdk/cmdline-tools/latest/bin/retrace
    chmod +x sdk/cmdline-tools/latest/bin/retrace
    """

  private let recordings = [
    Recording(
      folder: "swiftdemangle", script: "record-swift-demangle.sh", makes: macsSwiftDemangle,
      breaks: "rm swiftdemangle/names.txt",
      writes: ["simplified", "no-sugar"].map { "swiftdemangle/swift-demangle/\($0).txt" },
      says: "wrote swift-demangle/no-sugar.txt: 2 names, 0 without an answer",
      refuses: "no name read from "),
    Recording(
      folder: "swiftdemangle", script: "record-swift-demangle.sh", makes: macsSwiftDemangle,
      breaks: "printf '#!/bin/sh\\nexit 1\\n' >bin/swift-demangle",
      writes: ["simplified", "no-sugar"].map { "swiftdemangle/swift-demangle/\($0).txt" },
      says: "wrote swift-demangle/simplified.txt: 2 names", refuses: "answered none of the names"),
    Recording(
      folder: "swiftdemangle", script: "record-swift-demangle.sh", makes: macsSwiftDemangle,
      breaks: "sed -i 's/^echo .Apple.*/echo made to fail >\\&2; exit 1/' bin/xcrun",
      writes: ["simplified", "no-sugar"].map { "swiftdemangle/swift-demangle/\($0).txt" },
      says: "wrote swift-demangle/simplified.txt: 2 names",
      refuses: "which printed 'made to fail': mend what it says"),
    Recording(
      folder: "swiftdemangle", script: "compare/collect.sh", arguments: ["corpus"],
      makes: toolchain,
      breaks: "printf '#!/bin/sh\\necho 0 T main\\n' >bin/llvm-nm", writes: ["corpus/names.txt"],
      says: "wrote corpus/names.txt: 2 names", refuses: "lists no Swift symbol in any file of "),
    Recording(
      folder: "swiftdemangle", script: "compare/collect.sh", arguments: ["corpus"],
      makes: toolchain,
      breaks: "rm bin/llvm-nm", writes: ["corpus/names.txt"],
      says: "wrote corpus/names.txt: 2 names",
      refuses: #"and there: sdkmanager --install "ndk;29.0.14206865""#),
    Recording(
      folder: "swiftdemangle", script: "compare/collect.sh", arguments: ["corpus"],
      makes: toolchain,
      breaks: "printf '#!/bin/sh\\necho made to fail >&2\\nexit 1\\n' >bin/swift",
      writes: ["corpus/names.txt"], says: "wrote corpus/names.txt: 2 names",
      refuses: "which printed 'made to fail': put swiftly's swift first on PATH"),
    Recording(
      folder: "swiftdemangle", script: "compare/record.sh", arguments: ["corpus"], makes: toolchain,
      breaks:
        "printf '#!/bin/sh\\nexit 1\\n' >home/.local/share/swiftly/toolchains/9.9/usr/bin/swift-demangle",
      writes: ["corpus/simplified.txt", "corpus/no-sugar.txt"],
      says: "corpus/no-sugar.txt: 2 names, 0 without an answer",
      refuses: "answered none of the names"),
    Recording(
      folder: "swiftdemangle", script: "compare/sample.sh", arguments: ["corpus", "1"],
      makes: toolchain,
      // the program of the inner shell alone reads the trees
      breaks: """
        printf '#!/bin/sh\\ncase "$*" in *Demangling*) echo "awk: made to fail" >&2; exit 2 ;; esac\\nexec /usr/bin/awk "$@"\\n' >bin/awk
        chmod +x bin/awk
        """,
      writes: ["corpus/kinds.txt"], says: "kinds.txt: 1 kinds, and printed 2 names",
      refuses: "awk: made to fail"),
    Recording(
      folder: "debuginfo", script: "compare/record-elf.sh", arguments: ["corpus"], makes: ndk,
      breaks: """
        rm corpus/ndkmade/arm64-v8a/libone.so.llvm-symbolizer.txt
        sed -i "s/echo 'LLVM version 9.9'; exit;/echo made to fail >\\&2; exit 1;/" sdk/ndk/made/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-symbolizer
        """,
      writes: ["addresses", "llvm-symbolizer.txt"].map {
        "corpus/ndkmade/arm64-v8a/libone.so.\($0)"
      },
      says: "libone.so.llvm-symbolizer.txt: 2 addresses",
      refuses: #"which printed 'made to fail': sdkmanager --install "ndk;made""#),
    Recording(
      folder: "debuginfo", script: "compare/record-elf.sh", arguments: ["corpus"], makes: ndk,
      breaks: """
        rm corpus/ndkmade/arm64-v8a/libone.so.llvm-symbolizer.txt
        rm sdk/ndk/made/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-symbolizer
        """,
      writes: ["addresses", "llvm-symbolizer.txt"].map {
        "corpus/ndkmade/arm64-v8a/libone.so.\($0)"
      },
      says: "libone.so.llvm-symbolizer.txt: 2 addresses",
      refuses: #"No such file or directory': sdkmanager --install "ndk;made""#),
    Recording(
      folder: "debuginfo", script: "record-llvm-symbolizer.sh", makes: ndk,
      breaks:
        "printf '#!/bin/sh\\necho made to fail >&2\\nexit 1\\n' >sdk/ndk/29.0.14206865/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-objdump",
      writes: ["debuginfo/llvm-symbolizer/libnames.so.txt"],
      says: "wrote llvm-symbolizer/libnames.so.txt: 4 addresses"),
    Recording(
      folder: "debuginfo", script: "record-llvm-symbolizer.sh", makes: ndk,
      breaks: """
        sed -i "s/echo 'LLVM version 9.9'; exit;/echo made to fail >\\&2; exit 1;/" sdk/ndk/29.0.14206865/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-symbolizer
        """,
      writes: ["debuginfo/llvm-symbolizer/libnames.so.txt"],
      says: "wrote llvm-symbolizer/libnames.so.txt: 4 addresses",
      refuses: #"which printed 'made to fail': sdkmanager --install "ndk;29.0.14206865""#),
    Recording(
      folder: "debuginfo", script: "record-llvm-symbolizer.sh", makes: ndk,
      breaks: """
        rm sdk/ndk/29.0.14206865/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-symbolizer
        """,
      writes: ["debuginfo/llvm-symbolizer/libnames.so.txt"],
      says: "wrote llvm-symbolizer/libnames.so.txt: 4 addresses",
      refuses: #"No such file or directory': sdkmanager --install "ndk;29.0.14206865""#),
    Recording(
      folder: "debuginfo", script: "record-cxxfilt.sh",
      makes: "printf '#!/bin/sh\\necho \"answer of $*\"\\n' >bin/c++filt; chmod +x bin/c++filt",
      breaks: "sed -i '2i [ \"$1\" != -- ] || { echo made to fail >&2; exit 1; }' bin/c++filt",
      writes: ["debuginfo/c++filt.txt"],
      says: "wrote c++filt.txt: "),
    Recording(
      folder: "debuginfo", script: "record-cxxfilt.sh",
      makes: "printf '#!/bin/sh\\necho \"answer of $*\"\\n' >bin/c++filt; chmod +x bin/c++filt",
      breaks: "sed -i '2i [ \"$1\" != --version ] || { echo made to fail; exit 1; }' bin/c++filt",
      writes: ["debuginfo/c++filt.txt"],
      says: "wrote c++filt.txt: ",
      refuses:
        "which printed on stdout 'made to fail', with its errors above: apt-get install binutils"),
    Recording(
      folder: "debuginfo", script: "record-atos.sh",
      makes: """
        printf '#!/bin/sh\\necho "Xcode 9.9"\\n' >bin/xcodebuild
        printf '#!/bin/sh\\nfor file do :; done\\nsed "s/.*/f (in a) (a.c:1)\\\\n/" "$file"\\n' >bin/atos
        chmod +x bin/*
        """,
      breaks: "echo 'echo made to fail >&2; exit 1' >>bin/atos",
      writes: ["debuginfo/atos/names.dSYM.arm64.txt"],
      says: "wrote atos/names.dSYM.arm64.txt: "),
    Recording(
      folder: "debuginfo", script: "record-atos.sh",
      makes: """
        printf '#!/bin/sh\\necho "Xcode 9.9"\\n' >bin/xcodebuild
        printf '#!/bin/sh\\nfor file do :; done\\nsed "s/.*/f (in a) (a.c:1)\\\\n/" "$file"\\n' >bin/atos
        chmod +x bin/*
        """,
      breaks: "printf '#!/bin/sh\\necho made to fail\\nexit 1\\n' >bin/xcodebuild",
      writes: ["debuginfo/atos/names.dSYM.arm64.txt"],
      says: "wrote atos/names.dSYM.arm64.txt: ",
      refuses: "which printed on stdout 'made to fail', with its errors above: sudo xcode-select -s"
    ),
    Recording(
      folder: "retrace", script: "record-retrace.sh",
      makes: retrace,
      breaks: "echo '[ \"$1\" = --version ]' >>sdk/cmdline-tools/latest/bin/retrace",
      writes: ["retrace/retrace-version.txt", "retrace/cases"],
      says: "retraced.txt by Retrace 9.9: ", refuses: "retrace refused every case"),
    Recording(
      folder: "retrace", script: "record-retrace.sh",
      makes: retrace,
      breaks: """
        sed -i '2i [ "$1" != --version ] || { echo made to fail; exit 1; }' sdk/cmdline-tools/latest/bin/retrace
        """,
      writes: ["retrace/retrace-version.txt", "retrace/cases"],
      says: "retraced.txt by Retrace 9.9: ",
      refuses:
        #"which printed on stdout 'made to fail', with its errors above: sdkmanager --install "cmdline-tools;latest""#
    ),
    Recording(
      folder: "retrace", script: "record-retrace.sh",
      makes: retrace,
      breaks: "rm sdk/cmdline-tools/latest/bin/retrace",
      writes: ["retrace/retrace-version.txt", "retrace/cases"],
      says: "retraced.txt by Retrace 9.9: ",
      refuses: #"with its errors above: sdkmanager --install "cmdline-tools;latest""#),
    Recording(
      of: "sdk", folder: "testdata", script: "record-cuts.sh",
      // it computes the same each time
      makes: "echo former >>testdata/cuts.json",
      // the script's program fails as it makes what it writes
      breaks: """
        printf '#!/bin/sh\\nsed "s/cut(text, limit)} for/made_to_fail} for/" | /usr/bin/python3 "$@"\\n' >bin/python3
        chmod +x bin/python3
        """,
      writes: ["testdata/cuts.json"], says: "cuts.json: ", refuses: "made_to_fail"),
  ]

  /// Where a step of it fails, a script ends with an error and leaves what was recorded before, and nothing beside it. The
  /// machine has a tool of its own by the name of each stand-in in `bin`, as some machines do, and the script does not find it.
  @Test(arguments: recordings)
  func aRecordingIsReplacedWholeOrNotAtAll(_ recording: Recording) throws {
    let checkout = URL(filePath: #filePath).deletingLastPathComponent()
      .appending(path: "../../..").standardizedFileURL
    try withFolder { folder in
      func shell(_ script: String) throws -> String {
        try answer(["bash", "-euc", script, "bash", checkout.path], in: folder.path)
      }
      _ = try shell(
        "mkdir bin home; cp -r \"$1/\(recording.of)/\(recording.folder)\" .\n"
          // the script of one folder reads which NDK the tools are of in the other's
          + "[ -e debuginfo ] || { mkdir debuginfo; cp \"$1/server/testdata/debuginfo/record-llvm-symbolizer.sh\" debuginfo; }\n"
          + recording.makes)
      _ = try shell(
        """
        mkdir machine tools
        for tool in bin/*; do
          [ -e "$tool" ] || continue
          printf '#!/bin/sh\\necho "${0##*/} of the machine ran" >&2\\nexit 1\\n' >"machine/${tool##*/}"
        done
        chmod -R +x machine
        PATH=$PWD/machine:/usr/bin:/bin
        for tool in \(machinesTools); do
          path=$(type -P "$tool") || { echo "no $tool in $PATH: install it, as the recording scripts run it" >&2; exit 1; }
          ln -s "$path" tools
        done
        """)
      let environment = ProgramEnvironment.only([
        "PATH": "\(folder.path)/bin:\(folder.path)/tools", "HOME": "\(folder.path)/home",
        "ANDROID_HOME": "\(folder.path)/sdk",
      ])
      let words = ["\(recording.folder)/\(recording.script)"] + recording.arguments
      let before = try recorded(ifAny: recording, in: folder)
      let first = try attemptInOneLog(words, in: folder.path, environment: environment)
      try #require(first.end == .exited(0), "\(first.log)")
      #expect(first.log.contains(recording.says), "\(first.log)")
      #expect(try recorded(ifAny: recording, in: folder) != before)

      // another recording than the script would write, so that one written again is seen
      _ = try shell(
        "for file in $(find \(recording.writes.joined(separator: " ")) -type f); do echo former >>$file; done\n"
          + recording.breaks)
      let former = try recorded(ifAny: recording, in: folder)
      let files = try shell("find . -type f | sort")
      let second = try attemptInOneLog(words, in: folder.path, environment: environment)
      #expect(second.end != .exited(0), "\(second.log)")
      #expect(second.log.contains(recording.refuses), "\(second.log)")
      #expect(try recorded(ifAny: recording, in: folder) == former)
      #expect(try shell("find . -type f | sort") == files)
    }
  }

  /// What the recordings of `recording` hold, those that are there.
  private func recorded(ifAny recording: Recording, in folder: URL) throws -> String {
    try answer(
      [
        "bash", "-c",
        #"for path do [ ! -e "$path" ] || find "$path" -type f; done | sort | xargs -r cat"#,
        "bash",
      ] + recording.writes, in: folder.path)
  }
#endif
