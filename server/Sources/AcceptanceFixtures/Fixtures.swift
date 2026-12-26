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

/// Runs a tool's command as an agent, answering how it ended and its output.
func verb(_ server: Server, token: String, _ arguments: [String]) async throws -> Run {
  try await server.run(arguments, environment: ["VIGIL_TOKEN=\(token)"])
}

/// Registers the release `version` (build the same) of the service, the fixtures' batches' `android` unless named.
func registerRelease(
  _ server: Server, ci: String, _ version: String, _ commits: [String], service: String = "android"
) async throws {
  let response = try await server.send(
    .post, "/api/v1/releases?project=shop&service=\(service)&version=\(version)&build=\(version)",
    headers: [(name: "Authorization", value: "Bearer \(ci)")],
    body: Data(commits.joined(separator: "\n").utf8))
  guard response.status == 200 else {
    throw HarnessError(description: "register \(version): \(response.status)")
  }
}

/// The SHAs of commits that tests name.
let c1 = "c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1"
let c2 = "c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2"

let hourSeconds: Int64 = 3_600
let daySeconds: Int64 = 86_400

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

/// An app's launch, of a version and a build that nobody registered.
func appLaunch(
  _ install: UUID = UUID(), startedAt: Int64 = runStartMilliseconds,
  environment: API.Environment = .production, version: String = "1.4.0", build: String = "212",
  platform: API.Platform = .android(r8MapID: nil)
) -> API.AppLaunch {
  API.AppLaunch(
    installID: install.uuidString.lowercased(), version: version, build: build,
    environment: environment, osVersion: "14", deviceModel: "Pixel 8",
    platform: platform, startedAt: at(startedAt))
}

/// An operation the app ended, of one trace.
func appRun(
  _ name: String = "checkout", _ outcome: API.Outcome = .ok, word: String? = nil,
  start: Int64 = runStartMilliseconds, microseconds: Int64 = 120_000,
  before: [API.LineBefore] = []
) -> API.AppRecord {
  .operation(
    API.AppOperation(
      name: name, traceID: "4bf92f3577b34da6a3ce929d0e0e4736", spanID: "00f067aa0ba902b7",
      start: at(start), durationMicroseconds: microseconds, outcome: outcome, word: word,
      before: before))
}

func appExit(_ exit: API.AndroidExit, before: [API.LineBefore] = []) -> API.AppRecord {
  .androidExit(API.AppExit(exit: exit, before: before))
}

/// A MetricKit payload that the system gave the app at the run's start.
func appDiagnostic(_ payload: String, before: [API.LineBefore] = []) -> API.AppRecord {
  .metricKitDiagnostic(
    API.AppDiagnostic(
      at: at(runStartMilliseconds), diagnostic: API.MetricKitDiagnostic(payloadJSON: payload),
      before: before))
}

/// The place where the app logs an error, unless a test says another.
let cartSaves = API.LogSite.jvm(
  API.JVMSite(frames: [
    API.JVMFrame(className: "app.shop.Cart", method: "save", file: "Cart.kt", line: 8)
  ]))

/// An error the app logged at a place of its own.
func appError(
  _ message: String = "cannot open", at time: Int64 = runStartMilliseconds,
  attributes: [API.Attribute] = [], count: Int = 1, site: API.LogSite = cartSaves,
  traceID: String? = nil, spanID: String? = nil, before: [API.LineBefore] = []
) -> API.AppRecord {
  .loggedError(
    API.AppError(
      at: at(time), severity: .error, message: message, attributes: attributes, count: count,
      site: site, traceID: traceID, spanID: spanID, before: before))
}

/// A line that came before a record.
func lineBefore(
  _ message: String, _ time: Int64 = runStartMilliseconds,
  attributes: [API.Attribute] = [API.Attribute(key: "screen", value: "cart")]
) -> API.LineBefore {
  API.LineBefore(at: at(time), severity: .info, message: message, attributes: attributes)
}

/// A batch as an app's SDK sends it: the launch's first when `launchStart`.
func appBatch(
  _ records: [API.AppRecord], launch: API.AppLaunch = appLaunch(), launchStart: Bool = false,
  sentAt: Int64 = runStartMilliseconds, id: UUID = UUID()
) throws -> Data {
  try OneRPCWire.json(
    of: API.SendBatch.Input(
      batchID: id.uuidString.lowercased(), sentAt: at(sentAt), launch: launch,
      launchStart: launchStart, records: records), nameOfTheWhole: "the batch")
}

/// Where an app's batch is sent, for a test of both APIs, whose types have one name.
let sendAppBatchPath = API.SendBatch.path

func sendAppBatch(_ server: Server, key: String, _ body: Data, gzipped: Bool = false) async throws
  -> Response
{
  var headers = [(name: "Authorization", value: "Bearer \(key)")]
  if gzipped {
    headers.append((name: "Content-Encoding", value: "gzip"))
  }
  return try await server.send(
    .post, "/" + sendAppBatchPath, headers: headers, body: gzipped ? try gzip(body) : body)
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
