import Testing

@testable import GateChecks

private let held = SharedValue(
  what: "how long a rate is held", why: "a batch is refused",
  places: [
    .init(path: "a.kt", written: .constant("RATE_HELD_MS", unit: 1_000)),
    .init(path: "b.swift", written: .constant("rateHeldFor", unit: 1)),
    .init(path: "c.gradle", written: .text(#"held (\d+)"#)),
  ])

private func files(kotlin: String, swift: String, gradle: String) -> [RepositoryFile] {
  [
    RepositoryFile(path: "a.kt", text: kotlin), RepositoryFile(path: "b.swift", text: swift),
    RepositoryFile(path: "c.gradle", text: gradle),
  ]
}

private let kotlinFile = """
  internal const val MAX_AGE_MS = 24 * 60 * 60 * 1000L
  internal const val RATE_HELD_MS = 2 * MAX_AGE_MS
  """
private let swiftFile = """
  struct Kept {
    static let rateHeldFor: Int64 = 2 * 24 * 3_600 * 1_000_000
    func kept() { let rateHeldFor = read() }
  }
  """

/// Two languages write one value in their own units and through constants of their own, and it is compared as one.
@Test func aValueTwoFilesWriteIsComparedAsOne() {
  func said(
    kotlin: String = kotlinFile, swift: String = swiftFile, gradle: String = "held 172800000000"
  ) -> [Finding] {
    sharedValueChecks(files(kotlin: kotlin, swift: swift, gradle: gradle), values: [held])
  }
  #expect(said() == [])
  let changed = said(kotlin: kotlinFile.replacing("2 * MAX", with: "3 * MAX"))
  #expect(changed.map(\.place) == ["a.kt:2"])
  #expect(
    changed.first?.message
      == "how long a rate is held is not one value: 259200000000 in a.kt:2, 172800000000 in b.swift:2, "
      + "172800000000 in c.gradle:1. Write one in each, as a batch is refused")
  // the same file may write it twice
  #expect(said(gradle: "held 172800000000\nheld 1").map(\.place) == ["a.kt:2"])
  #expect(said(swift: "let rateHeldFor = days(2)").map(\.place) == ["b.swift"])
  #expect(said(swift: "let rateHeldFor = 1\nlet rateHeldFor = 2").map(\.place) == ["b.swift"])
  #expect(said(gradle: "").map(\.place) == ["c.gradle"])
}

@Test func aShiftAndAStringAreReadAsEachLanguageWritesThem() {
  func said(_ kotlin: String, _ swift: String) -> Int {
    sharedValueChecks(
      [RepositoryFile(path: "a.kt", text: kotlin), RepositoryFile(path: "b.swift", text: swift)],
      values: [
        SharedValue(
          what: "it", why: "it is one",
          places: [
            .init(path: "a.kt", written: .constant("CAP", unit: 1)),
            .init(path: "b.swift", written: .constant("cap", unit: 1)),
          ])
      ]
    ).count
  }
  #expect(said("const val CAP = 5L shl 20", "public let cap = 5 << 20") == 0)
  #expect(said("const val CAP = 5L shl 20", "public let cap = 4 << 20") == 1)
  #expect(said("const val CAP = 5L shl 20", "public let cap = 5 * 1_048_576") == 0)
  // a constant that names itself through another has no value to read, which each file's place says
  #expect(said("const val CAP = LIMIT\nconst val LIMIT = CAP", "public let cap = 5") == 1)
  #expect(said("const val CAP = 60 * 60L", "let cap: Duration = .seconds(60 * 60)") == 0)
  #expect(said("const val CAP = 60 * 60L", "let cap: Duration = .milliseconds(60 * 60)") == 1)
  #expect(said("const val CAP = \"not ended\"", "static let cap = \"not ended\"") == 0)
  #expect(said("const val CAP = \"not ended\"", "static let cap = \"ended\"") == 1)
}

/// A library that pins an exact version refuses every server that has another, so the SDK gives a floor, and the floor is
/// what the server runs it on.
@Test func theServersSDKsFloorIsTheServersOwnVersion() {
  func findings(sdk: String, root: String = "from: \"2.106.0\"") -> [Finding] {
    let url = "https://github.com/apple/swift-nio.git"
    return sharedValueChecks(
      [
        RepositoryFile(
          path: "server/Package.swift", text: ".package(url: \"\(url)\", exact: \"2.106.0\"),"),
        RepositoryFile(
          path: "sdk/swift-server/Package.swift", text: ".package(url: \"\(url)\", \(sdk)),"),
        RepositoryFile(path: "Package.swift", text: ".package(url: \"\(url)\", \(root)),"),
      ], values: [sdkFloor("swift-nio")])
  }
  func said(sdk: String) -> [String] { findings(sdk: sdk).map(\.place) }
  #expect(said(sdk: "from: \"2.106.0\"") == [])
  #expect(said(sdk: "from: \"2.107.0\"") == ["server/Package.swift:1"])
  // the package a server takes the SDK by asks for the same
  #expect(
    findings(sdk: "from: \"2.106.0\"", root: "from: \"2.105.0\"").map(\.place) == [
      "server/Package.swift:1"
    ])
  #expect(
    findings(sdk: "from: \"2.106.0\"", root: "exact: \"2.106.0\"").map(\.place) == ["Package.swift"]
  )
  let exact = findings(sdk: "exact: \"2.106.0\"")
  #expect(exact.map(\.place) == ["sdk/swift-server/Package.swift"])
  #expect(
    exact.first?.message
      == "asks for no swift-nio by a floor: write `from: \"2.106.0\"` there, the version server/Package.swift pins. An "
      + "`exact:` refuses every server that has another version, and any other range is no floor the server's acceptance "
      + "tests ran the SDK on")
}

/// DESIGN.md is what a server's builder has before SwiftPM refuses anything.
@Test func aServersBuilderIsToldWhatTheRootsPackageAsksFor() throws {
  func findings(design: String) throws -> [Finding] {
    let files = [
      "Package.swift": "// swift-tools-version: 6.2\nplatforms: [.iOS(.v18), .macOS(.v15)],",
      "DESIGN.md": design,
    ]
    return try shared("the oldest macOS VigilServer is built for", files)
      + shared("the oldest Swift the root's package is built by", files)
  }
  #expect(try findings(design: "Swift 6.2 or later, `platforms: [.macOS(.v15)]`") == [])
  #expect(try findings(design: "Swift 6.2 or later, `platforms: [.macOS(.v14)]`").count == 1)
  #expect(try findings(design: "Swift 6.1 or later, `platforms: [.macOS(.v15)]`").count == 1)
  #expect(try findings(design: "Swift, on a Mac").map(\.place) == ["DESIGN.md", "DESIGN.md"])
}

/// One added to the packages the SDK may take is compared with no word more.
@Test func eachPackageTheServersSDKTakesHasItsFloorCompared() {
  let compared = sharedValues.map(\.what)
  let taken = serverSDKPackages.filter { $0.source.hasPrefix("https:") }.map(\.name)
  #expect(taken.contains("swift-nio"))
  for package in taken {
    #expect(compared.contains("the oldest \(package) the servers' SDK takes"))
  }
}

/// The values `sharedValues` compares under `what`, over the texts that hold them.
private func shared(_ what: String, _ files: [String: String]) throws -> [Finding] {
  let value = try #require(
    sharedValues.first { $0.what == what }, "sharedValues holds no \(what)")
  return sharedValueChecks(
    files.map { RepositoryFile(path: $0.key, text: $0.value) }, values: [value])
}

/// The servers' SDK refuses at its start the names vigil refuses, by values of its own.
@Test func aServersNameIsOfOneAlphabetInVigilAndItsSDK() throws {
  for (what, name) in [
    ("what a service's name begins with", "nameFirst"),
    ("what follows in a service's name", "nameRest"),
  ] {
    func said(_ sdks: String) throws -> Int {
      try shared(
        what,
        [
          "server/Sources/Domain/Text.swift": "public let \(name) = \"abc\"",
          "sdk/swift-server/Sources/VigilServer/Limits.swift": "let \(name) = \"\(sdks)\"",
        ]
      ).count
    }
    #expect(try said("abc") == 0)
    #expect(try said("abcd") == 1)
  }
}

/// The calls' own comments are where an SDK's writer reads which rates there are.
@Test func theLeastRateIsOneInVigilAndInTheCommentsOfItsCalls() throws {
  func said(_ vigils: String, _ apps: String, _ servers: String) throws -> [String] {
    try shared(
      "the least rate a service samples at",
      [
        "server/Sources/Domain/Service.swift": "  public static let least = \(vigils)",
        "sdk/swift/Schema/v1/Batches.swift":
          "  /// The share, from \(apps) (one in a million) to 1.\n  var rate: Double",
        "sdk/swift/Schema/server-v1/Batches.swift":
          "  /// The share of the traces, from \(servers) (one in a\n  /// million) to 1.\n  var rate: Double",
      ]
    ).map(\.message)
  }
  #expect(try said("0.000001", "0.000001", "0.000001") == [])
  for changed in [
    ("0.00001", "0.000001", "0.000001"), ("0.000001", "0.00001", "0.000001"),
    ("0.000001", "0.000001", "0.00001"),
  ] {
    let words = try said(changed.0, changed.1, changed.2)
    #expect(words.count == 1)
    #expect(
      words.first?.hasPrefix("the least rate a service samples at is not one value: ") == true,
      "\(words)")
  }
}

/// A platform added to one alone is a name the other takes for a server's, on whatever line its case stands.
@Test func theAppsPlatformsAreOneSetInVigilAndItsServersSDK() throws {
  func said(_ domains: String, _ sdks: String) throws -> [String] {
    try shared(
      "the apps' services",
      [
        "server/Sources/Domain/Service.swift":
          "enum ServiceKind { case app }\npublic enum AppPlatform: String {\n\(domains)\n}",
        "sdk/swift-server/Sources/VigilServer/Vigil.swift":
          "private enum AppPlatform: String {\n\(sdks)\n}",
      ]
    ).map(\.message)
  }
  #expect(try said("  case ios, android", "  case ios, android") == [])
  #expect(try said("  case ios, android", "  case android\n  /// Apple's\n  case ios") == [])
  #expect(try said("  case ios, android\n  case web", "  case ios, android").count == 1)
  let added = try said("  case ios, android", "  case ios, android\n  case web")
  #expect(
    added.first?.hasPrefix("the apps' services is not one value: android, ios in ") == true,
    "\(added)")
  #expect(try said("  case ios, android", "").count == 1)
}

/// One query reads both platforms' lines of the SDK's own, so their words are one.
@Test func aLineOneSDKWordsOtherwiseIsRefused() {
  func said(
    _ kotlin: String, _ swift: String,
    alone: LinesOfOneSDK = LinesOfOneSDK(),
    server: String = #""vigil.queue status=full dropped_lines=\(lines) dropped_starts=\(starts)""#
  ) -> [String] {
    sdkLines(
      [
        RepositoryFile(path: "sdk/android/src/main/java/vigil/sdk/Recorder.kt", text: kotlin),
        RepositoryFile(path: "sdk/swift/Sources/VigilSDK/Recorder.swift", text: swift),
        RepositoryFile(path: "sdk/swift-server/Sources/VigilServer/Queue.swift", text: server),
      ], alone: alone
    ).map(\.place)
  }
  let kotlin = #"""
    "vigil.queue status=full dropped_lines=${dropped.lines} " +
        "dropped_starts=$starts",
    """#
  let swift = #"""
    "vigil.queue status=full dropped_lines=\(dropped.lines) "
      + "dropped_starts=\(dropped.starts)"
    """#
  #expect(said(kotlin, swift) == [])
  #expect(
    said(kotlin.replacing("dropped_starts", with: "starts"), swift) == ["sdk"],
    "a server's line is in the words of one of the apps' SDKs")
  #expect(said(kotlin, swift + "\n\"vigil.send status=refused reason=\\(reason)\"") == ["sdk"])
  #expect(said(kotlin, "") == ["sdk"])
  // a server's SDK logs a part of theirs, in their words
  #expect(said(kotlin, swift, server: "") == ["sdk/swift-server"])
  #expect(
    said(kotlin, swift, server: #""vigil.queue status=full dropped=\(lines)""#) == [
      "sdk/swift-server"
    ])
  // a third literal, and an interpolation with a call in it
  let long = #"""
    "vigil.send status=refused " + "reason=${reason.take(10)} " + "retry=no"
    """#
  let called = #"""
    "vigil.send status=refused " + "reason=\(cut(reason, to: 10)) " + "retry=no"
    """#
  #expect(said(kotlin + long, swift + called) == [])
  #expect(said(kotlin + long, swift + called.replacing("retry", with: "again")) == ["sdk"])
  // a line said to be one SDK's is refused once it is not
  let refused = LinesOfOneSDK(ios: ["vigil.send status=refused reason=*"])
  let swiftRefuses = swift + "\n\"vigil.send status=refused reason=\\(reason)\""
  #expect(said(kotlin, swiftRefuses, alone: refused) == [])
  #expect(said(kotlin, swift, alone: refused) == ["sdk"])
  #expect(
    said(kotlin + "\n\"vigil.send status=refused reason=$reason\"", swiftRefuses, alone: refused)
      == ["sdk"])
}

/// A number beside a constant's name is a second place for its value.
@Test func aConstantsValueInADocumentIsRefused() {
  let declared = """
    public let keptDays = Sampled(records: 30)
    let waits: [Int] = [1, 5]
    enum Page {
      static let maxRows: Int = 50
      func version() {
        let version = 5
        let pending = rows.filter { $0.isPending }
      }
    }
    """
  func said(
    _ spec: String, code: String = declared, without: String? = nil, runbook: String = ""
  ) -> [String] {
    constantsInDocuments(
      [
        RepositoryFile(path: "server/Sources/Domain/Keeping.swift", text: code),
        RepositoryFile(path: "server/SPEC.md", text: spec + "\n## 8. Tests\n### 6.1 Ids"),
      ]
        + ["RUNBOOK.md", "DESIGN.md", "README.md"].filter { $0 != without }.map {
          RepositoryFile(path: $0, text: $0 == "RUNBOOK.md" ? runbook : "")
        }
    ).map(\.place)
  }
  #expect(said("", runbook: "`keptDays` (30 days)") == ["RUNBOOK.md:1"])
  for right in [
    "kept `keptDays` (a guess), 6.3's rule; 30 days of `other` (5), `maxRows` rows",
    "read whole, `keptDays` (6.1), and `maxRows`, 3 of them",
    "answered 400 past the limit (`maxRows`)",
    "Below Android 11 the list is bounded (`maxRows`)", "a DWARF 64 unit whose `version` is 5",
    "its 503, `pending` copies",
    "`keptDays` (server/SPEC.md 6.1), and `maxRows` (server/Sources/Domain/Keeping.swift), 3 of them",
  ] {
    #expect(said(right) == [], "\(right)")
  }
  for written in [
    "kept `keptDays` (30 days)", "`keptDays` = 30", "`keptDays` is 30 days",
    "kept 30 days (`keptDays`)", "longer than 30 days, `keptDays`",
    "a page of 50 findings\n(`maxRows`)",
    "`keptDays` (about 30 days)", "kept `keptDays`, 30 days, and", "its 30 days `keptDays`",
    "at most three open (`maxRows`)", "`waits` = 1",
    "the most is `keptDays` (server/Sources/Domain/Keeping.swift), 30 days, for",
    "`keptDays`\n(server/Sources/Domain/Keeping.swift) is 30 days", "`waits` (Keeping.swift) (1)",
    "`keptDays` (server/Sources/Domain/Keeping.swift, 30 days)",
  ] {
    #expect(said(written) == ["server/SPEC.md:1"], "\(written)")
  }
  #expect(said("", without: "DESIGN.md") == ["DESIGN.md"])
  #expect(constantsInDocuments([]).map(\.place) == ["git ls-files"])
}
