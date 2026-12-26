// swift-tools-version: 6.2
// The vigil server, built from server/SPEC.md. Its own package: the root Package.swift is the SDKs, which an app and a
// server take by git URL.
import PackageDescription

let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

// The demanglers are built optimized in every configuration, so their depth bounds hold on the stack of the
// cooperative pool in the tests as in the server: SwiftDemangle's deepest accepted names take 16 to 32 MiB unoptimized.
// Each demangler's test theDeepestNamesDemangleOnA384KiBStack holds what they take optimized.
let optimized: [SwiftSetting] = [.unsafeFlags(["-O"])]

// The acceptance tests that need VigilSDK, which is Apple's alone (MetricKit, os), or a simulator. macOS alone builds and
// lists them. The repository's checks run on Linux and read them there: RunGateChecks has the manifest name the target by
// this variable, and builds nothing by it.
#if os(macOS)
  let namesTheMacsTarget = true
#else
  let namesTheMacsTarget = Context.environment["VIGIL_NAMES_THE_MACS_TARGET"] != nil
#endif
let ofTheMac: [Target] = [
  .testTarget(
    name: "MacAcceptanceTests",
    dependencies: [
      "AcceptanceFixtures", "CraftedInputs", "VigilHarness",
      .product(name: "VigilWire", package: "swift"), .product(name: "VigilSDK", package: "swift"),
    ],
    swiftSettings: strict)
]

let package = Package(
  name: "vigil-server",
  platforms: [.macOS(.v26)],
  dependencies: [
    // zstd's own package, built from its C source on every platform, so no system libzstd is needed
    .package(url: "https://github.com/facebook/zstd.git", exact: "1.5.7"),
    // VigilWire, the batch's types, compiled by the Swift SDK and the server alike, and VigilWireServer, the
    // API's handler side, which HTTP alone takes; the same of the servers' API, VigilServerWire and VigilServerWireServer
    .package(path: "../sdk/swift"),
    // VigilServer, the servers' SDK, which TracedServer runs and the acceptance tests send by. A user's server takes it by
    // the root Package.swift, which this one cannot: both it and ../sdk/swift declare VigilWire and VigilServerWire, and
    // SwiftPM refuses two targets of one name in a graph
    .package(path: "../sdk/swift-server"),
    // the owner's SQLite package, which carries SQLite itself; only Store and its tests import it
    .package(url: "https://github.com/at-least/one-sqlite.git", exact: "0.27.0"),
    // Swift has no official HTTP server library; Hummingbird 2 on SwiftNIO, which the HTTP target imports, and
    // TracedServer, as a user's server does
    .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.29.0"),
    // the base of Hummingbird and AsyncHTTPClient, named for its types: HTTP takes its bytes, its addresses, times and
    // errors, and its channel's handlers, by which it bounds a body's time; Outbound an answer's head and bytes;
    // TracedServer its caller's address
    .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.0"),
    // NIO's own companion, already built for Hummingbird: the parts of a request and of an answer as they pass through a
    // connection, which HTTP's time of a body reads
    .package(url: "https://github.com/apple/swift-nio-extras.git", exact: "1.35.4"),
    // the types of Hummingbird's requests and answers, whose members HTTP reads
    .package(url: "https://github.com/apple/swift-http-types.git", exact: "1.8.0"),
    .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
    // the Swift Server Workgroup's client, the same on Linux and macOS; only the Outbound target imports it
    .package(url: "https://github.com/swift-server/async-http-client.git", exact: "1.37.1"),
    // SHA-256 of a token and of a diagnostic: Apple's package, already built for AsyncHTTPClient
    .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.2.0"),
    // the language's own logging API, through which Hummingbird and NIO log; Journal writes its records as JSON lines
    .package(url: "https://github.com/apple/swift-log.git", exact: "1.18.0"),
    // the language's own tracing API, which Hummingbird's TracingMiddleware makes its spans through: TracedServer gives it
    // the servers' SDK
    .package(url: "https://github.com/apple/swift-distributed-tracing.git", exact: "1.8.0"),
  ],
  targets: [
    .systemLibrary(
      name: "CZlib", providers: [.apt(["zlib1g-dev"])]),
    // what the binary says it was built from: a C macro carries a string from the build's environment, which no
    // Swift setting does, so a release is stamped without a tracked file edited
    .target(
      name: "CVersion",
      cSettings: [
        .define(
          "VIGIL_VERSION", to: "\"\(Context.environment["VIGIL_VERSION"] ?? "dev")\"")
      ]),
    // glibc's malloc_trim and mallopt, which Swift's Glibc module lacks; nothing on macOS
    .target(name: "CFreedMemory", swiftSettings: strict),
    .target(name: "Domain", swiftSettings: strict),
    .testTarget(
      name: "DomainTests",
      dependencies: ["Domain", .product(name: "VigilWire", package: "swift")],
      swiftSettings: strict),
    .target(
      name: "Store",
      dependencies: [
        "Domain", "MarkRuns", .product(name: "VigilWire", package: "swift"),
        .product(name: "OneSQLite", package: "one-sqlite"),
      ],
      swiftSettings: strict),
    .testTarget(
      name: "StoreTests",
      dependencies: [
        "Store", "Domain", "VigilHarness", .product(name: "OneSQLite", package: "one-sqlite"),
        .product(name: "OneSQLiteTesting", package: "one-sqlite"),
      ],
      swiftSettings: strict),
    .target(name: "Blobs", dependencies: ["Domain"], swiftSettings: strict),
    .testTarget(
      name: "BlobsTests", dependencies: ["Blobs", "Domain", "VigilHarness"], swiftSettings: strict),
    .target(
      name: "Outbound",
      dependencies: [
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
      ],
      swiftSettings: strict),
    .testTarget(
      name: "OutboundTests",
      dependencies: [
        "Outbound", .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
      ],
      swiftSettings: strict),
    .target(
      name: "Ingest",
      dependencies: [
        "Budget", "Domain", "MarkRuns", "Reports", .product(name: "VigilWire", package: "swift"),
        .product(name: "VigilServerWire", package: "swift"),
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: strict),
    .testTarget(
      name: "IngestTests",
      dependencies: [
        "Ingest", "Domain", "Reports", "CraftedInputs", "VigilHarness",
        .product(name: "VigilWire", package: "swift"),
        .product(name: "VigilServerWire", package: "swift"),
      ],
      swiftSettings: strict),
    .target(
      name: "Service",
      dependencies: [
        "AgentAnswers", "Budget", "CFreedMemory", "Store", "Blobs", "Ingest", "MarkRuns", "Reports",
        "Symbolicate", "Grouping", "Keep", "Verify",
        "Findings",
        "Setup", "Brief", "Domain",
        .product(name: "VigilWire", package: "swift"),
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: strict),
    // the writes of a call over a database of the test's own, which no target under Service makes and no answer shows
    .testTarget(
      name: "ServiceTests",
      dependencies: [
        "AgentAnswers", "Service", "Store", "Blobs", "Brief", "Findings", "Ingest", "Keep",
        "Reports",
        "Budget", "Domain", "Grouping", "Symbolicate", "Verify", "VigilHarness",
        .product(name: "VigilWire", package: "swift"),
        .product(name: "VigilServerWire", package: "swift"),
      ],
      swiftSettings: strict),
    .target(name: "Tools", dependencies: ["Domain", "Findings"], swiftSettings: strict),
    // the lines an agents' tool answers, written from values
    .target(
      name: "AgentAnswers", dependencies: ["Domain", "Findings", "Verify"], swiftSettings: strict),
    .testTarget(
      name: "AgentAnswersTests", dependencies: ["AgentAnswers", "Domain", "Findings"],
      swiftSettings: strict),
    .target(
      name: "Journal",
      dependencies: [
        "Domain",
        .product(name: "VigilWire", package: "swift"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: strict),
    .target(
      name: "HTTP",
      dependencies: [
        "AgentAnswers", "Service", "Ingest", "MarkRuns", "Retrace", "Symbolicate", "Setup",
        "Domain", "Tools", "Journal", "CZlib",
        .product(name: "Logging", package: "swift-log"),
        .product(name: "VigilWire", package: "swift"),
        .product(name: "VigilWireServer", package: "swift"),
        .product(name: "VigilServerWire", package: "swift"),
        .product(name: "VigilServerWireServer", package: "swift"),
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "HummingbirdCore", package: "hummingbird"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOHTTPTypes", package: "swift-nio-extras"),
      ],
      swiftSettings: strict),
    // what one connection, one count and one answer do, which no request to a running server shows by itself
    .testTarget(
      name: "HTTPTests",
      dependencies: [
        "HTTP", "AcceptanceFixtures", "Blobs", "Budget", "CraftedInputs", "Domain", "Ingest",
        "Journal", "Service", "Store", "Symbolicate", "Tools", "VigilHarness",
        .product(name: "VigilWire", package: "swift"),
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "HummingbirdCore", package: "hummingbird"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOEmbedded", package: "swift-nio"),
        .product(name: "NIOHTTPTypes", package: "swift-nio-extras"),
      ],
      swiftSettings: strict),
    .executableTarget(
      name: "vigil",
      dependencies: [
        "AgentAnswers", "HTTP", "Service", "Store", "Blobs", "Domain", "Tools", "Outbound",
        "Ingest", "Journal",
        "CVersion", "Verify",
        .product(name: "Logging", package: "swift-log"),
        .product(name: "VigilWire", package: "swift"),
        "Symbolicate",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      swiftSettings: strict),
    // the journal's lines that serve alone writes, encoded from values
    .testTarget(
      name: "VigilTests",
      dependencies: [
        "vigil", "Domain", "Ingest", "Journal", "Service", "Store", "Symbolicate",
        .product(name: "VigilWire", package: "swift"),
      ],
      swiftSettings: strict),
    // a server as a user's is, by Hummingbird and the servers' SDK, which the harness runs beside vigil
    .executableTarget(
      name: "TracedServer",
      dependencies: [
        .product(name: "VigilServer", package: "swift-server"),
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "Tracing", package: "swift-distributed-tracing"),
      ],
      swiftSettings: strict),
    .target(name: "VigilHarness", dependencies: ["Outbound", "CZlib"], swiftSettings: strict),
    // what the acceptance tests of each target send to a server, ask it and wait for
    .target(
      name: "AcceptanceFixtures",
      dependencies: ["VigilHarness", .product(name: "VigilWire", package: "swift")],
      swiftSettings: strict),
    .testTarget(name: "HarnessTests", dependencies: ["VigilHarness"], swiftSettings: strict),
    .testTarget(
      name: "AcceptanceTests",
      dependencies: [
        "AcceptanceFixtures", "CraftedInputs", "VigilHarness",
        .product(name: "VigilWire", package: "swift"),
        .product(name: "VigilServerWire", package: "swift"),
        .product(name: "VigilServer", package: "swift-server"),
        .product(name: "Tracing", package: "swift-distributed-tracing"),
      ],
      swiftSettings: strict),
    // the acceptance test that runs an app on an Android emulator, a target of its own so that a step can run it alone:
    // one-gate.json's android-end-to-end, which says why
    .testTarget(
      name: "AndroidEndToEndTests", dependencies: ["AcceptanceFixtures", "VigilHarness"],
      swiftSettings: strict),
    // the cut of every text a caller sends, which each entry makes before the text is compared; built optimized in every
    // configuration, so what the tests measure of a batch at its largest is what the server takes
    .target(name: "MarkRuns", swiftSettings: strict + optimized),
    // VigilWire has OneRPC's own check of a run, which the cut is held to
    .testTarget(
      name: "MarkRunsTests",
      dependencies: ["MarkRuns", .product(name: "VigilWire", package: "swift")],
      swiftSettings: strict),
    // what a reader may spend on an input from outside, which every reader entry takes
    .target(name: "Budget", swiftSettings: strict),
    .target(
      name: "Retrace", dependencies: ["Budget", "Domain", "MarkRuns"], swiftSettings: strict),
    .testTarget(
      name: "RetraceTests", dependencies: ["Retrace", "Budget", "CraftedInputs"],
      swiftSettings: strict),
    .target(
      name: "SwiftDemangle", dependencies: ["Budget", "MarkRuns"], swiftSettings: strict + optimized
    ),
    .testTarget(
      name: "SwiftDemangleTests",
      dependencies: ["SwiftDemangle", "Budget", "CraftedInputs", "VigilHarness"],
      swiftSettings: strict),
    .target(
      name: "CxxDemangle", dependencies: ["Budget"], swiftSettings: strict + optimized),
    .testTarget(
      name: "CxxDemangleTests",
      dependencies: ["CxxDemangle", "Budget", "CraftedInputs"],
      swiftSettings: strict),
    .target(
      name: "DebugInfo",
      dependencies: [
        "Budget", "MarkRuns", "SwiftDemangle", "CxxDemangle", "CZlib",
        .product(name: "libzstd", package: "zstd"),
      ],
      swiftSettings: strict),
    .target(
      name: "Symbolicate",
      dependencies: ["Budget", "Domain", "DebugInfo", "MarkRuns", "Retrace", "Reports"],
      swiftSettings: strict),
    .testTarget(
      name: "SymbolicateTests",
      dependencies: [
        "DebugInfo", "Symbolicate", "Retrace", "Reports", "Domain", "Budget", "CraftedInputs",
        "VigilHarness", .product(name: "VigilWire", package: "swift"),
      ],
      swiftSettings: strict),
    // inputs crafted to cost a reader more than their size, or to end its process, which the readers' tests, the acceptance
    // tests and ReaderFuzz read
    .target(name: "CraftedInputs", dependencies: ["CZlib"], swiftSettings: strict),
    // the crafted inputs and mutations of server/testdata's fixtures through the reader entries, which
    // `one-gate test` runs for a few seconds
    .executableTarget(
      name: "ReaderFuzz",
      dependencies: [
        "Budget", "CraftedInputs", "CxxDemangle", "DebugInfo", "Domain", "Reports", "Retrace",
        "SwiftDemangle", "Symbolicate", "Tombstone", .product(name: "VigilWire", package: "swift"),
      ],
      swiftSettings: strict),
    .testTarget(
      name: "ReaderFuzzTests", dependencies: ["ReaderFuzz", "VigilHarness"], swiftSettings: strict),
    .target(
      name: "Tombstone",
      dependencies: ["Budget", "Domain", "MarkRuns"], swiftSettings: strict),
    .testTarget(
      name: "TombstoneTests",
      dependencies: [
        "Tombstone", "Budget", "CraftedInputs", "Domain",
      ],
      swiftSettings: strict),
    .target(
      name: "Reports",
      dependencies: [
        "Budget", "Domain", "MarkRuns", "Tombstone",
      ],
      swiftSettings: strict),
    .testTarget(
      name: "ReportsTests",
      dependencies: [
        "Reports", "Domain", "Budget", "CraftedInputs",
        .product(name: "VigilWire", package: "swift"),
      ],
      swiftSettings: strict),
    .target(
      name: "Grouping",
      dependencies: ["Domain", .product(name: "Crypto", package: "swift-crypto")],
      swiftSettings: strict),
    .testTarget(
      name: "GroupingTests", dependencies: ["Grouping", "Domain"], swiftSettings: strict),
    .target(name: "Verify", dependencies: ["Domain"], swiftSettings: strict),
    .testTarget(
      name: "JournalTests",
      dependencies: [
        "Journal", .product(name: "Logging", package: "swift-log"),
        .product(name: "VigilWire", package: "swift"),
      ],
      swiftSettings: strict),
    .target(name: "Findings", dependencies: ["Domain"], swiftSettings: strict),
    .testTarget(
      name: "FindingsTests", dependencies: ["Findings", "Domain"], swiftSettings: strict),
    .target(name: "Setup", dependencies: ["Domain"], swiftSettings: strict),
    .target(
      name: "Brief", dependencies: ["AgentAnswers", "Domain", "Grouping", "Setup"],
      swiftSettings: strict),
    .testTarget(
      // Verify, whose rules find what the briefs of a server's operation show
      name: "BriefTests", dependencies: ["AgentAnswers", "Brief", "Domain", "Setup", "Verify"],
      swiftSettings: strict),
    .testTarget(name: "SetupTests", dependencies: ["Setup", "Domain"], swiftSettings: strict),
    .testTarget(name: "VerifyTests", dependencies: ["Verify", "Domain"], swiftSettings: strict),
    .target(name: "Keep", swiftSettings: strict),
    .testTarget(name: "KeepTests", dependencies: ["Keep"], swiftSettings: strict),
    .target(name: "ToolAnswers", dependencies: ["DebugInfo"], swiftSettings: strict),
    .executableTarget(
      name: "DebugInfoCompare", dependencies: ["Budget", "DebugInfo", "ToolAnswers"],
      swiftSettings: strict),
    .testTarget(
      name: "DebugInfoTests",
      dependencies: [
        "DebugInfo", "ToolAnswers", "Budget", "CraftedInputs", "MarkRuns", "VigilHarness",
      ],
      swiftSettings: strict),
  ] + (namesTheMacsTarget ? ofTheMac : [])
)
