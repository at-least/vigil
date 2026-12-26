import Testing

@testable import GateChecks

// A mark of whose decision a sentence is and the other name of a symbol file are written in pieces here, so this file
// holds neither.
private let who = "own" + "er"
private let otherName = "deb" + "ug fi" + "le"

@Test func aMarkOfWhoseDecisionASentenceIsIsRefused() {
  let marked = [
    "the rule (\(who) 2026-01-02) stays", "plain words", "*\(who)*: keep it", "(\(who))",
    "(\(who), 2026)", "(\(who)'s choice)", "the \(who)'s decision", "kept (us" + "er 2026-11-28)",
    "the \(who) of a row, and a user (2026)",
  ].joined(separator: "\n")
  let files = [
    RepositoryFile(path: "docs/a.md", text: marked),
    RepositoryFile(path: "b.swift", text: "// (\(who.uppercased()))"),
    RepositoryFile(path: "notYetAdded.md", text: "(\(who))", isCommitted: false),
    RepositoryFile(path: "THIRD_PARTY_NOTICES.md", text: "(\(who))"),
    RepositoryFile(path: "x/testdata/recorded.md", text: "(\(who))"),
    RepositoryFile(path: "data.txt", text: "(\(who))"),
    RepositoryFile(path: "deploy/unit.service", text: "# (\(who))"),
  ]
  let findings = ownerMarks(files)
  #expect(
    findings.map(\.place) == [
      "docs/a.md:1", "docs/a.md:3", "docs/a.md:4", "docs/a.md:5", "docs/a.md:6", "docs/a.md:7",
      "docs/a.md:8", "b.swift:1", "deploy/unit.service:1",
    ])
  #expect(
    findings.first?.message
      == "holds \"(\(who) 2026\", a mark of whose decision a sentence is: remove the mark and keep the sentence's "
      + "reason, since a test named for the behavior holds it")
}

@Test func theCheckOfMarksReadsCommittedTextOrSaysItReadNone() {
  let unread = [RepositoryFile(path: "a.md", text: "words", isCommitted: false)]
  #expect(ownerMarks(unread).map(\.place) == ["git ls-files"])
}

/// A hundred files the check of a symbol file's name reads.
private func repositoryWithOneName() -> [RepositoryFile] {
  (0..<100).map { RepositoryFile(path: "filler/\($0).md", text: "a symbol file\n") }
}

@Test func theOtherNameOfASymbolFileIsRefused() {
  let said = [
    "upload the \(otherName) first", "func upload" + "Deb" + "ugFi" + "les() {}",
    "a debug id stays",
    "// the app's deb" + "ug", "// fi" + "le is uploaded", "DEB" + "UG_FI" + "LE=1",
    "debugging a profile",
  ].joined(separator: "\n")
  let files =
    repositoryWithOneName() + [
      RepositoryFile(path: "sdk/a.kt", text: said),
      RepositoryFile(path: "notYetAdded.yml", text: "# \(otherName)", isCommitted: false),
      RepositoryFile(path: "x/testdata/recorded.md", text: otherName),
      RepositoryFile(path: "THIRD_PARTY_NOTICES.md", text: otherName),
      RepositoryFile(path: "symbols.bin", text: otherName),
    ]
  let findings = otherSymbolFileNames(files)
  #expect(
    findings.map(\.place) == [
      "sdk/a.kt:1", "sdk/a.kt:2", "sdk/a.kt:4", "sdk/a.kt:6", "notYetAdded.yml:1",
    ]
  )
  #expect(
    findings.first?.message
      == "says \"\(otherName)\": say symbol file, as the setup, the help and the upload route do, since one "
      + "thing has one name")
  #expect(
    findings.dropFirst(2).first?.message.hasPrefix("says \"deb" + "ug\n// fi" + "le\"") == true)
}

@Test func theOtherNameOfASymbolFileOverADocCommentsLinesIsRefused() {
  let said = "/// the app's deb" + "ug\n/// fi" + "les are uploaded"
  let files = repositoryWithOneName() + [RepositoryFile(path: "sdk/A.swift", text: said)]
  #expect(otherSymbolFileNames(files).map(\.place) == ["sdk/A.swift:1"])
}

@Test func theCheckOfASymbolFilesNameSaysItReadsTooLittle() {
  #expect(otherSymbolFileNames(repositoryWithOneName()) == [])
  #expect(
    otherSymbolFileNames(Array(repositoryWithOneName().dropFirst())).map(\.place) == [
      "git ls-files"
    ])
}

// each in two parts, as this file is read by the check too
private let header = "Authorization: " + "Bearer"
private let tokenIs = "VIGIL_TOKEN" + "="

@Test(arguments: [
  ("a.sh", "curl -H \"\(header) $TOKEN\""),
  ("a.md", "-H \\\n  '\(header) <key>'"),
  ("a.sh", "curl --header=\"\(header) $TOKEN\""),
  ("a.sh", "curl -sSH '\(header.lowercased()) <key>'"),
  ("a.sh", "curl -H \(header.replacing(" ", with: "\\ "))\\ $TOKEN"),
  ("a.swift", "words += [\"-H\", \"\(header) \\(key)\"]"),
  ("a.sh", "auth=(-H \"\(header) $TOKEN\")"),
  ("a.sh", "curl -H $'\(header) <key>'"),
  // kept to be a word
  ("a.sh", "auth=\"\(header) $TOKEN\""),
  ("a.swift", "let auth = \"\(header) \\(key)\""),
  ("a.swift", "words + [\"\(header) \\(key)\"]"),
  ("a.sh", "curl --oauth2" + "-bearer \"$TOKEN\""),
  // set by the words of another program
  ("a.sh", "env \(tokenIs)\"$TOKEN\" vigil status"),
  ("a.sh", "ssh box \\\n  \"\(tokenIs)$TOKEN vigil status\""),
  ("a.sh", "docker run -e VIGIL_KEY" + "=\"$KEY\" vigil"),
  ("a.sh", "docker exec box sh -c \"\(tokenIs)$(cat token) vigil status\""),
  ("a.swift", "[\"sh\", \"-c\", \"\(tokenIs)\\(token) vigil status\"]"),
  ("a.md", "ssh box '\(tokenIs)<token> vigil status'"),
  ("a.sh", "bash -eu -c \"\(tokenIs)$T vigil status\""),
  ("a.sh", "zsh -c \"\(tokenIs)$T vigil status\""),
  ("a.sh", "ssh box \"cd / && \(tokenIs)$T vigil status\""),
  // the outer quotes are the ones that this shell reads
  ("a.sh", "ssh box \"sh -c '\(tokenIs)$TOKEN vigil status'\""),
  ("a.sh", "echo \"it's up\"; ssh box \"\(tokenIs)$T vigil status\""),
  // the shell at the other end puts it in env's words
  ("a.sh", "ssh box 'env \(tokenIs)$(cat token) vigil status'"),
  ("a.sh", "ssh box \"env \(tokenIs)\\$(cat token) vigil status\""),
  // an option with a word of its own, and a long one
  ("a.sh", "bash -euo pipefail -c \"\(tokenIs)$T vigil status\""),
  ("a.sh", "bash --norc -c \"\(tokenIs)$T vigil status\""),
  ("a.sh", "headers=(\"\(header) $T\")"),
  // the command goes on after what it is given as a file, as its input, or for its standard error
  ("a.sh", "docker run --env-file <(cat a) -e \(tokenIs)$T v"),
  ("a.sh", "docker run -i <<<\"$input\" -e \(tokenIs)$T v"),
  ("a.sh", "docker run 2>&1 -e \(tokenIs)$T v"),
  ("a.sh", "docker run &>log -e \(tokenIs)$T v"),
  ("a.sh", "docker run <&3 -e \(tokenIs)$T v"),
  ("a.swift", "run(\"docker\", &output, [\"-e\", \"\(tokenIs)\\(t)\"])"),
  ("a.sh", "docker-compose run -e \(tokenIs)$T v"),
  // a shell reads bytes: a mark after a quote or a sign, or a letter that joins it before one, leaves it what it is
  ("a.sh", "ssh box \"\u{301}; \(tokenIs)$T vigil status\""),
  ("a.sh", "ssh box \u{D4E}\"; \(tokenIs)$T vigil status\""),
  ("a.sh", "ssh box \"sh -c \\\"\u{301}; \(tokenIs)\\$T vigil status\\\"\""),
])
func aKeyInAProgramsWordsIsRefused(_ path: String, _ text: String) {
  let found = keysInWords(quietFiles + [RepositoryFile(path: path, text: "one line\n\(text)\n")])
  #expect(found.map(\.place) == ["\(path):\(text.contains("\\\n") ? 3 : 2)"], "\(text)")
  #expect(found.allSatisfy { $0.message.hasPrefix("puts a key in a program's words") })
}

/// A `docker run` of many lines is read from its first one.
@Test func aKeyFarFromTheProgramsNameIsRefused() {
  let volumes = (0..<100).map { "  -v /srv/folder\($0):/srv/folder\($0) \\\n" }.joined()
  let text = "docker run \\\n\(volumes)  -e \(tokenIs)$T v\n"
  let found = keysInWords(quietFiles + [RepositoryFile(path: "a.sh", text: text)])
  #expect(found.map(\.place) == ["a.sh:102"])
}

/// Enough files with nothing in them that the check of keys takes what it reads for a repository.
private let quietFiles = (0..<100).map { RepositoryFile(path: "docs/\($0).md", text: "") }

/// Each refusal says which way the key takes to a program's words.
@Test(arguments: [
  ("curl -H \"\(header) $T\"", "a header is a word of -H: give curl"),
  ("auth=\"\(header) $T\"", "a header is kept in a variable or a list, from where it becomes"),
  (
    "docker run -e VIGIL_KEY" + "=$K v",
    "VIGIL_KEY is set among the words of docker: write VIGIL_KEY"
  ),
  ("bash -c \"\(tokenIs)$T v\"", "VIGIL_TOKEN is set among the words of bash: write VIGIL_TOKEN"),
])
func aKeysRefusalNamesItsForm(_ text: String, _ said: String) {
  let found = keysInWords(quietFiles + [RepositoryFile(path: "a.sh", text: text)])
  let isSaid = found.map { $0.message.contains(said) }
  #expect(isSaid == [true], "\(found)")
}

/// sudo, systemd-run and ssh hand on no variable of their caller's, and `systemd-run -E` shows it to every user, so each
/// program has a fix of its own, and none is what the check refuses.
@Test(arguments: [
  ("env \(tokenIs)$T v", "\(tokenIs)… <program>"),
  ("docker run -e \(tokenIs)$T v", "\(tokenIs)… docker run -e VIGIL_TOKEN …"),
  ("sudo \(tokenIs)$T v", "\(tokenIs)… sudo --preserve-env=VIGIL_TOKEN <program>"),
  (
    "systemd-run -E \(tokenIs)$T v",
    "systemd-run -p EnvironmentFile=<a file that root alone reads and that sets VIGIL_TOKEN> <program>"
  ),
  (
    "ssh box \"\(tokenIs)$T v\"",
    "in bash: ssh <host> 'IFS= read -r VIGIL_TOKEN && export VIGIL_TOKEN && <program>' "
      + "<<<\"$VIGIL_TOKEN\""
  ),
  ("zsh -c \"\(tokenIs)$T v\"", "\(tokenIs)… zsh -c '<program>'"),
])
func aKeysRefusalNamesAFixThatIsSound(_ text: String, _ fix: String) {
  let found = keysInWords(quietFiles + [RepositoryFile(path: "a.sh", text: text)])
  #expect(found.map { $0.message.hasSuffix(": write \(fix)") } == [true], "\(found)")
  // with a value of the shell's, which `…` stands for
  let given = fix.replacing("=…", with: "=\"$T\"")
  #expect(keysInWords(quietFiles + [RepositoryFile(path: "a.sh", text: given)]) == [], "\(given)")
}

@Test func theCheckOfKeysRefusesToReadTooLittle() {
  #expect(keysInWords([]).map(\.place) == ["git ls-files"])
  #expect(keysInWords(quietFiles) == [])
}

/// In a file, on an input, in an environment, in a comparison and in a sentence.
@Test(arguments: [
  ("a.sh", "curl -H @<(printf '\(header) %s\\n' \"$TOKEN\")"),
  ("a.swift", "command(words + [\"-H\", \"@-\"], given: \"\(header) \\(key)\")"),
  ("a.swift", "#expect(asked == \"\(header) \\(key)\")"),
  ("a.md", "the key as `\(header) <key>`"),
  ("a.sh", "\(tokenIs)\"$TOKEN\" vigil status"),
  ("a.swift", "run([\"status\"], environment: [\"\(tokenIs)\\(token)\"])"),
  ("a.sh", "docker run -e VIGIL_TOKEN vigil"),
  ("a.sh", "ssh box '\(tokenIs)$(cat token) vigil status'"),
  ("a.sh", "sh -c 'IFS= read -r VIGIL_TOKEN && export VIGIL_TOKEN && vigil status'"),
  ("a.md", "in the server's .env as `\(tokenIs)<token>`"),
  ("a.sh", "docker compose up -d && \(tokenIs)\"$T\" vigil status"),
  ("a.sh", "ssh box true; \(tokenIs)\"$T\" vigil status"),
  ("a.sh", "ssh box 'cd / && \(tokenIs)$(cat token) vigil status'"),
  (
    "a.swift",
    "run([\"docker\",\"run\",\"-e\",\"VIGIL_TOKEN\",\"v\"], environment: [\"\(tokenIs)\\(t)\"])"
  ),
  ("a.swift", "run([\"sh\",\"-c\",\"vigil status\"], environment: [\"\(tokenIs)\\(t)\"])"),
  // a command after one that runs beside it, one whose output is a file, and an input
  ("a.sh", "docker compose up & \(tokenIs)\"$T\" vigil status"),
  ("a.sh", "docker run --env-file <(printf '\(tokenIs)%s\\n' \"$T\") v"),
  ("a.sh", "docker run --env-file /dev/stdin v <<<\"\(tokenIs)$T\""),
  ("a.swift", "let env = [\"\(tokenIs)\\(t)\"]"),
  ("a.swift", "run(env: [\"\(tokenIs)\\(t)\"])"),
  // the other machine's shell puts it in
  ("a.sh", "ssh box \"\(tokenIs)\\$(cat token) vigil status\""),
  ("a.sh", "ssh box \"sh -c '\(tokenIs)\\$(cat token) vigil status'\""),
])
func aKeyInNoProgramsWordsIsSound(_ path: String, _ text: String) {
  #expect(
    keysInWords(quietFiles + [RepositoryFile(path: path, text: text + "\n")]) == [], "\(text)")
}

@Test func aPortedSwiftFileTheNoticesDoNotNameIsRefused() {
  let header = "// Copyright (c) 2015 The Authors. BSD-3-Clause \(portMark)\nlet x = 1\n"
  let notices = """
    | upstream | `server/Sources/CxxDemangle/*.swift`, `server/Tests/CxxDemangleTests/{Tables,Cases}.swift` |
    | other | `server/Sources/DebugInfo/Arch.swift` and parts of `server/Sources/DebugInfo/{MachO,ELF}.swift` |
    """
  let ported = [
    "server/Sources/CxxDemangle/Parser+Types.swift", "server/Tests/CxxDemangleTests/Cases.swift",
    "server/Sources/DebugInfo/Arch.swift", "server/Sources/DebugInfo/ELF.swift",
    "server/Sources/DebugInfo/Planted.swift", "sdk/swift/Sources/VigilSDK/Planted.swift",
  ]
  let files =
    [
      RepositoryFile(path: "THIRD_PARTY_NOTICES.md", text: notices),
      RepositoryFile(path: "server/Sources/DebugInfo/Own.swift", text: "// vigil's own\n"),
      RepositoryFile(path: "server/testdata/src/Recorded.swift", text: header),
    ] + ported.map { RepositoryFile(path: $0, text: header) }
  let findings = unnoticedPorts(files)
  #expect(
    findings.map(\.place) == [
      "server/Sources/DebugInfo/Planted.swift:1", "sdk/swift/Sources/VigilSDK/Planted.swift:1",
    ])
  #expect(
    findings.first?.message
      == "says it is ported and THIRD_PARTY_NOTICES.md does not name it: add "
      + "`server/Sources/DebugInfo/Planted.swift` to its upstream's row there")
}

@Test func theCheckOfTheNoticesSaysItReadNone() {
  let own = RepositoryFile(path: "server/Sources/Domain/Own.swift", text: "// vigil's own\n")
  #expect(unnoticedPorts([own]).map(\.place) == ["THIRD_PARTY_NOTICES.md"])
  let notices = RepositoryFile(path: "THIRD_PARTY_NOTICES.md", text: "")
  #expect(unnoticedPorts([own, notices]).map(\.place) == ["git ls-files"])
}

@Test func aFixtureThatNamesAnAccountIsRefused() {
  let files = [
    RepositoryFile(
      path: "server/testdata/app.dSYM",
      bytes: [0, 0xFF] + Array("/home/shared/a.c\0/home/ada/b.c\0".utf8),
      isCommitted: true),
    RepositoryFile(
      path: "internal/x/testdata/names.o", text: "/Users/Shared/x /Users/grace.h/app/main.c"),
    RepositoryFile(path: "e2e/testdata/log.txt", text: "claude-home-linus_t-projects"),
    RepositoryFile(path: "e2e/testdata/clean.txt", text: "/home/shared/x and /home/ alone, -home-"),
    RepositoryFile(path: "server/Sources/Own.swift", text: "/home/ada/b.c"),
  ]
  let findings = accountsInFixtures(files)
  #expect(
    findings.map(\.place) == [
      "server/testdata/app.dSYM", "internal/x/testdata/names.o", "e2e/testdata/log.txt",
    ])
  #expect(
    findings.map(\.message) == [
      "holds the path /home/ada, which names an account: build it from a path that names none",
      "holds the path /Users/grace.h, which names an account: build it from a path that names none",
      "holds the path -home-linus_t, which names an account: build it from a path that names none",
    ])
  #expect(
    accountsInFixtures([RepositoryFile(path: "a.md", text: "")]).map(\.place) == ["git ls-files"])
}

/// Each build file the check of Sentry's must read, holding nothing of it.
private func cleanBuildFiles() -> [RepositoryFile] {
  buildFilesRead.map { RepositoryFile(path: $0, text: "// swift-tools-version: 6.2\n") }
}

@Test func aBuildFileThatNamesSentryIsRefused() {
  let files =
    cleanBuildFiles() + [
      RepositoryFile(
        path: "e2e/ios/Package.swift",
        text:
          "let p = 1\n.package(url: \"https://github.com/getsentry/sentry-cocoa\", from: \"8.0.0\")"
      ),
      RepositoryFile(path: "e2e/android/lib/build.gradle", text: "id 'io.Sentry.android.gradle'"),
      RepositoryFile(path: "e2e/ios/Package.resolved", text: "\"identity\" : \"sentry-cocoa\""),
      RepositoryFile(path: "server/Sources/DebugInfo/Arch.swift", text: "// Copyright Sentry"),
      RepositoryFile(path: "server/testdata/src/Package.swift", text: "// sentry"),
    ]
  let findings = sentryInBuildFiles(files)
  #expect(
    findings.map(\.place) == [
      "e2e/ios/Package.swift:2", "e2e/android/lib/build.gradle:1",
      "e2e/ios/Package.resolved:1",
    ])
  #expect(
    findings.first?.message
      == "names sentry: remove the line, since no SDK, service or wire format of Sentry's is used, in an app, in "
      + "CI or here")
}

@Test func theCheckOfSentrysSaysWhichBuildFileItDidNotRead() {
  #expect(sentryInBuildFiles(cleanBuildFiles()) == [])
  let files = cleanBuildFiles().filter { $0.path != "e2e/android/app/build.gradle" }
  #expect(sentryInBuildFiles(files).map(\.place) == ["e2e/android/app/build.gradle"])
}

private let gradle = """
  plugins {
      id 'com.android.library'
      id 'org.jetbrains.kotlin.plugin.serialization'
  }

  dependencies {
      // the SDK's one dependency
      implementation 'org.jetbrains.kotlinx:kotlinx-serialization-json:1.9.0'
      testImplementation 'junit:junit:4.13.2'
  }

  kotlin {
  }
  """

@Test func theAndroidSDKTakesKotlinsSerializationAlone() {
  #expect(gradleDependencies(gradle, path: "build.gradle") == [])
  let serialization =
    "    implementation 'org.jetbrains.kotlinx:kotlinx-serialization-json:1.9.0'\n"
  let withOkHttp = gradle.replacing(
    serialization, with: serialization + "    implementation 'com.squareup.okhttp3:okhttp:4.12.0'\n"
  )
  #expect(
    gradleDependencies(withOkHttp, path: "build.gradle") == [
      Finding(
        place: "build.gradle:9",
        message:
          "takes `implementation 'com.squareup.okhttp3:okhttp:4.12.0'`: remove it, since an app gets the "
          + "SDK with no dependency but kotlinx-serialization-json")
    ])
  let api = gradle.replacing("    implementation 'org", with: "    api 'org")
  #expect(
    gradleDependencies(api, path: "build.gradle").map(\.place) == [
      "build.gradle:8", "build.gradle",
    ])
  let withoutIt = gradle.replacing(serialization, with: "")
  #expect(
    gradleDependencies(withoutIt, path: "build.gradle").map(\.message) == [
      "takes kotlinx-serialization-json 0 times, want once: the SDK encodes its batches with it"
    ])
}

@Test func aSecondDependenciesBlockIsRead() {
  let second =
    gradle + "\n\ndependencies {\n    implementation('com.squareup.okhttp3:okhttp:4.12.0') {\n"
    + "        exclude group: 'org.jetbrains.kotlin'\n    }\n}\n"
  #expect(
    gradleDependencies(second, path: "build.gradle").map(\.message) == [
      "takes `implementation('com.squareup.okhttp3:okhttp:4.12.0') {`: remove it, since an app gets the SDK "
        + "with no dependency but kotlinx-serialization-json"
    ])
  #expect(gradleDependencies(second, path: "build.gradle").map(\.place) == ["build.gradle:16"])
  let oneLine = gradle + "\ndependencies { implementation 'com.squareup.okhttp3:okhttp:4.12.0' }\n"
  #expect(gradleDependencies(oneLine, path: "build.gradle").map(\.place) == ["build.gradle:14"])
}

@Test func aDependenciesBlockInsideAnotherIsRefused() {
  let okHttp = "implementation 'com.squareup.okhttp3:okhttp:4.12.0'"
  for inside in [
    "subprojects {\n    dependencies {\n        \(okHttp)\n    }\n}",
    "allprojects { dependencies { \(okHttp) } }",
    "project.dependencies {\n    \(okHttp)\n}",
    "dependencies /* more */ {\n    \(okHttp)\n}",
    "def more = { \(okHttp) }\ndependencies more",
    "ext.home = 'https://example.org'; dependencies { \(okHttp) }",
  ] {
    let findings = gradleDependencies(gradle + "\n" + inside + "\n", path: "build.gradle")
    #expect(findings.count == 1, "\(inside): \(findings)")
    #expect(
      findings.first?.message.contains("at the start of its line") == true, "\(inside): \(findings)"
    )
  }
  let said = gradle + "\n// the dependencies { block above\next.note = 1 // dependencies { none }\n"
  #expect(gradleDependencies(said, path: "build.gradle") == [])
}

@Test func aPluginAppliedInAnotherSpellingIsRead() {
  #expect(
    gradleDependencies(
      gradle.replacing("id 'com.android.library'", with: "id(\"com.android.library\")"),
      path: "build.gradle") == [])
  let applied = gradle + "\napply plugin: 'com.google.gms.google-services'\n"
  #expect(
    gradleDependencies(applied, path: "build.gradle").map(\.message) == [
      "applies the plugins id 'com.android.library', id 'org.jetbrains.kotlin.plugin.serialization', "
        + "apply plugin: 'com.google.gms.google-services', want com.android.library then "
        + "org.jetbrains.kotlin.plugin.serialization alone: a plugin is a dependency of the app's build"
    ])
  let parenthesized = gradle.replacing(
    "    id 'org.jetbrains", with: "    id('com.google.gms.google-services')\n    id 'org.jetbrains"
  )
  #expect(gradleDependencies(parenthesized, path: "build.gradle").count == 1)
  for spelling in [
    "apply {\n    plugin 'com.google.gms.google-services'\n}",
    "apply { plugin 'com.google.gms.google-services' }",
    "pluginManager.apply('com.google.gms.google-services')",
    "subprojects { apply plugin: 'com.google.gms.google-services' }",
  ] {
    let findings = gradleDependencies(gradle + "\n" + spelling + "\n", path: "build.gradle")
    #expect(findings.map(\.place) == ["build.gradle"], "\(spelling)")
  }
  let twoOnALine = gradle.replacing(
    "id 'com.android.library'",
    with: "id 'com.android.library'; id 'com.google.gms.google-services'")
  #expect(gradleDependencies(twoOnALine, path: "build.gradle").map(\.place) == ["build.gradle"])
  for spelling in ["alias(libs.plugins.googleServices)", "kotlin('kapt')"] {
    let other = gradle.replacing(
      "    id 'org.jetbrains", with: "    \(spelling)\n    id 'org.jetbrains")
    let findings = gradleDependencies(other, path: "build.gradle")
    #expect(findings.map(\.place) == ["build.gradle"], "\(spelling)")
    #expect(findings.first?.message.contains(spelling) == true, "\(findings)")
  }
}

@Test func theAndroidSDKAppliesItsTwoPluginsAlone() {
  let third = gradle.replacing(
    "    id 'org.jetbrains", with: "    id 'com.google.gms.google-services'\n    id 'org.jetbrains")
  #expect(
    gradleDependencies(third, path: "build.gradle").map(\.message) == [
      "applies the plugins id 'com.android.library', id 'com.google.gms.google-services', "
        + "id 'org.jetbrains.kotlin.plugin.serialization', want com.android.library then "
        + "org.jetbrains.kotlin.plugin.serialization alone: a plugin is a dependency of the app's build"
    ])
  let noBlock = gradle.replacing("dependencies {", with: "deps {")
  #expect(gradleDependencies(noBlock, path: "build.gradle").map(\.place) == ["build.gradle"])
}

private let sdkManifest = """
  // swift-tools-version: 6.2
  import PackageDescription

  let package = Package(
    name: "VigilSDK",
    targets: [
      .target(name: "VigilWire", path: "sdk/swift/Sources/VigilWire"),
      .target(name: "VigilSDK", dependencies: ["VigilWire"]),
      .testTarget(name: "VigilSDKTests", dependencies: ["VigilSDK", "VigilWire"]),
    ]
  )
  """

/// The root's manifest: what an app takes, and the servers' SDK under its trait.
private let rootManifest = """
  let package = Package(
    name: "VigilSDK",
    products: [
      .library(name: "VigilSDK", targets: ["VigilSDK"]),
      .library(name: "VigilServer", targets: ["VigilServer"]),
    ],
    traits: [.trait(name: "Server"), .default(enabledTraits: [])],
    dependencies: [
      .package(url: "https://github.com/apple/swift-log.git", from: "1.18.0"),
      .package(url: "https://github.com/apple/swift-distributed-tracing.git", from: "1.8.0"),
      .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),
      .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
    ],
    targets: [
      .target(name: "VigilWire", path: "sdk/swift/Sources/VigilWire"),
      .target(name: "VigilSDK", dependencies: ["VigilWire"]),
      .target(name: "VigilServerWire"),
      .target(name: "VigilServerTrait"),
      .target(
        name: "VigilServer",
        dependencies: [
          "VigilServerTrait", "VigilServerWire",
          .product(name: "Logging", package: "swift-log", condition: .when(traits: ["Server"])),
          .product(
            name: "NIOCore", package: "swift-nio",
            condition: .when(traits: ["Server"])),
        ]),
    ]
  )
  """

/// `rootManifest` with `old` replaced, which has to be there.
private func root(_ old: String, with new: String) throws -> [Finding] {
  try #require(rootManifest.contains(old))
  return swiftSDKManifest(rootManifest.replacing(old, with: new), .root)
}

/// An app takes the root's package: a package outside the trait is one more in every app, and one more under it is one more
/// in every server.
@Test func theRootNamesTheServersSDKsPackagesUnderItsTraitAlone() throws {
  #expect(swiftSDKManifest(rootManifest, .root) == [])
  let condition =
    "write condition: .when(traits: [\"Server\"]) in it, or every app that takes vigil's SDK resolves and pins "
  let whenOn = ", condition: .when(traits: [\"Server\"])"
  #expect(
    try root("package: \"swift-log\"\(whenOn)", with: "package: \"swift-log\"") == [
      Finding(
        place: "Package.swift:23",
        message:
          "takes the product Logging of swift-log with no condition: \(condition)swift-log with all it takes"
      )
    ])
  #expect(
    try root(
      "package: \"swift-log\"\(whenOn)",
      with: "package: \"swift-log\", condition: .when(platforms: [.linux])"
    ).map(\.message) == [
      "takes the product Logging of swift-log under the condition .when(platforms:[.linux]): "
        + "\(condition)swift-log with all it takes"
    ])
  #expect(
    try root(".default(enabledTraits: [])", with: ".default(enabledTraits: [\"Server\"])") == [
      Finding(
        place: "Package.swift:7",
        message:
          "enables the traits [\"Server\"] by default: write .default(enabledTraits: []), or every app that takes "
          + "vigil's SDK resolves and pins the servers' packages")
    ])
  let metrics =
    "    .package(url: \"https://github.com/apple/swift-metrics.git\", from: \"2.0.0\"),\n  ],\n  targets: ["
  #expect(
    try root("  ],\n  targets: [", with: metrics) == [
      Finding(
        place: "Package.swift:13",
        message:
          "takes the package https://github.com/apple/swift-metrics.git: remove it, since a server gets the SDK with "
          + "https://github.com/apple/swift-log.git, https://github.com/apple/swift-distributed-tracing.git, "
          + "https://github.com/swift-server/async-http-client.git, https://github.com/apple/swift-nio.git alone, and an "
          + "app with none")
    ])
  // the call with its type written out is the same call
  let spelledOut = metrics.replacing(".package(url:", with: "Package.Dependency.package(url:")
  #expect(try root("  ],\n  targets: [", with: spelledOut).map(\.place) == ["Package.swift:13"])
  // a product no server's SDK takes, though of a package it does
  #expect(
    try root("\"NIOCore\"", with: "\"NIOPosix\"").map(\.message) == [
      "takes the product NIOPosix of swift-nio: remove it, since the SDK takes Logging, Tracing, AsyncHTTPClient, NIOCore, "
        + "NIOHTTP1 alone"
    ])
  #expect(
    try root(
      "      .package(url: \"https://github.com/apple/swift-nio.git\", from: \"2.106.0\"),\n"
        .dropFirst(2).description,
      with: ""
    ).map(\.place) == ["Package.swift"])
}

@Test func theSwiftSDKTakesNoPackage() {
  let withPackage = withServer.replacing(
    "  targets: [",
    with:
      "  dependencies: [\n    .package(url: \"https://example.com/lib.git\", from: \"1.0.0\")\n  ],\n  targets: ["
  )
  #expect(
    swiftSDKManifest(withPackage, .sdk) == [
      Finding(
        place: "sdk/swift/Package.swift:7",
        message:
          "names a package with .package(…): remove it, since an app gets the SDK with no dependency"
      )
    ])
  // an empty list of dependencies is none
  let empty = withServer.replacing(
    "path: \"sdk/swift/Sources/VigilWire\"", with: "dependencies: []")
  #expect(empty != withServer)
  #expect(swiftSDKManifest(empty, .sdk) == [])
}

@Test func theRootsTargetsAreTheTwoSDKsAndWhatTheyTake() throws {
  #expect(
    try root(
      "    .target(name: \"VigilServerWire\"),",
      with: "    .target(name: \"Extras\"),\n    .target(name: \"VigilServerWire\"),"
    ).map(\.message) == [
      "has the targets [\"VigilWire\", \"VigilSDK\", \"Extras\", \"VigilServerWire\", \"VigilServerTrait\", "
        + "\"VigilServer\"], want VigilWire, VigilSDK, VigilServerWire, VigilServerTrait and VigilServer alone: an app's "
        + "batch's types and its SDK, and a server's, with what refuses a build of its SDK without the trait"
    ])
  // their order is no matter
  #expect(
    try root(
      "    .target(name: \"VigilServerWire\"),\n    .target(name: \"VigilServerTrait\"),",
      with: "    .target(name: \"VigilServerTrait\"),\n    .target(name: \"VigilServerWire\"),")
      == [])
  #expect(
    try root(
      "\"VigilServerTrait\", \"VigilServerWire\",",
      with: "\"VigilServerWire\", \"VigilServerTrait\",") == [])
  // an app's target takes no product, under the trait or not
  #expect(
    try root(
      "dependencies: [\"VigilWire\"]),",
      with:
        "dependencies: [\"VigilWire\", .product(name: \"NIOCore\", package: \"swift-nio\", condition: .when(traits: [\"Server\"]))]),"
    ).map(\.message) == [
      "VigilSDK depends on [\"VigilWire\", \"<not a string literal>\"], want nothing but "
        + "\"VigilWire\": an app gets the SDK with no dependency"
    ])
  #expect(
    try root(
      "path: \"sdk/swift/Sources/VigilWire\"", with: "dependencies: [\"Other\"]"
    ).map(\.place) == ["Package.swift"])
  #expect(
    try root("\"VigilServerTrait\", \"VigilServerWire\",", with: "\"VigilServerWire\",").map(
      \.message) == [
        "VigilServer depends on [\"VigilServerWire\"], want nothing but \"VigilServerTrait\" and \"VigilServerWire\" and "
          + "products: the first says which trait is off where a server forgot it, and is compiled before VigilServer as that "
          + "depends on it"
      ])
}

/// sdk/swift/Package.swift's manifest: the apps' SDK, the server's side of the API and the servers' API.
private let withServer = sdkManifest.replacing(
  "    .testTarget(",
  with:
    "    .target(name: \"VigilWireServer\", dependencies: [\"VigilWire\"]),\n"
    + "    .target(name: \"VigilServerWire\"),\n"
    + "    .target(name: \"VigilServerWireServer\", dependencies: [\"VigilServerWire\"]),\n    .testTarget("
)

@Test func theServersSideOfTheAPIIsInTheSDKsOwnPackageAlone() {
  #expect(withServer != sdkManifest)
  #expect(swiftSDKManifest(withServer, .sdk) == [])
  #expect(
    swiftSDKManifest(sdkManifest, .sdk).map(\.message) == [
      "has the targets [\"VigilWire\", \"VigilSDK\"], want VigilWire, VigilSDK, VigilWireServer, "
        + "VigilServerWire and VigilServerWireServer alone: the batch's types, which the server takes too, the SDK, "
        + "the server's side of the API, which OneRPC writes beside the types, and the servers' API, its types and "
        + "its server's side"
    ])
  // the servers' API is of its own types, never the apps'
  let mixed = withServer.replacing(
    "dependencies: [\"VigilServerWire\"]", with: "dependencies: [\"VigilWire\"]")
  #expect(mixed != withServer)
  #expect(
    swiftSDKManifest(mixed, .sdk).map(\.message) == [
      "VigilServerWireServer depends on [\"VigilWire\"], want nothing but "
        + "\"VigilServerWire\": each API is of its own types, and neither side of one takes a "
        + "package or the other API"
    ])
  let crossed = withServer.replacing(
    ".target(name: \"VigilServerWire\"),",
    with: ".target(name: \"VigilServerWire\", dependencies: [\"VigilWire\"]),")
  #expect(crossed != withServer)
  #expect(
    swiftSDKManifest(crossed, .sdk).map(\.message) == [
      "VigilServerWire depends on [\"VigilWire\"], want none: each API is of its own types, and neither side of one takes a "
        + "package or the other API"
    ])
}

@Test func theSDKsBuildFilesAreRead() {
  let files = [
    RepositoryFile(path: "sdk/android/build.gradle", text: gradle),
    RepositoryFile(path: "Package.swift", text: rootManifest),
    RepositoryFile(path: "sdk/swift/Package.swift", text: withServer),
    RepositoryFile(path: "sdk/swift-server/Package.swift", text: serverSDK),
  ]
  #expect(sdkDependencies(files) == [])
  #expect(
    sdkDependencies([]).map(\.place) == [
      "sdk/android/build.gradle", "Package.swift", "sdk/swift/Package.swift",
      "sdk/swift-server/Package.swift",
    ])
}

private let serverSDK = """
  let package = Package(
    name: "VigilServer",
    products: [.library(name: "VigilServer", targets: ["VigilServer"])],
    dependencies: [
      .package(path: "../swift"),
      .package(url: "https://github.com/apple/swift-log.git", from: "1.18.0"),
      .package(url: "https://github.com/apple/swift-distributed-tracing.git", from: "1.8.0"),
      .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),
      .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
    ],
    targets: [
      .target(
        name: "VigilServer",
        dependencies: [
          "VigilServerTrait", .product(name: "VigilServerWire", package: "swift"),
          .product(name: "Logging", package: "swift-log"),
        ]),
      .target(name: "VigilServerTrait"),
      .testTarget(name: "VigilServerTests", dependencies: ["VigilServer"]),
    ]
  )
  """

/// A package more is one more in every server that takes the SDK.
@Test func theServersSDKTakesItsListOfPackagesAlone() {
  #expect(serverSDKManifest(serverSDK) == [])
  let more = serverSDK.replacing(
    "  ],\n  targets: [",
    with:
      "    .package(url: \"https://github.com/apple/swift-metrics.git\", from: \"2.0.0\"),\n  ],\n  targets: ["
  )
  #expect(more != serverSDK)
  #expect(serverSDKManifest(more).map(\.place) == ["sdk/swift-server/Package.swift:10"])
  let named = serverSDK.replacing("\"https://github.com/apple/swift-log.git\"", with: "log")
  #expect(
    serverSDKManifest(named).map(\.place) == [
      "sdk/swift-server/Package.swift:6", "sdk/swift-server/Package.swift",
    ])
  // of the SDK's own package beside it, the servers' API alone, and never the apps' SDK
  for product in ["VigilSDK", "VigilWire", "VigilServerWireServer"] {
    let other = serverSDK.replacing("\"VigilServerWire\"", with: "\"\(product)\"")
    #expect(
      serverSDKManifest(other).map(\.place) == ["sdk/swift-server/Package.swift:15"], "\(product)")
  }
}

/// `serverSDK` with `old` replaced, which has to be there.
private func servers(_ old: String, with new: String) throws -> [Finding] {
  try #require(serverSDK.contains(old))
  return serverSDKManifest(serverSDK.replacing(old, with: new))
}

/// A target's name reaches a target of the package itself, or a product of one it takes, `../swift`'s VigilSDK among them.
@Test func theServersSDKDependsOnItsOwnTraitAndProductsAlone() throws {
  for spelling in ["\"VigilSDK\"", ".byName(name: \"VigilSDK\")"] {
    #expect(
      try servers(
        "\"VigilServerTrait\", .product", with: "\"VigilServerTrait\", \(spelling), .product"
      )
      .map(\.message) == [
        "VigilServer depends on [\"VigilServerTrait\", \"VigilSDK\"], want nothing but \"VigilServerTrait\" and products: "
          + "the first says which trait is off where a server forgot it, and is compiled before VigilServer as that "
          + "depends on it"
      ], "\(spelling)")
  }
  // a name this cannot read is none it lets by
  for spelling in ["extra", ".byName(name: extra)"] {
    #expect(
      try servers(
        "\"VigilServerTrait\", .product", with: "\"VigilServerTrait\", \(spelling), .product"
      )
      .map(\.place) == ["sdk/swift-server/Package.swift"], "\(spelling)")
  }
  #expect(try servers("\"VigilServerTrait\", .product", with: ".product").count == 1)
  #expect(
    try servers(
      "\"VigilServerTrait\", .product", with: ".byName(name: \"VigilServerTrait\"), .product")
      == [])
  #expect(
    try servers(
      ".target(name: \"VigilServerTrait\")",
      with: ".target(name: \"VigilServerTrait\", dependencies: [\"VigilServerWire\"])"
    ).map(\.place) == ["sdk/swift-server/Package.swift"])
}

@Test func theServersSDKsPackageHasItsTwoTargetsAlone() throws {
  for kind in ["target", "executableTarget", "binaryTarget", "macro", "plugin", "systemLibrary"] {
    #expect(
      try servers(
        ".target(name: \"VigilServerTrait\"),",
        with: ".target(name: \"VigilServerTrait\"),\n    .\(kind)(name: \"Extras\"),"
      ).map(\.message) == [
        "has the targets [\"VigilServer\", \"VigilServerTrait\", \"Extras\"], want VigilServerTrait and VigilServer "
          + "alone: the servers' SDK, with what refuses a build of it without the trait"
      ], "\(kind)")
  }
}

/// `.byName(name:)` is a string's longer spelling.
@Test func theRootsServersSDKTakesNoAppsSDKUnderAnotherSpelling() throws {
  for spelling in ["\"VigilSDK\"", ".byName(name: \"VigilSDK\")", "extra"] {
    #expect(
      try root(
        "\"VigilServerTrait\", \"VigilServerWire\",",
        with: "\"VigilServerTrait\", \"VigilServerWire\", \(spelling),"
      ).map(\.place) == ["Package.swift"], "\(spelling)")
  }
}

@Test func theServersSDKIsTestedOnTheServersVersions() {
  func resolved(_ pins: [(identity: String, version: String)]) -> String {
    let listed = pins.map {
      #"{"identity": "\#($0.identity)", "state": {"revision": "r\#($0.version)", "version": "\#($0.version)"}}"#
    }
    return #"{"pins": [\#(listed.joined(separator: ", "))], "version": 3}"#
  }
  func said(sdk: String) -> [Finding] {
    serverSDKPins([
      RepositoryFile(
        path: "server/Package.resolved",
        text: resolved([("hummingbird", "2.29.0"), ("swift-nio", "2.106.0")])),
      RepositoryFile(path: "sdk/swift-server/Package.resolved", text: sdk),
    ])
  }
  // one the server does not take is the SDK's own
  #expect(said(sdk: resolved([("swift-nio", "2.106.0"), ("other", "1.0.0")])) == [])
  #expect(
    said(sdk: resolved([("swift-nio", "2.106.1")])) == [
      Finding(
        place: "sdk/swift-server/Package.resolved",
        message:
          "pins swift-nio at 2.106.1, revision r2.106.1, and server/Package.resolved at 2.106.0, revision r2.106.0: "
          + "write the \"state\" of server/Package.resolved there, as the SDK is tested on the versions the server's "
          + "acceptance tests run it with")
    ])
  // what reads too little says so
  #expect(said(sdk: resolved([])).map(\.place) == ["sdk/swift-server/Package.resolved"])
  #expect(said(sdk: "pins").map(\.place) == ["sdk/swift-server/Package.resolved"])
  #expect(serverSDKPins([]).map(\.place) == ["sdk/swift-server/Package.resolved"])
}

/// A registry's package has no revision, and a tag made again is one version of two.
@Test func aPinIsComparedByAllItSays() {
  func findings(sdk: String, server: String) -> [String] {
    func resolved(_ state: String) -> String {
      #"{"pins": [{"identity": "swift-nio", "state": \#(state)}]}"#
    }
    return serverSDKPins([
      RepositoryFile(path: "server/Package.resolved", text: resolved(server)),
      RepositoryFile(path: "sdk/swift-server/Package.resolved", text: resolved(sdk)),
    ]).map(\.message)
  }
  #expect(findings(sdk: #"{"version": "2.1.0"}"#, server: #"{"version": "2.1.0"}"#) == [])
  #expect(
    findings(sdk: #"{"version": "2.1.0"}"#, server: #"{"version": "2.2.0"}"#).first?
      .hasPrefix("pins swift-nio at 2.1.0, and server/Package.resolved at 2.2.0: ") == true)
  #expect(
    findings(
      sdk: #"{"version": "2.1.0", "revision": "a1"}"#,
      server: #"{"version": "2.1.0", "revision": "b2"}"#
    ).first?.hasPrefix(
      "pins swift-nio at 2.1.0, revision a1, and server/Package.resolved at 2.1.0, revision b2: ")
      == true)
}

/// Swift's declarations of two commands, one with some under it.
private let adminSource = RepositoryFile(
  path: "server/Sources/vigil/Admin.swift",
  text: """
    struct VigilAdmin: AsyncParsableCommand {
      static let configuration = CommandConfiguration(
        commandName: "vigil-admin",
        subcommands: [Init.self, KeyCommand.self, ServiceCommand.self, TokenCommand.self])
    }
    struct Init: AsyncParsableCommand {
      static let configuration = CommandConfiguration(commandName: "init", abstract: "Make it.")
    }
    struct KeyCommand: AsyncParsableCommand {
      static let configuration = CommandConfiguration(
        commandName: "key", subcommands: [Create.self, List.self])
      struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "create")
      }
      struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list")
      }
    }
    struct ServiceCommand: AsyncParsableCommand {
      static let configuration = CommandConfiguration(
        commandName: "service", subcommands: [SetSettings.self])
      struct SetSettings: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "set")
      }
    }
    struct TokenCommand: AsyncParsableCommand {
      static let configuration = CommandConfiguration(
        commandName: "token", subcommands: [Create.self])
      struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "create")
      }
    }
    """)

@Test func anAdminCommandIsNamedAsItIsRunOnTheBox() {
  func places(_ path: String, _ text: String) -> [String] {
    adminCommands([adminSource, RepositoryFile(path: path, text: text)]).map(\.place)
  }
  let routes = "server/Sources/HTTP/Routes.swift"
  #expect(places(routes, "\n\"vigil key list shop\"") == ["\(routes):2"])
  // a command broken over two lines: between two literals, in a comment, in a literal of several lines, in a document
  #expect(places(routes, "\"or vigil \"\n  + \"key create shop\"") == ["\(routes):1"])
  #expect(places("sdk/A.kt", " * as `vigil\n * service set` says") == ["sdk/A.kt:1"])
  #expect(
    places(routes, "  /// `vigil init\n  /// ` or vigil\n  /// init") == [
      "\(routes):1", "\(routes):2",
    ])
  #expect(places(routes, "\"\"\"\n  run vigil\n  key create shop\n  \"\"\"") == ["\(routes):2"])
  // a line that begins with a macro is code, and what it opens is a literal
  #expect(
    places(routes, "#expect(text == \"\"\"\n  run vigil\n  init\n  \"\"\")") == ["\(routes):2"])
  #expect(places("DESIGN.md", "Its key is made by `vigil\nkey create`.") == ["DESIGN.md:1"])
  #expect(places("DESIGN.md", "on the box vigil runs vigil key create") == ["DESIGN.md:1"])
  #expect(places("scripts/a.sh", "# what vigil\n# init makes") == ["scripts/a.sh:1"])
  // a comment that begins after code and goes on under it
  #expect(places(routes, "start()  // run vigil\n  // init first") == ["\(routes):1"])
  #expect(places("server/Sources/VigilHarness/Harness.swift", "/// Runs `vigil init`") == [])
  #expect(
    adminCommands([adminSource, RepositoryFile(path: "README.md", text: "vigil token create ci")])
      .first?.message.contains("write `vigil-admin token create`") == true)
  // a check that reads no command is told
  #expect(adminCommands([]).map(\.place) == [adminSource.path])
}

/// A command whose name is not known is one no text is read for, so the check says it.
@Test func anAdminCommandWhoseNameIsNotKnownIsRefused() {
  func findings(_ old: String, _ new: String) -> [Finding] {
    let source = adminSource.text.replacing(old, with: new)
    #expect(source != adminSource.text, "\(old)")
    return adminCommands([
      RepositoryFile(path: adminSource.path, text: source),
      RepositoryFile(path: "README.md", text: "vigil init"),
    ])
  }
  let box =
    "names `vigil init`: write `vigil-admin init`, by which an admin command is run on the box with the service's "
    + "settings and user"
  let readme = Finding(place: "README.md:1", message: box)
  // one that is declared in another file
  #expect(
    findings("struct KeyCommand", "struct Other") == [
      Finding(
        place: "\(adminSource.path):4",
        message:
          "VigilAdmin lists KeyCommand.self, and the check of how texts name an admin command finds no struct KeyCommand "
          + "in this file: declare it here, or have adminCommands in checks/Sources/GateChecks/AdminCommands.swift read the "
          + "file it is in too"), readme,
    ])
  // one that the library names by its type, and one nested in another
  #expect(
    findings("commandName: \"token\", ", "") == [
      Finding(
        place: "\(adminSource.path):26",
        message:
          "TokenCommand has no commandName that is one string literal, so neither VigilAdmin.takes nor the check of how "
          + "texts name an admin command knows how it is typed: write commandName: \"<the word it is typed by>\" in its "
          + "CommandConfiguration"), readme,
    ])
  #expect(
    findings("commandName: \"list\"", "") == [
      Finding(
        place: "\(adminSource.path):15",
        message:
          "KeyCommand.List has no commandName that is one string literal, so the check of how texts name an admin command "
          + "does not know how it is typed: write commandName: \"<the word it is typed by>\" in its "
          + "CommandConfiguration"), readme,
    ])
  // a list that is no list of types
  #expect(
    findings("[Create.self, List.self]", "keyCommands").map(\.message) == [
      "KeyCommand lists keyCommands, and the check of how texts name an admin command reads a list of types alone: write "
        + "each command there as <its type>.self", box,
    ])
}

@Test func aTextThatNamesNoAdminCommandOfTheBinaryIsSound() {
  for (path, text) in [
    ("RUNBOOK.md", "run vigil-admin key list shop, then `vigil report --id 7`"),
    ("DESIGN.md", "a vigil service lists its projects"),
    ("DESIGN.md", "the vigil token set in the environment"),
    ("DESIGN.md", "An app reports to vigil.\n\nkey create makes a key, or to vigil\n\ninit"),
    ("RUNBOOK.md", "/opt/vigil/bin/vigil init"),
    (
      "server/Sources/Store/Store.swift", "  /// What a call says to vigil\n  init(path: String) {}"
    ),
    ("sdk/A.kt", "    /** vigil\n     */\n    init {"),
    // a longer word that begins as a command
    ("DESIGN.md", "vigil initTracing, vigil init_db and vigil key create-all"),
    // code above code
    ("server/Sources/Store/Store.swift", "  let sdk = vigil\n  init(path: String) {}"),
    (
      "server/Sources/Store/Store.swift",
      "#expect(text == \"\"\"\n  a\n  \"\"\")\nlet sdk = vigil\ninit(path: String) {}"
    ),
    ("scripts/a.sh", "run vigil\ninit now"),
    // a literal that ends, and a comment after code, above code
    ("server/Sources/Store/Store.swift", "  let name = \"vigil\"\n  init(path: String) {}"),
    (
      "server/Sources/Store/Store.swift",
      "  let port = 1  // what is said to vigil\n  init(path: String) {}"
    ),
  ] {
    let found = adminCommands([adminSource, RepositoryFile(path: path, text: text)])
    #expect(found == [], "\(text)")
  }
}

@Test func theChecksPackageTakesSwiftSyntaxOneRPCAndProcessRunnerAlone() {
  let path = "checks/Package.swift"
  let manifest = """
    let package = Package(
      name: "vigil-checks",
      dependencies: [
        .package(url: "\(gatePackages[0])", exact: "604.0.0"),
        .package(url: "\(gatePackages[1])", revision: "4d522d9"),
        .package(url: "\(gatePackages[2])", exact: "0.1.0"),
      ]
    )
    """
  #expect(gateDependencies([RepositoryFile(path: path, text: manifest)]) == [])
  let third = manifest.replacing(
    "    .package(url: \"\(gatePackages[0])",
    with:
      "    .package(url: \"https://example.com/lib.git\", from: \"1.0.0\"),\n    .package(url: \"\(gatePackages[0])"
  )
  #expect(
    gateDependencies([RepositoryFile(path: path, text: third)]) == [
      Finding(
        place: "\(path):4",
        message:
          "takes the package https://example.com/lib.git: remove it, since checks/ takes "
          + "\(gatePackages.joined(separator: " and ")) alone and is otherwise its own code")
    ])
  let none = RepositoryFile(path: path, text: "let package = Package(name: \"vigil-checks\")")
  #expect(gateDependencies([none]).map(\.place) == [path, path, path])
  #expect(gateDependencies([]).map(\.place) == [path])
}

/// One file of tests for each package, by its path, of these texts.
private func tests(swift: String, kotlin: String) -> [RepositoryFile] {
  [
    RepositoryFile(path: "server/Tests/StoreTests/StoreTests.swift", text: swift),
    RepositoryFile(path: "checks/Tests/ATests/A.swift", text: swift),
    RepositoryFile(path: "sdk/swift/Tests/VigilSDKTests/BatchQueueTests.swift", text: swift),
    RepositoryFile(path: "sdk/swift-server/Tests/VigilServerTests/QueueTests.swift", text: swift),
    RepositoryFile(path: "sdk/android/src/test/java/vigil/sdk/ATest.kt", text: kotlin),
    RepositoryFile(path: "e2e/trace/vigil/sdk/TraceTest.kt", text: kotlin),
  ]
}

@Test func aTestThatMakesItsOwnPlaceInTheTemporaryFolderIsRefused() {
  // each name in two parts, as this file is a test too
  let (swift, kotlin) = (".temporary" + "Directory", "createTemp" + "Directory")
  let findings = testFolders(
    tests(
      swift: "import Foundation\nlet path = FileManager.default\(swift)",
      kotlin: "val dir = Files.\(kotlin)(\"vigil\")") + [
        // the packages' one way each, and what is no test
        RepositoryFile(
          path: "sdk/swift/Tests/VigilSDKTests/Support.swift", text: "FileManager.default\(swift)"),
        RepositoryFile(
          path: "sdk/swift-server/Tests/VigilServerTests/TestFolder.swift",
          text: "FileManager.default\(swift)"),
        RepositoryFile(
          path: "server/Sources/VigilHarness/Harness.swift", text: "FileManager.default\(swift)"),
        RepositoryFile(
          path: "sdk/swift/Tests/VigilSDKTests/A.swift", text: "let dir = try temporaryDirectory()"),
      ])
  func said(_ place: String, _ name: String, _ mend: String) -> Finding {
    Finding(
      place: place,
      message:
        "\(name) in a test, whose files may stay in the temporary folder after it: make them in a folder of the "
        + "test's own, deleted at its end. Write \(mend)")
  }
  let ofJUnit =
    "`import org.junit.Rule`, `import org.junit.rules.TemporaryFolder`, in the class `@get:Rule val folder: TemporaryFolder = "
    + "TemporaryFolder.builder().assureDeletion().build()`, and `folder.root` in the test"
  #expect(
    findings == [
      said(
        "server/Tests/StoreTests/StoreTests.swift:2", swift,
        "`import VigilHarness`, `try await withFolder { folder in … }` in the test, and \"VigilHarness\" among the "
          + "dependencies of StoreTests in server/Package.swift"),
      said(
        "checks/Tests/ATests/A.swift:2", swift,
        "`import TestFolder`, `try withFolder { folder in … }` in the test, and \"TestFolder\" among the dependencies "
          + "of ATests in checks/Package.swift"),
      said(
        "sdk/swift/Tests/VigilSDKTests/BatchQueueTests.swift:2", swift,
        "`@Test(.ownFolder)` before the test's `func` and `let folder = try temporaryDirectory()` in it, both of the "
          + "target's own Support.swift"),
      said(
        "sdk/swift-server/Tests/VigilServerTests/QueueTests.swift:2", swift,
        "`try withFolder { folder in … }` in the test, and, where the package has none yet, that function in "
          + "sdk/swift-server/Tests/VigilServerTests/TestFolder.swift, the one file there that may take the temporary "
          + "folder: a copy of checks/Sources/TestFolder/TestFolder.swift without its two `public`"),
      said("sdk/android/src/test/java/vigil/sdk/ATest.kt:1", kotlin, ofJUnit),
      said("e2e/trace/vigil/sdk/TraceTest.kt:1", kotlin, ofJUnit),
    ])
}

@Test func eachNameOfTheTemporaryFolderIsRefused() {
  for name in [".temporary" + "Directory", "NSTemporary" + "Directory", "mkd" + "temp"] {
    let places = testFolders(tests(swift: name, kotlin: "")).map(\.place)
    #expect(places.count == 4, "\(name): \(places)")
  }
  for name in [
    "createTemp" + "Directory", "createTemp" + "File", "createTemp" + "Dir(", "java.io.tmp" + "dir",
    "TemporaryFolder" + "()",
  ] {
    let places = testFolders(tests(swift: "", kotlin: name)).map(\.place)
    #expect(places.count == 2, "\(name): \(places)")
  }
}

@Test func theCheckOfTheTestsFoldersSaysWhichTestsItDidNotRead() {
  let all = tests(swift: "", kotlin: "")
  #expect(testFolders(all) == [])
  let places = [
    "server/Tests/", "checks/Tests/", "sdk/swift/Tests/", "sdk/swift-server/Tests/",
    "sdk/android/src/test/", "e2e/trace/",
  ]
  #expect(testFolders([]).map(\.place) == places)
  for (index, place) in places.enumerated() {
    var others = all
    others.remove(at: index)
    #expect(testFolders(others).map(\.place) == [place])
  }
}

/// java.io.File says that it deleted nothing by a false. The check is one of those the gate runs.
@Test func aFileCallWhoseFailureNobodyReadsIsRefused() async {
  let folder = "sdk/android/src/main/java/vigil/sdk/"
  let text = """
    fun f(a: java.io.File) { a.delete() }
    // a.delete() in a comment, and "a.mkdirs()" in a text, call nothing
    val text = "a.mkdirs()"
    val names = dir.listFiles { f -> f.isFile }.orEmpty()
    files.forEach(File::delete)
    deleteOrThrow(a)
    val list = queue.listed()
    val all = page.list
    show(page.list, page.list)
    val found = dir.list()
    val lists = dirs.map(File::list)
    """
  func lines(in path: String) async -> [String] {
    await check([RepositoryFile(path: path, text: text)])
      .filter { $0.message.contains("a failure of the disk") }.map(\.place)
  }
  let queue = folder + "BatchQueue.kt"
  #expect(await lines(in: queue) == [1, 4, 5, 10, 11].map { "\(queue):\($0)" })
  #expect(await lines(in: folder + "Files.kt") == [])
  #expect(await lines(in: "sdk/android/src/test/java/vigil/sdk/BatchQueueTest.kt") == [])
}
