import Foundation
import Testing
import Tracing
import VigilHarness
import VigilServer
import VigilServerWire

@testable import AcceptanceFixtures

/// Runs `body` as a process of `service` with the servers' SDK.
private func withSDK(
  _ server: Server, key: String, service: String = "shop-api",
  _ body: @escaping @Sendable (Vigil) async throws -> Void
) async throws {
  try await Vigil.run(
    Vigil.Configuration(
      url: server.url, key: key, service: service, version: c1, environment: .production,
      host: "web-1"), body)
}

/// What each run that vigil stored was and how it ended, by name.
private let runsAsStored = """
  SELECT run_names.kind, run_names.name, run_ends.outcome, run_ends.word, runs.detail FROM runs
  JOIN run_ends ON run_ends.id = runs.end_id JOIN run_names ON run_names.id = run_ends.name_id
  ORDER BY run_names.name
  """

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
      let answer = try await server.send(
        .post, "/" + API.SendServerBatch.path,
        headers: [(name: "Authorization", value: "Bearer \(key)")],
        body: try OneRPCWire.json(
          of: API.SendServerBatch.Input(
            batchID: UUID().uuidString.lowercased(), sentAt: Date(),
            process: serverRun(service: name, environment: .debug), records: []),
          nameOfTheWhole: "the batch"))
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

/// Two servers of one project, the second asked by the first: each request is a run of its own service, and the two are one
/// trace, the second's run in the first's.
@Test func aTraceGoesOnFromOneServerToTheNext() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    try await withSDK(server, key: key) { shop in
      try await withSDK(server, key: key, service: "billing") { billing in
        let begun = answered("GET /cart", beginning(callersTrace(1)), by: shop)
        let work = shop.tracer.startSpan("cart.price", context: begun.context)
        answered("GET /price", headers(of: work, by: shop), by: billing).end()
        work.end()
        begun.end()
      }
    }
    try requireRows(
      server,
      """
      SELECT services.name, run_names.kind, run_names.name, lower(hex(run.trace_id)),
      ifnull((SELECT above.name FROM runs JOIN run_ends ON run_ends.id = end_id JOIN run_names AS above ON above.id = name_id
        WHERE runs.span_id = run.parent_span_id), lower(hex(run.parent_span_id)))
      FROM runs AS run JOIN run_ends ON run_ends.id = run.end_id JOIN run_names ON run_names.id = run_ends.name_id
      JOIN services ON services.id = run_names.service_id ORDER BY run_names.name
      """,
      is: [
        "shop-api|request|GET /cart|\(callersTrace(1))|00f067aa0ba902b7",
        "billing|request|GET /price|\(callersTrace(1))|cart.price",
        "shop-api|work|cart.price|\(callersTrace(1))|GET /cart",
      ])
  }
}

/// However many run at once, and however they are parted into batches: the hour's counts and the rows have each once.
@Test func everyRequestOfTenThousandIsCountedOnce() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    try await withSDK(server, key: key) { vigil in
      await withTaskGroup(of: Void.self) { group in
        for part in 0..<10 {
          group.addTask {
            for number in 0..<1_000 {
              let request = answered("/orders", [:], by: vigil)
              request.attributes["http.request.method"] = "GET"
              request.attributes["http.response.status_code"] = number % 10 == part ? 404 : 200
              request.end()
            }
          }
        }
      }
      // a stop has a bounded time, in which a slow machine may not send them all
      let areStored = try await becomesTrue {
        try stored(server, "SELECT count(*) >= 10000 FROM runs") == ["1"]
      }
      try #require(areStored)
    }
    try requireRows(
      server,
      """
      SELECT name, outcome, word, SUM(runs) FROM run_hours JOIN run_ends ON run_ends.id = end_id
      JOIN run_names ON run_names.id = name_id GROUP BY 1, 2, 3 ORDER BY 2
      """, is: ["GET /orders|ok||9000", "GET /orders|refused|http_404|1000"])
    try requireRows(
      server, "SELECT count(*), count(DISTINCT span_id) FROM runs", is: ["10000|10000"])
    try requireRows(server, "SELECT stopped_at IS NOT NULL FROM instances", is: ["1"])
    #expect(try filledByToday(server) == [])
  }
}

@Test func aBodyAServersMethodDoesNotTakeIsRefusedByWhatItIsNot() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    for (path, input) in [
      (API.SendServerBatch.path, "a batch"), (API.SendServerRecords.path, "a batch"),
      (API.GetServerSettings.path, "a settings call"),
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

/// What stops many a server cancels the task it runs in, in which no send would leave: what is queued goes all the same,
/// and where that ended the body by an error, nothing says that the process stopped as it was told to.
@Test func aServerStoppedByACancelledTaskSendsWhatItHolds() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let (served, serves) = AsyncStream<Void>.makeStream()
    let running = Task {
      // where it fails before it serves, too
      defer { serves.finish() }
      try await withSDK(server, key: key) { vigil in
        answered("GET /cart", beginning(callersTrace(1)), by: vigil).end()
        serves.finish()
        // until the cancel
        try await Task.sleep(for: .seconds(3_600))
      }
    }
    for await _ in served {}
    running.cancel()
    await #expect(throws: CancellationError.self) { try await running.value }
    try requireRows(server, runsAsStored, is: ["request|GET /cart|ok||"])
    try requireRows(server, "SELECT stopped_at IS NULL FROM instances", is: ["1"])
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
      #expect(try await request(.get, "/cart", of: address).status == 200)
      try await waitForJournal(server, #""msg":"ingest: batch stored""#)
      #expect(try await request(.get, "/cart", of: address).status == 200)
    }
    struct Stored: Decodable {
      var msg: String
      var runs: Int?
    }
    let stored = try server.journal().map {
      try JSONDecoder().decode(Stored.self, from: Data($0.utf8))
    }.filter { $0.msg == "ingest: batch stored" }
    #expect(stored.count >= 2)
    let runs = stored.reduce(0) { $0 + ($1.runs ?? 0) }
    #expect(runs == 2)
    try requireRows(
      server, runsAsStored, is: Array(repeating: "request|GET /cart|ok||", count: 2))
    // the one statement of each, which took a part of its time
    try requireRows(
      server,
      """
      SELECT calls ->> '$.rows[0].to', calls ->> '$.rows[0].name', calls ->> '$.rows[0].count', calls ->> 'count',
      outside_us, database_us <= duration_us FROM runs
      """, is: Array(repeating: "database|cart.items|1|1|0|1", count: 2))
  }
}

/// Read by the values themselves, in all that is stored of the runs, the errors and the lines before them, so that a line's
/// key that Hummingbird gives another name is met here, and so is a value it writes into a name or a message: the SDK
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
    let stored = try storedOfTheCallersRequest(server)
    #expect(stored.contains("GET /caller"), "\(stored)")
    #expect(stored.contains("caller.asked"), "\(stored)")
    // the line of Hummingbird's before it, whose path is what is left of the URI
    #expect(stored.contains(#"{"key":"hb.request.path","value":"/caller"}"#), "\(stored)")
    for left in ["coupon", "k3yword", "127.0.0.1", port, "shop-app/3"] {
      #expect(!stored.contains(left), "\(left) in \(stored)")
    }
  }
}

/// Read by the values, as above: TracedServer has both of Hummingbird's middlewares record the three and `cache-control`,
/// which arrives, of the request in its line.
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
    let stored = try storedOfTheCallersRequest(server)
    #expect(stored.contains("max-age=7"), "\(stored)")
    #expect(!stored.contains("s3cret"), "\(stored)")
  }
}

/// All that vigil stored of the runs and the errors of one request to TracedServer's `/caller`, but their times and ids.
/// The lines before the error are the request's own, so none is Hummingbird's of the address it listens on.
private func storedOfTheCallersRequest(_ server: Server) throws -> String {
  try stored(
    server,
    """
    SELECT run_names.kind || ' ' || name || ' ' || outcome || ' ' || word || ' ' || ifnull(detail, '') || ' ' || ifnull(calls, '')
    FROM runs JOIN run_ends ON run_ends.id = end_id JOIN run_names ON run_names.id = name_id
    UNION ALL SELECT symbolication || ' ' || attributes || ' ' || before FROM reports
    """
    // JSON may write "/" as "\/"
  ).joined(separator: "\n").replacingOccurrences(of: "\\/", with: "/")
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
    // Hummingbird throws what a route answers with a status, and records it
    try requireRows(
      server,
      """
      SELECT run_names.kind, name, outcome, word, detail, count(*) FROM runs JOIN run_ends ON run_ends.id = end_id
      JOIN run_names ON run_names.id = name_id GROUP BY 1, 2, 3, 4, 5 ORDER BY 2
      """,
      is: [
        "request|GET /orders|ok|||1", "request|GET NotFound|refused|http_404||2",
        "request|POST /orders|failed|http_500|HTTPError|1",
        "request|POST NotFound|refused|http_404||1",
        "work|stock.reserve|failed|unnamed|HTTPError|1",
      ])
  }
}

/// Each way that a run of a flow ends, with the request it is part of, and what its code says of the flow.
@Test func aFlowIsStoredWithItsEndItsCallerItsRequestAndItsRule() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    try await server.withTracedServer(service: "shop-api", key: key) { address in
      for (code, status) in [("right", 200), ("used", 200), ("wrong", 400), ("lost", 500)] {
        let answer = try await request(
          .post, "/phone/\(code)", of: address, headers: [(name: "X-Device", value: "d-\(code)")])
        #expect(answer.status == status, "\(code)")
      }
    }
    try requireRows(
      server,
      """
      SELECT run_names.name, part, outcome, word, detail, subject, caller, calls ->> '$.rows[0].name',
      (SELECT above.name || ' ' || (request.caller = runs.caller) || (request.request_id = runs.request_id) FROM runs AS request
        JOIN run_ends ON run_ends.id = request.end_id JOIN run_names AS above ON above.id = name_id
        WHERE request.span_id = runs.parent_span_id)
      FROM runs JOIN run_ends ON run_ends.id = end_id JOIN run_names ON run_names.id = name_id
      WHERE run_names.kind = 'flow' ORDER BY caller
      """,
      is: [
        "link_phone|sms|failed|unnamed|NoCodes|account 7|device:d-lost|codes.take|POST /phone/{code} 11",
        "link_phone|sms|ok|||account 7|device:d-right|codes.take|POST /phone/{code} 11",
        "link_phone|sms|refused|code_used|of today|account 7|device:d-used|codes.take|POST /phone/{code} 11",
        "link_phone|sms|refused|code_wrong||account 7|device:d-wrong|codes.take|POST /phone/{code} 11",
      ])
    try requireRows(
      server, "SELECT rule FROM run_names WHERE rule IS NOT NULL",
      is: [
        #"{"faults":["code_used"],"followedBy":[{"flow":"greet_phone","withinSeconds":600}],"longestSilenceSeconds":86400,"repeatedAfter":5}"#
      ])
    // the failed run is counted by its row alone
    try requireRows(server, "SELECT count(*) FROM reports", is: ["0"])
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
  /// operation, the server's runs and the error it logged, with the lines before it, are one trace. One request is answered, and one fails in a span of the
  /// server's.
  @Test(.enabled(if: androidHome != nil, "ANDROID_HOME names no Android SDK"))
  func anAppsFailedRequestAndTheServersErrorAreOneTrace() async throws {
    try await withServerOnTheMachinesClock { server in
      let appKey = try await createProject(server, "shop")
      let key = try await createServerKey(server, "shop")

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
      // each run beside the one it is part of: the app's side of a request is what the server's names
      try requireRows(
        server,
        """
        SELECT run_names.name, run_ends.outcome, run_ends.word, lower(hex(run.trace_id)),
        (SELECT above.name FROM runs JOIN run_ends ON run_ends.id = end_id JOIN run_names AS above ON above.id = name_id
          WHERE runs.trace_id = run.trace_id AND runs.span_id = run.parent_span_id)
        FROM runs AS run JOIN run_ends ON run_ends.id = run.end_id JOIN run_names ON run_names.id = run_ends.name_id
        ORDER BY run_names.name
        """,
        is: [
          "GET /cart|ok||\(answered)|GET /cart in the app", "GET /cart in the app|ok||\(answered)|",
          "POST /orders|failed|http_500|\(unanswered)|POST /orders in the app",
          "POST /orders in the app|failed|server|\(unanswered)|",
          "stock.reserve|failed|unnamed|\(unanswered)|POST /orders",
        ])
      // the error it logged is of the run that logged it, with the line that its request logged before
      try requireRows(
        server,
        """
        SELECT reports.trace_id, name, groups.title, json_array_length(reports.before),
        reports.before ->> '$[0].message'
        FROM reports JOIN groups ON groups.id = group_id JOIN runs ON lower(hex(runs.span_id)) = reports.span_id JOIN run_ends ON run_ends.id = end_id
        JOIN run_names ON run_names.id = name_id
        """,
        is: [
          "\(unanswered)|stock.reserve|TracedServer/Main.swift main(): orders.place_fail reason=no_stock|1|orders.place shop=7"
        ])
    }
  }
#endif
