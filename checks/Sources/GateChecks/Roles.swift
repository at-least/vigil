/// The targets section 7 of server/SPEC.md names by role: some do not exist yet, and a rule about one holds once it
/// does.
public enum Role {
  /// The targets that decide on values: no storage, no network, no clock.
  public static let decisionTargets: Set<String> = [
    "VigilWire", "VigilServerWire", "Domain", "Ingest", "Verify", "Findings", "Keep", "Setup",
    "Grouping", "Brief", "AgentAnswers",
    "Budget", "Retrace", "DebugInfo", "SwiftDemangle", "CxxDemangle", "Tombstone", "Reports",
    "Symbolicate", "MarkRuns",
  ]
  /// The readers of input from outside whose for, while and repeat loops each draw from a WorkBudget, or say why not.
  /// The demanglers draw from one too, a name's own, and are not among them: a turn of a loop there can cost more than one
  /// step (a list made anew, code points moved, a literal read whole), which this check does not see. The crafted names
  /// of their tests and ReaderFuzz hold them.
  public static let budgetedReaders: Set<String> = [
    "DebugInfo", "Retrace", "Reports", "Symbolicate", "Tombstone",
  ]
  /// The readers that make a WorkBudget rather than take their caller's: Symbolicate gives each symbol file of a
  /// report one of the file's size, and each upload that `identify` reads one of the upload's.
  public static let budgetGivers: Set<String> = ["Symbolicate"]
  /// The first labels of WorkBudget's initializers, by which a `.init(…)` with no type beside it is known for one's: an
  /// initializer of the Budget target's WorkBudget with another first label is refused until it is here.
  static let budgetLabels: Set<String> = ["bytes", "decodingJSON", "reading", "readingHeld"]
  static let budget = "Budget"
  /// The readers of one mangled name, each within the name's own budget, which `readingAName` gives.
  public static let demanglers: Set<String> = ["CxxDemangle", "SwiftDemangle"]
  /// The packages server/Package.swift takes by URL, those server/SPEC.md section 10 lists that a stage has added so
  /// far: a stage that first needs another of that list adds its URL here.
  public static let serverPackages: Set<String> = [
    "https://github.com/facebook/zstd.git", "https://github.com/at-least/one-sqlite.git",
    "https://github.com/hummingbird-project/hummingbird.git",
    "https://github.com/apple/swift-nio.git",
    "https://github.com/apple/swift-nio-extras.git",
    "https://github.com/apple/swift-http-types.git",
    "https://github.com/apple/swift-argument-parser.git",
    "https://github.com/swift-server/async-http-client.git",
    "https://github.com/apple/swift-crypto.git",
    "https://github.com/apple/swift-log.git",
    "https://github.com/apple/swift-distributed-tracing.git",
  ]
  /// The packages server/Package.swift takes by path: the Swift SDK's, for the two APIs' types
  /// (VigilWire, VigilServerWire) and their server's sides, and the servers' SDK, for its end-to-end tests.
  public static let serverPackageFolders = ["/sdk/swift", "/sdk/swift-server"]
  /// The targets written in C, which no Swift setting holds.
  static let cTargets: Set<String> = ["CVersion"]
  public static let store = "Store"
  /// The bodies' files under `BLOB_DIR`, the storage beside Store's database.
  public static let blobs = "Blobs"
  public static let http = "HTTP"
  public static let outbound = "Outbound"
  public static let acceptanceTests = "AcceptanceTests"
  /// The acceptance tests that need VigilSDK or a simulator, which macOS alone builds and lists.
  static let macAcceptanceTests = "MacAcceptanceTests"
  /// The acceptance test on an Android emulator, which a step of the gate's runs alone.
  static let androidEndToEndTests = "AndroidEndToEndTests"
  /// What the acceptance tests of each target send, ask and wait for: tests' files, though no test stands in them.
  public static let acceptanceFixtures = "AcceptanceFixtures"
  /// The one target that runs a program: the built vigil binary and a test's commands, by posix_spawn.
  public static let harness = "VigilHarness"
  /// A server as a user's is, with Hummingbird and the servers' SDK, which the harness runs beside vigil: it is no part of
  /// vigil, and what vigil's own targets take through one alone it takes itself.
  public static let tracedServer = "TracedServer"
  /// What a user's server takes to send to vigil: its framework, the two APIs it logs and traces through, and the SDK;
  /// and NIOCore, whose SocketAddress a request's context of Hummingbird's holds its caller by.
  public static let tracedServerMayTake: Set<String> = [
    "Hummingbird", "Logging", "NIOCore", "Tracing", "VigilServer",
  ]
  /// The servers' SDK, a target of sdk/swift-server's and none of vigil's server: it runs in a user's server, whose logger
  /// and spans reach it by swift-log and swift-distributed-tracing, and sends what they give by AsyncHTTPClient, whose
  /// requests and answers are of NIO's types. So the rules that leave each of those to a target of the server's do not
  /// hold for it, and every other one does. What its manifest may take is `serverSDKPackages`'.
  public static let serversSDK = "VigilServer"
  /// Why TracedServer may not take anything else, and what to do.
  static let tracedServerTakesNoOther =
    "TracedServer takes only \(tracedServerMayTake.sorted().joined(separator: " and ")), as the user's server it stands "
    + "for does, and is no part of vigil: remove the other"
  /// What each target of the acceptance tests may take. VigilSDK and VigilServer are an app's and a server's client of the
  /// same HTTP surface, Tracing what the second is called by, the two wires are the bodies' types, and CraftedInputs makes bytes
  /// that a reader once failed on.
  // lookup: a target's by its name
  static let acceptanceTargetsMayTake: [String: Set<String>] = [
    acceptanceTests: [
      acceptanceFixtures, "CraftedInputs", "Tracing", harness, "VigilServer", "VigilServerWire",
      "VigilWire",
    ],
    androidEndToEndTests: [acceptanceFixtures, harness],
    macAcceptanceTests: [acceptanceFixtures, "CraftedInputs", harness, "VigilSDK", "VigilWire"],
    acceptanceFixtures: [harness, "VigilWire"],
  ]
}

/// The modules of swift-distributed-tracing a target could import, ServiceContextModule among them, which exports
/// `Instrumentation` whole.
private let tracingModules: Set<String> = [
  "Tracing", "Instrumentation", "InMemoryTracing", "ServiceContextModule",
]

/// A package that of vigil's targets only its own may import, and those targets' tests, or that none of them may.
public enum Library: Sendable {
  case database, httpServer, httpClient, nio, apiServer, usersServer

  /// The library a module or product of that name belongs to, if any.
  public init?(module: String) {
    if module.hasPrefix("OneSQLite") || module == "CSQLite" {
      self = .database
    } else if module.hasPrefix("Hummingbird") || module == "HTTPTypes" {
      self = .httpServer
    } else if module.hasPrefix("NIO") || module.hasPrefix("_NIO") {
      self = .nio
    } else if module == "AsyncHTTPClient" {
      self = .httpClient
    } else if ["VigilWireServer", "VigilServerWireServer"].contains(module) {
      self = .apiServer
    } else if module == "VigilServer" || tracingModules.contains(module) {
      self = .usersServer
    } else {
      return nil
    }
  }

  /// An owner's tests read the library's values that the owner's internals answer with.
  func mayBeTaken(by target: String) -> Bool {
    owners.contains { target == $0 || target == "\($0)Tests" }
      || ([.httpServer, .nio].contains(self) && target == Role.tracedServer)
      || ([.httpClient, .nio, .usersServer].contains(self) && target == Role.serversSDK)
  }

  var owners: [String] {
    switch self {
    case .database: [Role.store]
    case .httpServer: [Role.http]
    case .httpClient: [Role.outbound]
    // what Hummingbird and AsyncHTTPClient answer with: a file that reads a member of NIO's types imports NIO
    case .nio: [Role.http, Role.outbound]
    case .apiServer: [Role.http]
    case .usersServer: [Role.tracedServer, Role.acceptanceTests]
    }
  }

  var words: String {
    switch self {
    case .database: "OneSQLite"
    case .httpServer: "Hummingbird and HTTPTypes"
    case .httpClient: "AsyncHTTPClient"
    case .nio: "NIO"
    case .apiServer:
      "VigilWireServer and VigilServerWireServer, the APIs' oneRPCAnswer and handler protocols"
    case .usersServer: "VigilServer and swift-distributed-tracing"
    }
  }

  /// Why another target may not take it, and what to do instead.
  var refusal: String {
    if self == .usersServer {
      // no function of another target's does it for them
      return
        "\(words) are a user's server's, which TracedServer stands for and AcceptanceTests sends as, and never "
        + "vigil's own targets': write a line with journal(_:), and make no span"
    }
    return
      "of vigil's targets only \(owners.joined(separator: " and ")) may import \(words), so call "
      + "\(owners.map { "\($0)'s" }.joined(separator: " or ")) functions"
  }
}
