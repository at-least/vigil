import Foundation
import GateChecks
import Testing

func messages(_ targets: [Target]) -> [String] {
  check(Manifest(targets: targets), path: "Package.swift").map(\.message)
}

@Test func theDumpsDependenciesAreRead() throws {
  let dump = """
    {"targets": [{"name": "DebugInfo", "type": "regular", "path": null, "settings": [], "dependencies": [
      {"byName": ["CZlib", null]}, {"target": ["Retrace", null]},
      {"product": ["libzstd", "zstd", null, null]}], "other": 1}], "name": "p", "dependencies": [
      {"sourceControl": [{"identity": "zstd", "location": {"remote": [
        {"urlString": "https://github.com/facebook/zstd.git"}]}, "requirement": {"exact": ["1.5.7"]}}]},
      {"fileSystem": [{"identity": "swift", "path": "/checkout/sdk/swift", "productFilter": null}]},
      {"registry": [{"identity": "apple.swift-log", "requirement": {"exact": ["1.18.0"]}}]}]}
    """
  let read = try JSONDecoder().decode(Manifest.self, from: Data(dump.utf8))
  #expect(
    read.dependencies == [
      .url("https://github.com/facebook/zstd.git"), .path("/checkout/sdk/swift"),
      .registry("apple.swift-log"),
    ])
  #expect(read.targets.map(\.name) == ["DebugInfo"])
  #expect(
    read.targets.first?.dependencies == [.byName("CZlib"), .target("Retrace"), .product("libzstd")])
  #expect(read.targets.first?.folder == "Sources/DebugInfo")
}

@Test func eachLibraryIsTakenByItsTargetAlone() {
  let owners = [
    Target(name: "Store", type: .regular, dependencies: [.product("OneSQLite")]),
    Target(name: "StoreTests", type: .test, dependencies: [.product("OneSQLite")]),
    Target(
      name: "HTTP", type: .regular,
      dependencies: [.product("Hummingbird"), .byName("NIOCore"), .product("VigilWireServer")]),
    // a server as a user's is, which the harness runs beside vigil
    Target(
      name: "TracedServer", type: .executable,
      dependencies: [
        .product("Hummingbird"), .product("Logging"), .product("NIOCore"), .product("Tracing"),
        .product("VigilServer"),
      ]),
    Target(
      name: "Outbound", type: .regular,
      dependencies: [.product("AsyncHTTPClient"), .product("NIOHTTP1")]),
  ]
  #expect(messages(owners) == [])
  let others = [
    Target(name: "ServiceTests", type: .test, dependencies: [.product("OneSQLite")]),
    Target(name: "vigil", type: .executable, dependencies: [.product("HummingbirdCore")]),
    Target(name: "Worker", type: .regular, dependencies: [.product("AsyncHTTPClient")]),
    Target(name: "Service", type: .regular, dependencies: [.product("NIOCore")]),
    Target(name: "AcceptanceTests", type: .test, dependencies: [.product("AsyncHTTPClient")]),
    Target(name: "Worker", type: .regular, dependencies: [.product("VigilWireServer")]),
    Target(name: "Worker", type: .regular, dependencies: [.product("VigilServerWireServer")]),
    Target(name: "Service", type: .regular, dependencies: [.product("Tracing")]),
    Target(name: "Outbound", type: .regular, dependencies: [.product("Instrumentation")]),
    Target(name: "Ingest", type: .regular, dependencies: [.product("VigilServer")]),
  ]
  #expect(
    messages(others) == [
      "remove \"OneSQLite\" from ServiceTests's dependencies in Package.swift: of vigil's targets only Store may import OneSQLite, so "
        + "call Store's functions",
      "remove \"HummingbirdCore\" from vigil's dependencies in Package.swift: of vigil's targets only HTTP may import "
        + "Hummingbird and HTTPTypes, so call HTTP's functions",
      "remove \"AsyncHTTPClient\" from Worker's dependencies in Package.swift: of vigil's targets only Outbound may import "
        + "AsyncHTTPClient, so call Outbound's functions",
      "remove \"NIOCore\" from Service's dependencies in Package.swift: of vigil's targets only HTTP and Outbound may import NIO, so "
        + "call HTTP's or Outbound's functions",
      "remove \"AsyncHTTPClient\" from AcceptanceTests's dependencies in Package.swift: of vigil's targets only Outbound "
        + "may import AsyncHTTPClient, so call Outbound's functions",
      "remove \"AsyncHTTPClient\" from AcceptanceTests's dependencies in Package.swift: AcceptanceTests takes only "
        + "AcceptanceFixtures and CraftedInputs and Tracing and VigilHarness and VigilServer and VigilServerWire and "
        + "VigilWire, and goes in through HTTP and the CLI",
      "remove \"VigilWireServer\" from Worker's dependencies in Package.swift: of vigil's targets only HTTP may import "
        + "VigilWireServer and VigilServerWireServer, the APIs' oneRPCAnswer and handler protocols, so call HTTP's "
        + "functions",
      "remove \"VigilServerWireServer\" from Worker's dependencies in Package.swift: of vigil's targets only HTTP may import "
        + "VigilWireServer and VigilServerWireServer, the APIs' oneRPCAnswer and handler protocols, so call HTTP's "
        + "functions",
      "remove \"Tracing\" from Service's dependencies in Package.swift: " + usersServers,
      "remove \"Instrumentation\" from Outbound's dependencies in Package.swift: " + usersServers,
      "remove \"VigilServer\" from Ingest's dependencies in Package.swift: " + usersServers,
      "remove \"VigilServer\" from Ingest's dependencies in Package.swift: Ingest is a decision target and reaches "
        + "VigilServer through Ingest → VigilServer, and a decision takes values, with no storage or network",
    ])
}

/// What refuses the servers' SDK and what calls it to vigil's own targets.
private let usersServers =
  "VigilServer and swift-distributed-tracing are a user's server's, which TracedServer stands for and AcceptanceTests "
  + "sends as, and never vigil's own targets': write a line with journal(_:), and make no span"

/// It stands for a user's server, so it is no part of vigil, and what such a server takes of a library is its product.
@Test func theTracedServerTakesWhatAUsersServerDoesAlone() {
  let taken = [
    Target(name: "TracedServer", type: .executable, dependencies: [.product("NIOPosix")]),
    Target(name: "TracedServer", type: .executable, dependencies: [.byName("Service")]),
    Target(name: "TracedServer", type: .executable, dependencies: [.product("HTTPTypes")]),
  ]
  let alone =
    "TracedServer takes only Hummingbird and Logging and NIOCore and Tracing and VigilServer, as the user's server it stands for "
    + "does, and is no part of vigil: remove the other"
  #expect(
    messages(taken) == [
      "remove \"NIOPosix\" from TracedServer's dependencies in Package.swift: " + alone,
      "remove \"Service\" from TracedServer's dependencies in Package.swift: " + alone,
      "remove \"HTTPTypes\" from TracedServer's dependencies in Package.swift: " + alone,
    ])
}

@Test func eachSwiftTargetBuildsWithEveryStrictSetting() throws {
  let dump = """
    {"dependencies": [], "targets": [
      {"name": "CZlib", "type": "system", "dependencies": [], "settings": []},
      {"name": "CVersion", "type": "regular", "dependencies": [], "settings": [
        {"kind": {"define": {"_0": "V=1"}}, "tool": "c"}]},
      {"name": "Strict", "type": "regular", "dependencies": [], "settings": [
        {"kind": {"treatAllWarnings": {"_0": "error"}}, "tool": "swift"},
        {"kind": {"enableUpcomingFeature": {"_0": "ExistentialAny"}}, "tool": "swift"},
        {"kind": {"enableUpcomingFeature": {"_0": "MemberImportVisibility"}}, "tool": "swift"},
        {"kind": {"enableUpcomingFeature": {"_0": "InternalImportsByDefault"}}, "tool": "swift"},
        {"kind": {"strictMemorySafety": {}}, "tool": "swift"},
        {"kind": {"unsafeFlags": {"_0": ["-O"]}}, "tool": "swift"}]},
      {"name": "Bare", "type": "test", "dependencies": [], "settings": [
        {"kind": {"define": {"_0": "V=1"}}, "tool": "c"}]},
      {"name": "Conditional", "type": "regular", "dependencies": [], "settings": [
        {"kind": {"treatAllWarnings": {"_0": "error"}}, "tool": "swift",
          "condition": {"platformNames": ["macos"]}},
        {"kind": {"enableUpcomingFeature": {"_0": "ExistentialAny"}}, "tool": "swift"},
        {"kind": {"enableUpcomingFeature": {"_0": "MemberImportVisibility"}}, "tool": "swift"},
        {"kind": {"enableUpcomingFeature": {"_0": "InternalImportsByDefault"}}, "tool": "swift"},
        {"kind": {"strictMemorySafety": {}}, "tool": "swift"}]},
      {"name": "Lowered", "type": "regular", "dependencies": [], "settings": [
        {"kind": {"treatAllWarnings": {"_0": "error"}}, "tool": "swift"},
        {"kind": {"treatWarning": {"_0": "DeprecatedDeclaration", "_1": "warning"}}, "tool": "swift"},
        {"kind": {"enableUpcomingFeature": {"_0": "ExistentialAny"}}, "tool": "swift"},
        {"kind": {"enableUpcomingFeature": {"_0": "MemberImportVisibility"}}, "tool": "swift"},
        {"kind": {"enableUpcomingFeature": {"_0": "InternalImportsByDefault"}}, "tool": "swift"},
        {"kind": {"strictMemorySafety": {}}, "tool": "swift"}]}]}
    """
  let read = try JSONDecoder().decode(Manifest.self, from: Data(dump.utf8))
  #expect(read.targets[2].settings == Setting.strict + [Setting(tool: "swift", kind: .other)])
  func refusal(_ target: String) -> String {
    "\(target) builds without every setting of `strict`: write \"swiftSettings: strict\" in its target in "
      + "Package.swift, and leave `strict` whole, on every platform and for every warning"
  }
  #expect(
    check(read, path: "Package.swift").map(\.message)
      == [refusal("Bare"), refusal("Conditional"), refusal("Lowered")])
  for index in Setting.strict.indices {
    var settings = Setting.strict
    settings.remove(at: index)
    #expect(
      messages([Target(name: "Domain", type: .regular, dependencies: [], settings: settings)])
        == [refusal("Domain")], "without \(Setting.strict[index])")
  }
}

@Test func allWarningsLoweredAfterStrictAreRefused() throws {
  let strict = """
    {"kind": {"treatAllWarnings": {"_0": "error"}}, "tool": "swift"},
    {"kind": {"enableUpcomingFeature": {"_0": "ExistentialAny"}}, "tool": "swift"},
    {"kind": {"enableUpcomingFeature": {"_0": "MemberImportVisibility"}}, "tool": "swift"},
    {"kind": {"enableUpcomingFeature": {"_0": "InternalImportsByDefault"}}, "tool": "swift"},
    {"kind": {"strictMemorySafety": {}}, "tool": "swift"}
    """
  let dump = """
    {"dependencies": [], "targets": [
      {"name": "Lowered", "type": "regular", "dependencies": [], "settings": [\(strict),
        {"kind": {"treatAllWarnings": {"_0": "warning"}}, "tool": "swift"}]},
      {"name": "LoweredOnLinux", "type": "regular", "dependencies": [], "settings": [\(strict),
        {"kind": {"treatAllWarnings": {"_0": "warning"}}, "tool": "swift",
          "condition": {"platformNames": ["linux"]}}]},
      {"name": "RaisedOnLinux", "type": "regular", "dependencies": [], "settings": [\(strict),
        {"kind": {"treatAllWarnings": {"_0": "error"}}, "tool": "swift",
          "condition": {"platformNames": ["linux"]}}]}]}
    """
  let read = try JSONDecoder().decode(Manifest.self, from: Data(dump.utf8))
  #expect(read.targets.map { $0.settings.last?.kind } == [.warningLevel, .warningLevel, .other])
  #expect(
    check(read, path: "Package.swift").map(\.message) == [
      "Lowered builds without every setting of `strict`: write \"swiftSettings: strict\" in its target in "
        + "Package.swift, and leave `strict` whole, on every platform and for every warning",
      "LoweredOnLinux builds without every setting of `strict`: write \"swiftSettings: strict\" in its target "
        + "in Package.swift, and leave `strict` whole, on every platform and for every warning",
    ])
}

@Test func aDecisionTargetReachesNoStorageOrNetwork() {
  let targets = [
    Target(name: "Store", type: .regular, dependencies: [.product("OneSQLite")]),
    Target(name: "Helpers", type: .regular, dependencies: [.byName("Store")]),
    Target(name: "Grouping", type: .regular, dependencies: [.byName("Helpers")]),
  ]
  #expect(
    messages(targets) == [
      "remove \"Helpers\" from Grouping's dependencies in Package.swift: Grouping is a decision target and reaches "
        + "Store through Grouping → Helpers → Store, and a decision takes values, with no storage or network",
      "remove \"Helpers\" from Grouping's dependencies in Package.swift: Grouping is a decision target and reaches "
        + "OneSQLite through Grouping → Helpers → Store → OneSQLite, and a decision takes values, with no storage or "
        + "network",
    ])
  #expect(
    messages([
      Target(name: "Domain", type: .regular, dependencies: []),
      Target(name: "Grouping", type: .regular, dependencies: [.byName("Domain")]),
    ]) == [])
}

@Test func aDecisionTargetAndTheAcceptanceTestsReachNoBlobs() {
  let targets = [
    Target(name: "Domain", type: .regular, dependencies: []),
    Target(name: "Blobs", type: .regular, dependencies: [.byName("Domain")]),
    Target(name: "Symbolicate", type: .regular, dependencies: [.byName("Blobs")]),
    Target(name: "VigilHarness", type: .regular, dependencies: [.byName("Blobs")]),
    Target(name: "AcceptanceTests", type: .test, dependencies: [.byName("VigilHarness")]),
  ]
  #expect(
    messages(targets) == [
      "remove \"Blobs\" from Symbolicate's dependencies in Package.swift: Symbolicate is a decision target and "
        + "reaches Blobs through Symbolicate → Blobs, and a decision takes values, with no storage or network",
      "remove \"VigilHarness\" from AcceptanceTests's dependencies in Package.swift: AcceptanceTests reaches "
        + "Blobs through AcceptanceTests → VigilHarness → Blobs, and it reads back only through HTTP and the CLI",
      "remove \"VigilHarness\" from AcceptanceTests's dependencies in Package.swift: AcceptanceTests reaches "
        + "Domain through AcceptanceTests → VigilHarness → Blobs → Domain, and it reads back only through HTTP and "
        + "the CLI",
    ])
}

@Test func theAcceptanceTestsTakeTheHarnessTheWireAndTheSDKAlone() {
  let allowed = [
    Target(name: "VigilHarness", type: .regular, dependencies: [.product("VigilWire")]),
    Target(
      name: "AcceptanceTests", type: .test,
      dependencies: [
        .byName("AcceptanceFixtures"), .byName("VigilHarness"), .product("VigilWire"),
        .product("VigilServerWire"), .product("VigilServer"), .product("Tracing"),
        .byName("CraftedInputs"),
      ]),
    Target(
      name: "MacAcceptanceTests", type: .test,
      dependencies: [
        .byName("AcceptanceFixtures"), .byName("VigilHarness"), .product("VigilWire"),
        .product("VigilSDK"),
      ]),
    Target(
      name: "AndroidEndToEndTests", type: .test,
      dependencies: [.byName("AcceptanceFixtures"), .byName("VigilHarness")]),
    Target(
      name: "AcceptanceFixtures", type: .regular,
      dependencies: [.byName("VigilHarness"), .product("VigilWire")]),
  ]
  #expect(messages(allowed) == [])
  let store = Target(name: "AndroidEndToEndTests", type: .test, dependencies: [.byName("Store")])
  #expect(
    messages([store]).first
      == "remove \"Store\" from AndroidEndToEndTests's dependencies in Package.swift: AndroidEndToEndTests takes only "
      + "AcceptanceFixtures and VigilHarness, and goes in through HTTP and the CLI")
  let reaching = [
    Target(name: "Domain", type: .regular, dependencies: []),
    Target(name: "VigilHarness", type: .regular, dependencies: [.byName("Domain")]),
    Target(
      name: "AcceptanceTests", type: .test,
      dependencies: [.byName("VigilHarness"), .byName("Store")]),
  ]
  #expect(
    messages(reaching) == [
      "remove \"Store\" from AcceptanceTests's dependencies in Package.swift: AcceptanceTests takes only "
        + "AcceptanceFixtures and CraftedInputs and Tracing and VigilHarness and VigilServer and VigilServerWire and "
        + "VigilWire, and goes in through HTTP and the CLI",
      "remove \"Store\" from AcceptanceTests's dependencies in Package.swift: AcceptanceTests reaches Store "
        + "through AcceptanceTests → Store, and it reads back only through HTTP and the CLI",
      "remove \"VigilHarness\" from AcceptanceTests's dependencies in Package.swift: AcceptanceTests reaches "
        + "Domain through AcceptanceTests → VigilHarness → Domain, and it reads back only through HTTP and the "
        + "CLI",
    ])
  // what the Mac's alone may take, and what neither may by what both share
  let ofTheOther = [
    Target(name: "Domain", type: .regular, dependencies: []),
    Target(name: "AcceptanceTests", type: .test, dependencies: [.product("VigilSDK")]),
    Target(name: "AcceptanceFixtures", type: .regular, dependencies: [.byName("Domain")]),
    Target(name: "MacAcceptanceTests", type: .test, dependencies: [.byName("AcceptanceFixtures")]),
  ]
  #expect(
    messages(ofTheOther) == [
      "remove \"VigilSDK\" from AcceptanceTests's dependencies in Package.swift: AcceptanceTests takes only "
        + "AcceptanceFixtures and CraftedInputs and Tracing and VigilHarness and VigilServer and VigilServerWire and "
        + "VigilWire, and goes in through HTTP and the CLI",
      "remove \"Domain\" from AcceptanceFixtures's dependencies in Package.swift: AcceptanceFixtures takes only "
        + "VigilHarness and VigilWire, and goes in through HTTP and the CLI",
      "remove \"Domain\" from AcceptanceFixtures's dependencies in Package.swift: AcceptanceFixtures reaches Domain "
        + "through AcceptanceFixtures → Domain, and it reads back only through HTTP and the CLI",
      "remove \"AcceptanceFixtures\" from MacAcceptanceTests's dependencies in Package.swift: MacAcceptanceTests reaches "
        + "Domain through MacAcceptanceTests → AcceptanceFixtures → Domain, and it reads back only through HTTP and the CLI",
    ])
  let storing = [
    Target(name: "VigilHarness", type: .regular, dependencies: [.product("OneSQLite")]),
    Target(name: "AcceptanceTests", type: .test, dependencies: [.byName("VigilHarness")]),
  ]
  #expect(
    messages(storing) == [
      "remove \"OneSQLite\" from VigilHarness's dependencies in Package.swift: of vigil's targets only Store may import OneSQLite, "
        + "so call Store's functions",
      "remove \"VigilHarness\" from AcceptanceTests's dependencies in Package.swift: AcceptanceTests reaches "
        + "OneSQLite through AcceptanceTests → VigilHarness → OneSQLite, and it reads back only through HTTP and the CLI",
    ])
}

/// As where the manifest names a target on another system alone: its files would be read by no check of a target's.
@Test func aFolderOfNoTargetIsRefused() {
  let targets = [
    Target(name: "Domain", type: .regular, dependencies: []),
    Target(name: "AcceptanceTests", type: .test, dependencies: []),
  ]
  let manifest = Manifest(dependencies: [], targets: targets)
  #expect(
    foldersOfNoTarget(
      among: ["Sources/Domain", "Tests/AcceptanceTests"], manifest, path: "Package.swift") == [])
  #expect(
    foldersOfNoTarget(
      among: ["Tests/AcceptanceTests", "Tests/MacAcceptanceTests"], manifest, path: "Package.swift"
    )
    .map(\.message) == [
      "Tests/MacAcceptanceTests is the folder of no target that Package.swift names here, so no check of a target's files "
        + "reads it: name its target there, or delete it"
    ])
}

@Test func httpTakesStorageOnlyThroughService() {
  let http = Target(
    name: "HTTP", type: .regular, dependencies: [.byName("Service"), .byName("Store")])
  #expect(
    messages([http]) == [
      "remove \"Store\" from HTTP's dependencies in Package.swift: HTTP turns requests into Service's "
        + "calls, and reads and writes only through them"
    ])
  #expect(
    messages([Target(name: "HTTP", type: .regular, dependencies: [.byName("Service")])]) == [])
}

@Test func theServerTakesOnlyThePackagesItsBuildOrderLists() {
  func messages(_ dependencies: [PackageDependency]) -> [String] {
    check(Manifest(dependencies: dependencies, targets: []), path: "server/Package.swift").map(
      \.message)
  }
  let fix =
    " from the dependencies of server/Package.swift: the server's packages are those server/SPEC.md section 10 "
    + "lists and no other; for one of that list a stage first needs, add its URL to Role.serverPackages in "
    + "checks/Sources/GateChecks/Roles.swift"
  #expect(
    messages(
      Role.serverPackages.sorted().map { .url($0) }
        + [.path("/checkout/sdk/swift"), .path("/checkout/sdk/swift-server")]) == [])
  #expect(
    messages([
      .url("https://github.com/vapor/vapor.git"), .url("git@github.com:someone/OneSQLite.git"),
      .path("/checkout/vendor/lib"), .registry("apple.swift-log"),
    ]) == [
      "remove the package https://github.com/vapor/vapor.git" + fix,
      "remove the package git@github.com:someone/OneSQLite.git" + fix,
      "remove the package at /checkout/vendor/lib" + fix,
      "remove the registry's package apple.swift-log" + fix,
    ])
}
