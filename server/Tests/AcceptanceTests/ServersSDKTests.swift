import Foundation
import Testing
import Tracing
import VigilHarness
import VigilServer
import VigilServerWire

@testable import AcceptanceFixtures

/// A trace of the project `shop` as an agent reads it, by the `trace` tool.
struct ReadTrace {
  struct Operation: Equatable {
    /// The place in `operations`, from 1, of the one it began in: nil where it names none, `?` where that one is not
    /// stored.
    var parent: String?
    var service: String?
    var name: String?
    var outcome: String?
    var reason: String?
  }

  struct Line: Equatable {
    var service: String?
    /// The place of the operation it was logged in.
    var operation: String?
    var message: String?
  }

  var operations: [Operation]
  var lines: [Line]
}

func readTrace(_ server: Server, token: String, _ traceID: String) async throws -> ReadTrace {
  let answer = try await lines(
    server, token: token, ["trace", "--project", "shop", "--id", traceID])
  let services = try answer.records("instances").values("service")
  func service(_ row: Lines.Record) throws -> String? {
    try row.value("i").flatMap { Int($0) }.flatMap { services[$0 - 1] }
  }
  return ReadTrace(
    operations: try answer.records("operations").map { row in
      ReadTrace.Operation(
        parent: try row.value("parent"), service: try service(row),
        name: try row.value("name"), outcome: try row.value("outcome"),
        reason: try row.value("reason"))
    },
    lines: try answer.records("lines").map { row in
      ReadTrace.Line(
        service: try service(row), operation: try row.value("n"),
        message: try row.value("message"))
    })
}

/// How a trace was sampled, which no agent's answer says: RUNBOOK.md's query of one.
struct TraceSampling {
  struct Operation: Decodable {
    var name: String
    var sampled: Int
    var weight: Double
    var origin: String
  }

  struct Line: Decodable {
    var weight: Double
  }

  /// By name.
  var operations: [Operation]
  var lines: [Line]
}

func traceSampling(_ server: Server, _ traceID: String) throws -> TraceSampling {
  let rows = try runbookRows(server, "o.trace_id = ", [("?", "1"), ("<trace id>", traceID)])
  return TraceSampling(
    operations: try JSONDecoder().decode([TraceSampling.Operation].self, from: rows[0])
      .sorted { $0.name < $1.name },
    lines: try JSONDecoder().decode([TraceSampling.Line].self, from: rows[1]))
}

/// Runs `body` as a process of `service` with the servers' SDK, once it holds its settings: until then it samples nothing,
/// and its requests name no rate.
private func withSDK(
  _ server: Server, key: String, service: String,
  _ body: @escaping @Sendable (Vigil) async throws -> Void
) async throws {
  try await Vigil.run(
    Vigil.Configuration(
      url: server.url, key: key, service: service, version: c1, environment: .production,
      host: "web-1")
  ) { vigil in
    let holdsSettings = try await becomesTrue {
      headers(of: vigil.tracer.startSpan("ready", context: .topLevel), by: vigil)["tracestate"]
        != nil
    }
    guard holdsSettings else {
      throw HarnessError(description: "\(service) has no settings after \(waitedBeforeGivingUp)")
    }
    try await body(vigil)
  }
}

private struct Headers: Extractor, Injector {
  func extract(key: String, from carrier: [String: String]) -> String? { carrier[key] }
  func inject(_ value: String, forKey key: String, into carrier: inout [String: String]) {
    carrier[key] = value
  }
}

/// What a request made in `span` leaves with.
private func headers(of span: some Span, by vigil: Vigil) -> [String: String] {
  var headers: [String: String] = [:]
  vigil.tracer.inject(span.context, into: &headers, using: Headers())
  return headers
}

/// The span of a request that came with `headers`.
private func answered(_ name: String, _ headers: [String: String], by vigil: Vigil) -> some Span {
  var context = ServiceContext.topLevel
  vigil.tracer.extract(headers, into: &context, using: Headers())
  return vigil.tracer.startSpan(name, context: context, ofKind: .server)
}

/// A request that begins the trace `id`, from a caller no service of the project is.
private func beginning(_ id: String) -> [String: String] {
  ["traceparent": "00-\(id)-00f067aa0ba902b7-00"]
}

/// A trace a caller names, which says nothing of whether it is sampled.
private func callersTrace(_ last: Int) -> String { "4bf92f3577b34da6a3ce929d0e0e47a\(last)" }

/// Makes the project's service, as its first process's call for the settings does, and sets its rate.
private func makeService(_ server: Server, key: String, _ service: String, rate: String)
  async throws
{
  try await withSDK(server, key: key, service: service) { _ in }
  let set = try await server.run(["service", "set", "shop", service, "--rate", rate])
  guard set.end == .exited(0) else {
    throw HarnessError(description: "service set \(service): \(set.stdout) \(set.stderr)")
  }
}

/// The SDK's own reading of a name is vigil's: one it let through and vigil refuses would lose every batch of the server's,
/// and one it refuses alone would keep a server from starting.
@Test func aServersNameIsRefusedAtItsStartWhereVigilRefusesIt() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let longest = String(repeating: "a", count: 64)
    for (name, isTaken) in [
      ("shop-api", true), ("a", true), ("s3-", true), (longest, true), (longest + "a", false),
      ("", false), ("Shop", false), ("shop_api", false), ("shop api", false), ("-shop", false),
      ("3shop", false), ("shopé", false), ("shop\n", false), ("ios", false), ("android", false),
    ] {
      let process = API.ServerProcess(
        service: name, version: c1, environment: .debug, instance: UUID().uuidString.lowercased(),
        host: "web-1")
      let answer = try await server.send(
        .post, "/" + API.GetServerSettings.path,
        headers: [(name: "Authorization", value: "Bearer \(key)")],
        body: try OneRPCWire.json(
          of: API.GetServerSettings.Input(process: process), nameOfTheWhole: "the call"))
      #expect(answer.status == (isTaken ? 200 : 400), "vigil of \"\(name)\"")
      var starts = true
      do {
        try await Vigil.run(
          Vigil.Configuration(
            url: server.url, key: key, service: name, version: c1, environment: .debug,
            host: "web-1")
        ) { _ in }
      } catch SetUpRefusal.notAServersName(name) {
        starts = false
      }
      #expect(starts == isTaken, "the SDK of \"\(name)\"")
    }
  }
}

/// The least rate a service can have. The SDK draws for each trace, so one in a million of these tests' is sampled there.
private let oneInAMillion = "0.000001"

/// What a failure says that such a draw gives too.
private let orADraw: Comment =
  "a draw under the rate, one in a million for each trace, gives the same failure"

/// A request's trace is sent whole when anything in it fails, at a rate that samples none; and one with no problem is not.
@Test func aProblemsTraceIsSentWholeWhateverTheRate() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    try await makeService(server, key: key, "shop-api", rate: oneInAMillion)
    try await withSDK(server, key: key, service: "shop-api") { vigil in
      for (trace, fails) in [(callersTrace(1), false), (callersTrace(2), true)] {
        let request = answered("GET /cart", beginning(trace), by: vigil)
        let query = vigil.tracer.startSpan("SELECT cart", context: request.context)
        if fails {
          query.setStatus(SpanStatus(code: .error, message: "no such table"))
        }
        query.end()
        request.end()
      }
    }
    let agent = try await createToken(server, "daily-agent")
    #expect(try await readTrace(server, token: agent, callersTrace(1)).operations.isEmpty, orADraw)
    let whole = try await readTrace(server, token: agent, callersTrace(2)).operations
    #expect(whole.map(\.name) == ["GET /cart", "SELECT cart"])
    #expect(whole.map(\.outcome) == ["ok", "failed"])
    #expect(whole.map(\.reason) == [nil, "no such table"])
    // the caller is no service of the project's, and the query began in the request
    #expect(whole.map(\.parent) == ["?", "1"])
    // the failure counts for itself, and the request it was in for nothing
    let sampling = try traceSampling(server, callersTrace(2)).operations
    #expect(sampling.map(\.weight) == [0, 1], orADraw)
    #expect(sampling.map(\.sampled) == [0, 0], orADraw)
  }
}

/// The service a trace begins at decides, and those it reaches follow, at its rate and with it as the origin, sampled or
/// not: each by its own rate would leave a trace with a part missing.
@Test func aTraceSampledOnOneServerIsSampledOnEvery() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    try await makeService(server, key: key, "shop-api", rate: "1")
    try await makeService(server, key: key, "billing", rate: oneInAMillion)
    try await withSDK(server, key: key, service: "shop-api") { shop in
      try await withSDK(server, key: key, service: "billing") { billing in
        for (trace, first, second) in [
          (callersTrace(1), shop, billing), (callersTrace(2), billing, shop),
        ] {
          let begun = answered("begun", beginning(trace), by: first)
          answered("reached", headers(of: begun, by: first), by: second).end()
          begun.end()
        }
      }
    }
    // the first's own parent is the caller's, which is none of the project's
    let agent = try await createToken(server, "daily-agent")
    let sampled = try await readTrace(server, token: agent, callersTrace(1)).operations
    #expect(sampled.map(\.name) == ["begun", "reached"])
    #expect(sampled.map(\.service) == ["shop-api", "billing"])
    #expect(sampled.map(\.parent) == ["?", "1"])
    let sampling = try traceSampling(server, callersTrace(1)).operations
    #expect(sampling.map(\.origin) == ["shop-api", "shop-api"])
    #expect(sampling.map(\.sampled) == [1, 1])
    #expect(sampling.map(\.weight) == [1, 1])
    let other = try await readTrace(server, token: agent, callersTrace(2))
    #expect(
      other.operations.isEmpty, "outside billing's sample, and so outside shop-api's; \(orADraw)")
  }
}

@Test func aBodyAServersMethodDoesNotTakeIsRefusedByWhatItIsNot() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    for (path, input) in [
      (API.SendServerRecords.path, "a batch"), (API.GetServerSettings.path, "a settings call"),
    ] {
      let answer = try await server.send(
        .post, "/" + path, headers: [(name: "Authorization", value: "Bearer \(key)")],
        body: Data("{}".utf8))
      #expect(answer.status == 400)
      let detail = try errors(answer.body).first?.detail
      #expect(detail?.hasPrefix("the body is not \(input): ") == true, "\(detail ?? "none")")
    }
  }
}

/// What stops many a server cancels the task it runs in, in which no send would leave: what is queued goes all the same.
@Test func aServerStoppedByACancelledTaskSendsWhatItHolds() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let (served, serves) = AsyncStream<Void>.makeStream()
    let running = Task {
      // where it fails before it serves, too
      defer { serves.finish() }
      try await withSDK(server, key: key, service: "shop-api") { vigil in
        let request = answered("GET /cart", beginning(callersTrace(1)), by: vigil)
        request.setStatus(SpanStatus(code: .error, message: "no stock"))
        request.end()
        serves.finish()
        // until the cancel
        try await Task.sleep(for: .seconds(3_600))
      }
    }
    for await _ in served {}
    running.cancel()
    await #expect(throws: CancellationError.self) { try await running.value }
    let agent = try await createToken(server, "daily-agent")
    let read = try await readTrace(server, token: agent, callersTrace(1))
    #expect(read.operations.map(\.name) == ["GET /cart"])
  }
}

/// In a server set up as DESIGN.md says, whose logs and spans all go to this SDK: a send that made one would be followed by
/// another send. The process has its tracer only after the SDK's client was made, so what keeps the sends out of a tracer
/// set up before that is held by theSDKTracesNoSendWhereTheProcessHasATracer, in the SDK's own tests.
@Test func theSDKsOwnSendsMakeNoSpanOrLine() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    try await server.withTracedServer(service: "shop-api", key: key) { address in
      // the request the harness read its settings by is sent, and then this one: two sends after the first
      try await waitForJournal(server, #""msg":"ingest: stored""#)
      #expect(try await request(.get, "/cart", of: address).status == 200)
    }
    struct Stored: Decodable {
      var msg: String
      var operations: Int?
    }
    let stored = try server.journal().map {
      try JSONDecoder().decode(Stored.self, from: Data($0.utf8))
    }.filter { $0.msg == "ingest: stored" }
    #expect(stored.count >= 2)
    let operations = stored.reduce(0) { $0 + ($1.operations ?? 0) }
    #expect(operations == 2)
    let token = try await createToken(server, "daily-agent")
    let logs = try await server.run(
      ["logs", "--project", "shop", "--service", "shop-api"], environment: ["VIGIL_TOKEN=\(token)"])
    #expect(logs.stdout.contains("cart.read items=3"), "\(logs.stdout) \(logs.stderr)")
    #expect(!logs.stdout.contains("SendServerRecords"), "\(logs.stdout)")
  }
}

/// Read by the values themselves, in all that is stored of the spans and the lines, so that an attribute or a line's key
/// that Hummingbird gives another name is met here, and so is a value it writes into a name, a reason or a message: the SDK
/// leaves out by name what it knows.
@Test func nothingStoredHoldsARequestsQueryOrItsCallersAddress() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let caller = try await server.withTracedServer(service: "shop-api", key: key) { address in
      let answer = try await request(
        .get, "/caller?coupon=k3yword", of: address,
        headers: [(name: "User-Agent", value: "shop-app/3")])
      return String(decoding: answer.body, as: UTF8.self).split(separator: " ").map(String.init)
    }
    #expect(caller.first == "127.0.0.1", "the server's framework knew its caller: \(caller)")
    let port = try #require(caller.last)
    #expect(port != "0", "\(caller)")
    let stored = try storedSpansAndLines(server)
    let asked = try stored.ofTheCallersSpan
    for (key, value) in [
      ("http.request.method", "GET"), ("url.path", "/caller"),
      ("user_agent.original", "shop-app/3"),
      ("http.response.status_code", "200"),
    ] {
      // JSON may write "/" as "\/"
      let isKept = asked.replacingOccurrences(of: "\\/", with: "/").contains(
        #"{"key":"\#(key)","value":"\#(value)"}"#)
      #expect(isKept, "\(key) \(value) in \(asked)")
    }
    let line = try stored.ofTheCallersLine
    #expect(line.contains("/caller"), "\(line)")
    for left in ["coupon", "k3yword", "127.0.0.1", port] {
      #expect(!stored.text.contains(left), "\(left) in \(stored.text)")
    }
  }
}

/// Read by the values, as above: TracedServer has both of Hummingbird's middlewares record the three and `cache-control`,
/// which arrives, of the request on its span and in its line, and of the answer on the span.
@Test func nothingStoredHoldsAHeaderThatSignsAUserIn() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    try await server.withTracedServer(service: "shop-api", key: key) { address in
      let answer = try await request(
        .get, "/caller", of: address,
        headers: [
          (name: "Authorization", value: "Bearer s3cret-1"),
          (name: "Cookie", value: "session=s3cret-2"),
          (name: "Set-Cookie", value: "session=s3cret-3"),
          (name: "Cache-Control", value: "max-age=7"),
        ])
      #expect(answer.status == 200)
      let cookies = answer.headers.filter { $0.name.lowercased() == "set-cookie" }.map(\.value)
      #expect(cookies == ["session=s3cret-answered", "theme=s3cret-answered-too"])
    }
    let stored = try storedSpansAndLines(server)
    #expect(!stored.text.contains("s3cret"), "\(stored.text)")
    let asked = try stored.ofTheCallersSpan
    #expect(asked.contains("max-age=7"), "\(asked)")
    #expect(asked.contains("no-store"), "\(asked)")
    let line = try stored.ofTheCallersLine
    #expect(line.contains("max-age=7"), "\(line)")
  }
}

/// All that vigil stored of the spans and the lines but their times and ids, each on a line of its own.
private struct StoredSpansAndLines {
  var text: String

  /// Of a request of TracedServer's `/caller`.
  var ofTheCallersSpan: String {
    get throws { try first("span GET /caller ") }
  }
  /// Hummingbird's of that request.
  var ofTheCallersLine: String {
    get throws { try first("line Request ") }
  }

  private func first(_ start: String) throws -> String {
    let found = text.split(separator: "\n").first { $0.hasPrefix(start) }
    return String(try #require(found, "\(start)in \(text)"))
  }
}

private func storedSpansAndLines(_ server: Server) throws -> StoredSpansAndLines {
  StoredSpansAndLines(
    text: try command([
      "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path,
      """
      SELECT 'span ' || name || ' ' || ifnull(reason, '') || ' ' || attributes FROM operations
      UNION ALL SELECT 'line ' || message || ' ' || attributes FROM lines
      -- Hummingbird's word at its start of the address it listens on, which is the server's own
      WHERE message NOT LIKE 'Server started and listening on %'
      """,
    ]))
}

/// Each name is counted apart, so the paths a caller makes up are of one.
@Test func aRequestsOperationIsStoredUnderItsMethodAndItsRoute() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    try await server.withTracedServer(service: "shop-api", key: key) { address in
      for (method, path, status) in [
        (RequestMethod.get, "/orders", 200), (.post, "/orders", 500), (.get, "/made-up/1", 404),
        (.get, "/made-up/2", 404), (.post, "/made-up/3", 404),
      ] {
        let answer = try await request(method, path, of: address)
        #expect(answer.status == status, "\(path)")
      }
    }
    let stored = try command([
      "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path,
      "SELECT name, count(*) FROM operations WHERE name != 'GET /tracestate' GROUP BY 1 ORDER BY 1",
    ])
    #expect(
      stored.split(separator: "\n") == [
        "GET /orders|1", "GET NotFound|2", "POST /orders|1", "POST NotFound|1", "stock.reserve|1",
      ])
  }
}

#if os(Linux)
  /// Standard error is where the SDK says what vigil cannot be told, at a failed send and at a stop that loses a problem:
  /// one that takes no line stops neither the server nor its stop.
  @Test(arguments: UnwritableErrors.allCases)
  func aServerGoesOnWhenItsStandardErrorTakesNoLine(_ errors: UnwritableErrors) async throws {
    try await withFolder { folder in
      let end = try await withTracedServerUnheard(in: folder, errors: errors) { address in
        let answer = try await request(.post, "/orders", of: address)
        #expect(answer.status == 500)
      }
      // the harness's SIGTERM, by which it ends as it does with a standard error of its own
      #expect(end == .exited(0))
    }
  }

  /// The Android SDK, by which the Kotlin SDK is built: the test runs where the environment names it.
  private let androidHome = ProcessInfo.processInfo.environment["ANDROID_HOME"]

  /// An operation of the Kotlin SDK's, on the JVM, makes a request of a Hummingbird server with the servers' SDK: the
  /// operation, the server's spans and the lines it logged are one trace, sampled as the app's launch was, whatever the
  /// server's own rate. One request is answered, and one fails in a span of the server's.
  @Test(.enabled(if: androidHome != nil, "ANDROID_HOME names no Android SDK"))
  func anAppsFailedRequestAndTheServersLinesAreOneTrace() async throws {
    try await withServerOnTheMachinesClock { server in
      let appKey = try await createProject(server, "shop")
      let key = try await createServerKey(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      // the app's service is made by a batch of its own, so its rate is set before the first launch asks for it
      try await launches(server, key: appKey, version: "219", count: 1)
      let set = try await server.run(["service", "set", "shop", "android", "--rate", "0.8"])
      #expect(set.end == .exited(0), "\(set.stderr)")
      try await makeService(server, key: key, "shop-api", rate: oneInAMillion)

      // both in the test's own folder, so another run of it in this checkout reads neither
      let ids = server.folder.appending(path: "traces")
      // alone in its folder, which Gradle puts on the classpath of the Kotlin test
      let given = server.folder.appending(path: "given")
      try FileManager.default.createDirectory(at: given, withIntermediateDirectories: false)
      try await server.withTracedServer(service: "shop-api", key: key) { address in
        let android = checkout.appending(path: "e2e/android")
        try Data(
          """
          vigil=\(server.url.absoluteString)
          key=\(appKey)
          server=\(address.absoluteString)
          traces=\(ids.path)
          """.utf8
        ).write(to: given.appending(path: "given.properties"))
        try command(
          [
            // a cache of its own, as a run of every target has the e2e app's test build in this folder at the same time; abi
            // is that app's
            "./gradlew", "-q", "-Pabi=x86_64", "-PtraceGiven=\(given.path)", "--project-cache-dir",
            "build/trace/project-cache",
            ":vigil-sdk:testDebugUnitTest", "--rerun", "--tests", "vigil.sdk.TraceTest",
          ], in: android)
      }
      let traces = try String(contentsOf: ids, encoding: .utf8).split(separator: "\n")
        .map(String.init)
      #expect(traces.count == 2)

      let (answered, unanswered) = (try #require(traces.first), try #require(traces.last))
      let read = try await readTrace(server, token: agent, answered)
      #expect(read.operations.map(\.name) == ["GET /cart in the app", "GET /cart"])
      #expect(read.operations.map(\.service) == ["android", "shop-api"])
      #expect(read.operations.map(\.outcome) == ["ok", "ok"])
      #expect(read.operations.map(\.parent) == [nil, "1"])
      #expect(read.lines.map(\.message) == ["cart.read items=3"])

      let failed = try await readTrace(server, token: agent, unanswered)
      #expect(
        failed.operations.map(\.name) == [
          "POST /orders in the app", "POST /orders", "stock.reserve",
        ])
      #expect(failed.operations.map(\.service) == ["android", "shop-api", "shop-api"])
      #expect(failed.operations.map(\.outcome) == ["failed", "failed", "failed"])
      #expect(failed.operations.first?.reason == "http 500")
      #expect(failed.operations.map(\.parent) == [nil, "1", "2"])
      #expect(
        failed.lines == [
          ReadTrace.Line(
            service: "shop-api", operation: "3", message: "orders.place_fail reason=no_stock")
        ])

      let sampling = try [answered, unanswered].map { try traceSampling(server, $0) }
      let weights = sampling.map { $0.operations.map(\.weight) }
      #expect(weights == [[1.25, 1.25], [1, 1, 1]], "a problem's own stands for itself")
      #expect(sampling[0].lines.map(\.weight) == [1.25])
      let operations = sampling.flatMap(\.operations)
      #expect(Set(operations.map(\.origin)) == ["android"])
      #expect(Set(operations.map(\.sampled)) == [1])
      // the error it logged is a group's, by its site
      let groups = try await server.run(
        ["groups", "--project", "shop", "--service", "shop-api"] + wholeRun,
        environment: ["VIGIL_TOKEN=\(agent)"])
      #expect(groups.stdout.contains("orders.place_fail reason=no_stock"), "\(groups.stdout)")
    }
  }
#endif
