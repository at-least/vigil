import Testing

@testable import GateChecks

/// The names a text is said to point at.
private func names(_ pointers: [(line: Int, text: String)]) -> [String] {
  pointers.map(\.text)
}

@Test func aPathUnderTheRepositorysFoldersIsAPointer() {
  let text = """
    run scripts/release-build.sh. See (server/Sources/Store/) and `e2e/android/release.sh`,
    .githooks/prepare-commit-msg, sdk/swift/Package.swift's targets, cmd/vigil and internal/db.
    """
  #expect(
    names(pathPointers(in: Array(text.utf8))) == [
      "scripts/release-build.sh", "server/Sources/Store", "e2e/android/release.sh",
      ".githooks/prepare-commit-msg", "sdk/swift/Package.swift", "cmd/vigil", "internal/db",
    ])
  #expect(pathPointers(in: Array(text.utf8)).map(\.line) == [1, 1, 1, 2, 2, 2, 2])
}

@Test func aPathUnderTheChecksDebianGitHubsOrTheGoneGatesFolderIsAPointer() {
  let text =
    "checks/Package.swift, Gate/Dockerfile, debian/section.sh and .github/workflows/gate.yml; not OneGate/Sources"
  #expect(
    names(pathPointers(in: Array(text.utf8))) == [
      "checks/Package.swift", "Gate/Dockerfile", "debian/section.sh", ".github/workflows/gate.yml",
    ])
}

@Test func aGlobAPlaceholderABuildProductAndAnotherRootsPathAreNoPointers() {
  let text = """
    server/Sources/*/Main.swift, server/testdata/{a,b}.txt, server/Tests/<target>/, scripts/$name.sh,
    server/Sources/DebugInfo/…, server/.build/debug/vigil, ~/projects/other/scripts/run.sh,
    https://example.com/server/x, github.com/at-least/vigil/internal/db, observer/x, a/b/c, server /x
    """
  #expect(names(pathPointers(in: Array(text.utf8))) == [])
}

@Test func aDocumentInCapitalsIsAPointer() {
  let text =
    "README.md, (DESIGN.md), THIRD_PARTY_NOTICES.md and NO_SUCH.md; not server/SPEC.md, a.md, Readme.md"
  #expect(
    names(documentPointers(in: Array(text.utf8))) == [
      "README.md", "DESIGN.md", "THIRD_PARTY_NOTICES.md", "NO_SUCH.md",
    ])
}

private let spec = """
  ## 9. Not in this server

  Tests: `notInSectionTen`.

  ## 10. Build order

  A stage names the tests that hold it, as `thisOneIsBeforeAnyList` is not.

  1. **The readers.** Merge. Depends on 0. Tests: the recorded answers, `swift test`, `aReaderIsBounded`,
     `Store.write`, `start`, `aSecondLineIsRead` and `-gz=zstd`; `tsc
     --noEmit` runs, then `aKotlinTestIsFound`.
  2. **The gate.** Its `notATestName` checks.
     Depends on 1. Tests: a planted case of each, `noSuchTestIsWritten`.

  ## 11. After

  Tests: `afterSectionTen`.
  """

@Test func theTestsSectionTenNamesAreRead() {
  #expect(
    names(testPointers(in: spec)) == [
      "aReaderIsBounded", "aSecondLineIsRead", "aKotlinTestIsFound", "noSuchTestIsWritten",
    ])
  #expect(testPointers(in: spec).map(\.line) == [9, 10, 11, 13])
}

/// What the planted repository's SPEC names of a stage not built yet: the check's own list empties as stages are
/// built, and these stand whatever it holds.
private let planted: [Unbuilt] = [
  ("server/later-tests", "stage 99, a later stage"),
  ("aLaterStageIsTested", "stage 99, a later stage"),
]

private func danglingPointers(_ files: [RepositoryFile]) -> [Finding] {
  danglingPointers(files, unbuilt: planted)
}

/// A repository whose texts point only at what exists, each text the check must read among them.
private func repository() -> [RepositoryFile] {
  let texts = pointerTextsRead.filter { $0 != specPath }.map {
    RepositoryFile(path: $0, text: "// see README.md and scripts/release-build.sh\n")
  }
  let unbuilt = planted.map { "`\($0.pointer)`" }.joined(separator: ", ")
  let tests = [
    RepositoryFile(
      path: "server/Tests/DebugInfoTests/ReaderTests.swift",
      text:
        "@Test func aReaderIsBounded() {}\n  @Test(.enabled(if: isLab))\n  func aSecondLineIsRead() {}\n"
    ),
    RepositoryFile(
      path: "sdk/android/src/test/java/vigil/sdk/QueueTest.kt",
      text: "class QueueTest {\n    @Test\n    fun aKotlinTestIsFound() {}\n}\n"),
    RepositoryFile(
      path: "checks/Tests/GateChecksTests/GateTests.swift",
      text: "@Test func noSuchTestIsWritten() {}\n"),
  ]
  return texts + tests + [
    RepositoryFile(path: specPath, text: spec + "\n## 10. More\n\nTests: \(unbuilt).\n")
  ]
}

@Test func textsThatPointAtWhatExistsPass() {
  #expect(danglingPointers(repository()) == [])
}

@Test func aDanglingPathDocumentAndTestAreRefused() {
  let files =
    repository().map {
      // a test's planted source is no test
      $0.path.hasSuffix("GateTests.swift")
        ? RepositoryFile(path: $0.path, text: "let planted = \"\($0.text)\"") : $0
    } + [
      RepositoryFile(
        path: "RUNBOOK.md", text: "first\nrun scripts/no-such.sh, then read OPERATIONS.md\n"),
      RepositoryFile(path: "deploy/unit.service", text: "ExecStart=server/Sources/Gone/Main.swift"),
      RepositoryFile(
        path: "server/Sources/Domain/Ids.swift",
        text:
          "let path = \"internal/gone\"\n  // as internal/gone/ids.go did\n/// See NOWHERE.md.\n"),
      RepositoryFile(path: "sdk/android/src/main/A.kt", text: "// internal/gone"),
      RepositoryFile(path: "server/testdata/src/A.swift", text: "// internal/gone"),
      RepositoryFile(path: "docs/notes.md", text: "internal/gone"),
    ]
  #expect(
    danglingPointers(files) == [
      Finding(
        place: "server/SPEC.md:13",
        message:
          "names the test noSuchTestIsWritten, which does not exist: name a test function as it is "
          + "written (a Swift `@Test func` under server/Tests, checks/Tests, sdk/swift/Tests or sdk/swift-server/Tests, a Kotlin "
          + "`fun` under sdk/android/src/test), or write the test"),
      Finding(
        place: "RUNBOOK.md:2",
        message:
          "names the path scripts/no-such.sh, which does not exist: correct the path, or the text if what "
          + "it named is gone"),
      Finding(
        place: "RUNBOOK.md:2",
        message:
          "names the document OPERATIONS.md, which does not exist: name a document of the repository's "
          + "root, or server/SPEC.md by its path"),
      Finding(
        place: "deploy/unit.service:1",
        message:
          "names the path server/Sources/Gone/Main.swift, which does not exist: correct the path, or the "
          + "text if what it named is gone"),
      Finding(
        place: "server/Sources/Domain/Ids.swift:2",
        message:
          "names the path internal/gone/ids.go, which does not exist: correct the path, or the text if "
          + "what it named is gone"),
      Finding(
        place: "server/Sources/Domain/Ids.swift:3",
        message:
          "names the document NOWHERE.md, which does not exist: name a document of the repository's root, "
          + "or server/SPEC.md by its path"),
    ])
}

@Test func whatAStageNotBuiltYetIsLetNameLeavesTheListOnceItExists() {
  let built = RepositoryFile(path: "server/later-tests/package.json", text: "{}")
  #expect(
    danglingPointers(repository() + [built]).map(\.message) == [
      "server/later-tests is let dangle until stage 99, a later stage and exists now: remove it from notYetBuilt in "
        + "checks/Sources/GateChecks/Pointers.swift"
    ])
  let test = RepositoryFile(
    path: "server/Tests/AcceptanceTests/LaterTests.swift",
    text: "@Test func aLaterStageIsTested() {}")
  #expect(
    danglingPointers(repository() + [test]).map(\.message) == [
      "aLaterStageIsTested is let dangle until stage 99, a later stage and exists now: remove it from "
        + "notYetBuilt in checks/Sources/GateChecks/Pointers.swift"
    ])
  let unnamed = repository().map {
    $0.path == specPath ? RepositoryFile(path: specPath, text: spec) : $0
  }
  #expect(
    danglingPointers(unnamed).first?.message
      == "server/later-tests is let dangle until stage 99, a later stage and no text names it: remove it from "
      + "notYetBuilt in checks/Sources/GateChecks/Pointers.swift")
  #expect(danglingPointers(unnamed).count == planted.count)
}

@Test func theCheckOfPointersSaysWhatItDidNotRead() {
  let files = repository().filter { $0.path != "deploy/vigil.service" }
  #expect(danglingPointers(files).map(\.place) == ["deploy/vigil.service"])
  let noTests = repository().map {
    $0.path == specPath
      ? RepositoryFile(path: specPath, text: $0.text.replacing("## 10. ", with: "## 12. ")) : $0
  }
  #expect(danglingPointers(noTests).first?.place == specPath)
  #expect(
    danglingPointers(noTests).first?.message.hasPrefix(
      "names no test in a `Tests:` list under `## 10. `")
      == true)
}

/// A backtick with a combining mark after it, or a letter that joins it before one, still opens or ends a name.
@Test func aTestIsNamedInBackticksWhateverIsCombinedWithThem() {
  for said in ["`aTestThatIsNot`\u{301}", "\u{D4E}`aTestThatIsNot`"] {
    let named = repository().map {
      $0.path == specPath
        ? RepositoryFile(
          path: specPath, text: $0.text.replacing("`noSuchTestIsWritten`", with: said)) : $0
    }
    #expect(
      danglingPointers(named).contains { $0.message.contains("aTestThatIsNot") }, "\(said)")
  }
}

/// The refusal of a hazard's number gives a search that finds each text naming the hazard, among others too, and not one
/// whose number only holds this one.
@Test func theSearchForAHazardsTextsFindsItAmongOthers() throws {
  let text = "## 7. Hazards\n1. **A hazard.** One.\n5. **A hazard.** Another."
  let message = try #require(
    hazardNumbers([RepositoryFile(path: "server/SPEC.md", text: text)], gone: goneHazards).first?
      .message)
  let pattern = try #require(message.firstMatch(of: #/`git grep -iE '(.+?)'`/#)?.output.1)
  let search = try Regex(String(pattern)).ignoresCase()
  func finds(_ text: String) -> Bool { text.contains(search) }
  #expect(finds("Hazard 5 of server/SPEC.md"))
  #expect(finds("section 7 (hazards 2 and 5)"))
  #expect(!finds("section 7 (hazards 2 and 15)"))
}

/// Two hazards of one number come of a merge with no conflict, each side having added the next one.
@Test func aHazardNumberedTwiceOrOutOfOrderIsRefused() {
  func places(_ numbers: [Int], gone: Set<Int> = [], heading: String = "## 7. Hazards") -> [String]
  {
    let hazards = numbers.map { "\($0). **A hazard.** What it is." }.joined(separator: "\n")
    let text = "## 6. Rules\n9. **No hazard.**\n\(heading)\n\(hazards)\n## 8. Tests\n1. **None.**"
    return hazardNumbers([RepositoryFile(path: "server/SPEC.md", text: text)], gone: gone)
      .map(\.place)
  }
  #expect(places([1, 2, 3]) == [])
  #expect(places([1, 2, 2]) == ["server/SPEC.md:6"])
  #expect(places([1, 3]) == ["server/SPEC.md:5"])
  // the number of one that is gone is left out, and no other hazard has it
  #expect(places([1, 3], gone: [2]) == [])
  #expect(places([1, 2, 3], gone: [2]) == ["server/SPEC.md:5", "server/SPEC.md:6"])
  #expect(places([1, 2], heading: "## 9. Hazards") == ["server/SPEC.md"])
}
