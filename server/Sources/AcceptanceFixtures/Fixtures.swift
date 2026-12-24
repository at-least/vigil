import Foundation
import VigilHarness
import VigilWire

/// Creates a project through the CLI and answers its ingest key.
func createProject(_ server: Server, _ slug: String) async throws -> String {
  let run = try await server.run(["project", "create", slug])
  let words = run.stdout.split(separator: " ")
  guard run.end == .exited(0), let index = words.firstIndex(of: "key") else {
    throw HarnessError(
      description: "project create \(slug): \(run.end) \(run.stdout) \(run.stderr)")
  }
  return String(words[index + 1].prefix { !$0.isWhitespace })
}

/// The shop's newest ingest key, through the CLI.
func keyOf(_ server: Server) async throws -> String? {
  let run = try await server.run(["key", "list", "shop"])
  return run.stdout.split(separator: "\n").first?.split(separator: " ").first.map(String.init)
}

/// A server key of the project, made by the CLI.
func createServerKey(_ server: Server, _ slug: String) async throws -> String {
  let run = try await server.run(["key", "create", slug, "--kind", "server"])
  guard run.end == .exited(0), let key = run.stdout.split(separator: " ").dropFirst(3).first else {
    throw HarnessError(description: "key create \(slug): \(run.end) \(run.stdout) \(run.stderr)")
  }
  return String(key)
}

/// Creates a token through the CLI and answers its secret.
func createToken(_ server: Server, _ name: String, scope: String = "agent") async throws -> String {
  let run = try await server.run(["token", "create", name, "--scope", scope])
  guard run.end == .exited(0), let line = run.stdout.split(separator: "\n").first,
    let secret = line.split(separator: " ").last
  else {
    throw HarnessError(
      description: "token create \(name): \(run.end) \(run.stdout) \(run.stderr)")
  }
  return String(secret)
}

let hourSeconds: Int64 = 3_600

/// A time `milliseconds` since the epoch, as the API carries one.
func at(_ milliseconds: Int64) -> Date {
  Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
}

extension API.Platform {
  static func ios(executableUUID: UUID, appBinaries: [String]) -> Self {
    .ios(
      API.IOSBuild(
        executableUUID: executableUUID.uuidString.lowercased(), appBinaries: appBinaries))
  }

  static func android(r8MapID: String?) -> Self {
    .android(API.AndroidBuild(r8MapID: r8MapID))
  }
}

/// A line of `severity` at `milliseconds`, sent of itself by a sampled install, or as the context of the record at
/// `contextOf`.
func log(
  _ milliseconds: Int64, _ severity: API.LogSeverity, _ message: String,
  attributes: [API.Attribute] = [], contextOf: Int? = nil
) -> API.LogLine {
  API.LogLine(
    at: at(milliseconds), severity: severity, message: message, attributes: attributes,
    traceID: nil, spanID: nil, contextOf: contextOf)
}

/// An operation the app ended, its span told from another's by `span`.
func operation(
  _ name: String = "checkout", span: Int, outcome: API.OperationOutcome = .ok,
  reason: String? = nil, milliseconds: Int64 = 120
) -> API.Operation {
  // 16 lowercase hex digits; String(format:) takes a CVarArg, which macOS's strict memory safety refuses unmarked
  let hex = String(span, radix: 16)
  return API.Operation(
    name: name, traceID: "4bf92f3577b34da6a3ce929d0e0e4736",
    spanID: String(repeating: "0", count: 16 - hex.count) + hex, parentSpanID: nil,
    start: at(runStartMilliseconds - 5_000),
    durationMs: milliseconds, outcome: outcome, reason: reason, attributes: [], count: 1)
}

/// A batch as an SDK sends it: the launch's first when `start`. Its records are the lines, then the operations, the
/// exit records, the diagnostics and the logged errors, in that order, which a `contextOf` counts places by.
func makeBatch(
  start: Bool = false, logs: [API.LogLine] = [], operations: [API.Operation] = [],
  exits: [API.AndroidExit] = [], diagnostics: [String] = [], logged: [API.LoggedError] = [],
  install: UUID = UUID(), batchID: UUID = UUID(), environment: API.Environment = .production,
  platform: API.Platform = .android(r8MapID: nil), version: String = "1.4.0",
  build: String = "212", sampled: Bool = true, rate: Double = 1,
  threshold: API.LogSeverity = .error
) throws -> Data {
  let launch = API.Launch(
    installID: install.uuidString.lowercased(), version: version, build: build,
    environment: environment, osVersion: "14", deviceModel: "Pixel 8", platform: platform,
    sampled: sampled, rate: rate, threshold: threshold)
  let records: [API.BatchRecord] =
    logs.map { .line($0) } + operations.map { .operation($0) } + exits.map { .androidExit($0) }
    + diagnostics.map { .metricKitDiagnostic(API.MetricKitDiagnostic(payloadJSON: $0)) }
    + logged.map { .loggedError($0) }
  return try OneRPCWire.json(
    of: API.SendRecords.Input(
      batchID: batchID.uuidString.lowercased(), launch: launch, launchStart: start,
      records: records), nameOfTheWhole: "the batch")
}

func sendRecords(_ server: Server, key: String, _ body: Data, gzipped: Bool = false) async throws
  -> Response
{
  var headers = [(name: "Authorization", value: "Bearer \(key)")]
  if gzipped {
    headers.append((name: "Content-Encoding", value: "gzip"))
  }
  return try await server.send(
    .post, "/" + API.SendRecords.path, headers: headers, body: gzipped ? try gzip(body) : body)
}

/// MCP's tools/call, answering the result's text and isError.
func mcpCall(_ server: Server, token: String, _ arguments: String) async throws -> (
  text: String, isError: Bool
) {
  struct Reply: Decodable {
    struct Result: Decodable {
      struct Content: Decodable {
        var text: String
      }
      var content: [Content]
      var isError: Bool
    }
    var result: Result
  }
  let body = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":"# + arguments + "}"
  let response = try await server.send(
    .post, "/mcp", headers: [(name: "Authorization", value: "Bearer \(token)")],
    body: Data(body.utf8))
  let reply = try JSONDecoder().decode(Reply.self, from: response.body)
  return (reply.result.content.map(\.text).joined(), reply.result.isError)
}

let testdata = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().appending(path: "testdata")

func fixture(_ path: String) throws -> Data {
  try Data(contentsOf: testdata.appending(path: path))
}

/// The map id the recorded ANR's frames carry, and an R8 mapping whose header names it.
let anrMapID = "5cb7076925f9237da96d422c5ca8b86b05a41c0103bed12bbbb794f42b022cf5"

func mappingNamed(_ mapID: String, _ body: String) -> Data {
  Data("# compiler: R8\n# pg_map_id: \(mapID)\n\(body)".utf8)
}

func uploadSymbolFile(_ server: Server, ci: String, project: String, _ body: Data) async throws
  -> Response
{
  try await server.send(
    .post, "/api/v1/symbols?project=\(project)",
    headers: [(name: "Authorization", value: "Bearer \(ci)")], body: body)
}

/// The one symbol file of the run's first project, which was uploaded once, in the folder its server runs on.
func theSymbolFile(in folder: URL) throws -> URL {
  let files = folder.appending(path: "blobs/symbols/1")
  let names = try FileManager.default.contentsOfDirectory(atPath: files.path)
  guard names.count == 1 else {
    throw HarnessError(description: "not one symbol file in \(files.path): \(names)")
  }
  return files.appending(path: names[0])
}

/// Every regular file under the server's blob directory, relative to it.
func blobFiles(_ server: Server) throws -> [String] {
  let root = server.folder.appending(path: "blobs")
  guard let walk = FileManager.default.enumerator(atPath: root.path) else { return [] }
  return walk.allObjects.compactMap { $0 as? String }.filter { path in
    var folder: ObjCBool = false
    return unsafe FileManager.default.fileExists(
      atPath: root.appending(path: path).path, isDirectory: &folder)
      && !folder.boolValue
  }.sorted()
}

/// The release step of the app `key` is of, where the test has not registered the release itself: its commits are one of
/// its own, then those of the release registered last, so the range of each deploy is known.
func releaseStep(
  _ server: Server, key: String, version: String, build: String? = nil,
  platform: API.Platform = .android(r8MapID: nil)
) async throws {
  struct Registered: Decodable {
    var slug: String
    var service: String?
    var version: String?
    var build: String?
    var commits: String?
  }
  let build = build ?? version
  let service =
    switch platform {
    case .ios: "ios"
    case .android: "android"
    }
  let rows = try JSONDecoder().decode(
    [Registered].self,
    from: Data(
      try command([
        "sqlite3", "-bail", "-json", server.folder.appending(path: "vigil.db").path,
        """
        SELECT projects.slug, services.name AS service, releases.version, releases.build,
        json(releases.commits) AS commits
        FROM ingest_keys JOIN projects ON projects.id = ingest_keys.project_id
        LEFT JOIN services ON services.project_id = projects.id AND services.name = '\(service)'
        LEFT JOIN releases ON releases.service_id = services.id AND releases.registered_at IS NOT NULL
        WHERE ingest_keys.key = '\(key)' ORDER BY releases.registered_at, releases.id
        """,
      ]).utf8))
  guard let project = rows.first?.slug else {
    throw HarnessError(description: "the release step of \(version): no project has the key \(key)")
  }
  guard !rows.contains(where: { $0.version == version && $0.build == build }) else { return }
  let before = try rows.last?.commits.map {
    try JSONDecoder().decode([String].self, from: Data($0.utf8))
  }
  let own = (UUID().uuidString + UUID().uuidString).lowercased().filter(\.isHexDigit).prefix(40)
  let ci = try await createToken(
    server, "release-step-\(UUID().uuidString.lowercased().prefix(8))", scope: "ci")
  // a version is any text a client sent, a newline and a `&` among it
  func escaped(_ text: String) throws -> String {
    guard let escaped = text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
      throw HarnessError(description: "the release step of \(version): no URL holds \(text)")
    }
    return escaped
  }
  let response = try await server.send(
    .post,
    "/api/v1/releases?project=\(project)&service=\(service)&version=\(try escaped(version))&build=\(try escaped(build))",
    headers: [(name: "Authorization", value: "Bearer \(ci)")],
    body: Data(([String(own)] + (before ?? [])).joined(separator: "\n").utf8))
  guard response.status == 200 else {
    throw HarnessError(
      description:
        "the release step of \(version): \(response.status) \(String(decoding: response.body, as: UTF8.self))"
    )
  }
}

/// The installs that deploy a registered release, as the server counts them.
let liveInstallsInTests = 3

/// Sends a batch of the release from an install, again a second of the server's clock later when the rate limit answers
/// 429.
func sendRelease(
  _ server: Server, key: String, version: String, start: Bool = false, logs: [API.LogLine] = [],
  exits: [API.AndroidExit] = [], diagnostics: [String] = [], logged: [API.LoggedError] = [],
  install: UUID, platform: API.Platform = .android(r8MapID: nil)
) async throws {
  let batch = try makeBatch(
    start: start, logs: logs, exits: exits, diagnostics: diagnostics, logged: logged,
    install: install, platform: platform, version: version, build: version)
  var response = try await sendRecords(server, key: key, batch)
  if response.status == 429 {
    try server.clock.advance(seconds: 1)
    response = try await sendRecords(server, key: key, batch)
  }
  guard response.status == 200 else {
    throw HarnessError(description: "a batch of \(version): \(response.status)")
  }
}

/// `count` sessions of the release, after its release step, from four installs, which deploys it at the third; the exit records, then the
/// diagnostics, then the logged errors, ride in the launches after those three, one a launch, so each arrives in the deploy's window (one sent
/// before the deploy's minute is outside it), or from the first when there are too few launches for that. The first two
/// sessions count in the deploy's window only in its minute, which the server's clock, standing still, stays in.
func launches(
  _ server: Server, key: String, version: String, count: Int, exits: [API.AndroidExit] = [],
  diagnostics: [String] = [], logged: [API.LoggedError] = [],
  platform: API.Platform = .android(r8MapID: nil)
) async throws {
  try await releaseStep(server, key: key, version: version, platform: platform)
  let installs = (0..<4).map { _ in UUID() }
  typealias Ride = (exits: [API.AndroidExit], diagnostics: [String], logged: [API.LoggedError])
  let reports: [Ride] =
    exits.map { ([$0], [], []) } + diagnostics.map { ([], [$0], []) }
    + logged.map { ([], [], [$0]) }
  let first = max(0, min(liveInstallsInTests, count - reports.count))
  for index in 0..<count {
    let rides = index >= first && index - first < reports.count
    let report: Ride = rides ? reports[index - first] : ([], [], [])
    try await sendRelease(
      server, key: key, version: version, start: true, exits: report.exits,
      diagnostics: report.diagnostics, logged: report.logged,
      install: installs[index % installs.count], platform: platform)
  }
  try await waitForTheWorker(server)
}
