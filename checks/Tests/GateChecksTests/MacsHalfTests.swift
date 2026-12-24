import Testing

@testable import GateChecks

private func gate(_ checks: String = "") -> RepositoryFile {
  RepositoryFile(
    path: "one-gate.json",
    text: """
      {"parts": [{"part": "server", "checks": [\(checks)], "steps": [
        {"step": "tests-on-linux", "swift-test": {"package": "server"}},
        {"step": "tests-on-macos", "swift-test": {"package": "server", "targets": ["MacTests"]}}]}]}
      """)
}

/// The lines of the tests that are refused in `text`.
private func refused(_ text: String, at path: String = "server/Tests/StoreTests/A.swift")
  -> [String]
{
  testsThatRunNowhere([gate(), RepositoryFile(path: path, text: text)]).map(\.place)
    .map { $0.replacing("\(path):", with: "") }
}

@Test(arguments: [
  "#if os(macOS)", "#if canImport(Darwin)", "#if !os(Linux)", "#if !canImport(Glibc)",
  "#if os(macOS) && DEBUG", "#if os(macOS) || os(iOS)", "#if os(Linux)\n#else",
  "#if canImport(Glibc)\n#elseif DEBUG",
  "#if DEBUG\n#if os(macOS)\n#endif\n#elseif canImport(Darwin)",
  "#if canImport(MetricKit)", "#if (os(macOS))", "#if targetEnvironment(simulator)",
  // what Linux may meet is not worked out
  "#if DEBUG", "#if canImport(Glibc)", "#if os(macOS)\n#else", "#if os(macOS) || os(Linux)",
  "#if DEBUG\n#elseif os(Linux)",
])
func aTestUnderAnotherConditionThanLinuxsIsRefusedWhereMacOSRunsNone(_ condition: String) {
  let text = "\(condition)\n@Test func a() {}\n#endif"
  let line = condition.split(separator: "\n").count + 1
  #expect(refused(text) == ["\(line)"])
  #expect(refused(text, at: "checks/Tests/GateChecksTests/A.swift") == ["\(line)"])
  // a suite's too, beside another attribute
  let suite =
    "\(condition)\n@Suite struct S {\n@Test(.serialized)\n@MainActor func a() {}\n}\n#endif"
  #expect(refused(suite) == ["\(line + 1)"])
  // its attribute alone, without which its function is no test
  let attribute = "\(condition)\n@Test\n#endif\nfunc a() {}"
  #expect(refused(attribute) == ["\(line)"])
  #expect(refused(text, at: "server/Tests/MacTests/A.swift") == [])
  #expect(refused(text, at: "sdk/swift/Tests/VigilSDKTests/A.swift") == [])
}

@Test func linuxsTestsAndWhatIsNoTestStand() {
  let test = "@Test func a() {}"
  for text in [
    test, "#if os(Linux)\n\(test)\n#endif", "#if os(Linux)\n\(test)\n#else\nfunc b() {}\n#endif",
    "#if os(Linux)\n#if os(Linux)\n\(test)\n#endif\n#endif",
    "#if os(Linux)\n@Test\n#endif\nfunc a() {}",
    "#if os(macOS)\n@MainActor\n#endif\n@Test func a() {}",
    "#if os(macOS)\n@MainActor\n#endif\nfunc a() {}",
  ] {
    #expect(refused(text) == [], "\(text)")
  }
  let within = "#if os(Linux)\n#if DEBUG\n\(test)\n#endif\n#endif"
  #expect(refused(within) == ["3"])
  #expect(refused("#if os(macOS)\nfunc helper() {}\n#endif\n@Test func a() {}") == [])
}

@Test func aTestsRefusalNamesItWhereverItsConditionStands() {
  for text in ["#if DEBUG\n@Test func a() {}\n#endif", "#if DEBUG\n@Test\n#endif\nfunc a() {}"] {
    let found = testsThatRunNowhere([
      gate(), RepositoryFile(path: "server/Tests/StoreTests/A.swift", text: text),
    ])
    #expect(found.map { $0.message.hasPrefix("a stands under") } == [true], "\(found)")
  }
}

@Test func aGateWithNoTargetsOfTheMacIsRefusedAndNotTakenForNone() {
  let none = RepositoryFile(path: "one-gate.json", text: #"{"parts": []}"#)
  #expect(testsThatRunNowhere([none]).map(\.place) == ["one-gate.json"])
  #expect(testsThatRunNowhere([]).map(\.place) == ["one-gate.json"])
  #expect(buildOfTheIOSApp([none]).map(\.place) == ["one-gate.json"])
}

@Test func theLinesThatBuildTheIOSAppAreTheGates() {
  let path = "server/Tests/MacAcceptanceTests/IOSEndToEndTests.swift"
  let checks = gate(
    #"""
    {"in": "e2e/ios", "run": ["sh", "-c", "mkdir -p b && touch b/x"]}, {"run": ["other"]},
    {"in": "e2e/ios", "run": ["build", "-for", "iOS Simulator"]}
    """#)
  func findings(_ lines: [String]) -> [String] {
    buildOfTheIOSApp([
      checks, RepositoryFile(path: path, text: lines.joined(separator: "\n")),
    ]).map(\.place)
  }
  let (first, second) = ("  mkdir -p b && touch b/x", "  build -for 'iOS Simulator'")
  #expect(findings(["cd e2e/ios", first, second]) == [])
  #expect(findings([second, first]) == [path])
  #expect(findings([first]) == [path])
  #expect(findings([first, "  build -for other", second]) == [path])
  #expect(findings([first, "  build -for 'iOS'"]) == [path])
}
