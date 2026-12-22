import Foundation
import Testing
import VigilHarness
import VigilServerWire

private func process(service: String = "shop-api", version: String = c1) -> API.ServerProcess {
  API.ServerProcess(
    service: service, version: version, environment: .production,
    instance: UUID().uuidString.lowercased(), host: "web-1")
}

private func line(_ message: String, severity: API.ServerSeverity = .info) -> API.ServerLine {
  API.ServerLine(
    at: at(runStartMilliseconds), severity: severity, message: message, attributes: [])
}

private func send(
  _ server: Server, key: String, _ records: [API.ServerRecord], process: API.ServerProcess,
  batchID: UUID = UUID()
) async throws -> Response {
  try await server.send(
    .post, "/" + API.SendServerRecords.path,
    headers: [(name: "Authorization", value: "Bearer \(key)")],
    body: try OneRPCWire.encoder.encode(
      API.SendServerRecords.Input(
        batchID: batchID.uuidString.lowercased(), process: process, records: records)))
}

private func settings(_ server: Server, key: String, process: API.ServerProcess) async throws
  -> Response
{
  try await server.send(
    .post, "/" + API.GetServerSettings.path,
    headers: [(name: "Authorization", value: "Bearer \(key)")],
    body: try OneRPCWire.encoder.encode(API.GetServerSettings.Input(process: process)))
}

/// A deploy step registers the release by its version alone, before the process starts: the deploy its first record makes
/// has its range.
@Test func aServersBatchIsStoredAndAnsweredWithItsSettings() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let ci = try await createToken(server, "deploy-step", scope: "ci")
    let token = try await createToken(server, "daily-agent")
    func register(_ query: String) async throws -> Response {
      try await server.send(
        .post, "/api/v1/releases?project=shop&\(query)",
        headers: [(name: "Authorization", value: "Bearer \(ci)")], body: Data(c1.utf8))
    }
    #expect(try await register("service=shop-api&version=\(c1)").status == 200)
    let withBuild = try await register("service=shop-api&version=\(c1)&build=1")
    #expect(withBuild.status == 400)
    let words = String(decoding: withBuild.body, as: UTF8.self)
    #expect(words.contains("whose release is its version alone: leave build out"), "\(words)")

    let id = UUID()
    let root = API.Span(
      spanID: "00f067aa0ba902b7", parent: nil, name: "GET /orders", start: at(runStartMilliseconds),
      durationMicroseconds: 1_500, outcome: .ok, reason: nil, isPastBudget: false, attributes: [])
    func trace(_ id: String, sampledAt: Double?) -> API.ServerRecord {
      .trace(
        API.TracePart(
          traceID: id, origin: "shop-api", sampledAt: sampledAt, spans: [root], lines: []))
    }
    let answer = try await send(
      server, key: key,
      [
        .line(API.LooseLine(line: line("started"), errorSite: nil, sampledAt: 1, before: [])),
        trace("4bf92f3577b34da6a3ce929d0e0e4736", sampledAt: 1),
        trace("53995c3f42cd8ad84bf92f3577b34da6", sampledAt: nil),
      ], process: process(), batchID: id)
    #expect(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
    let output = try JSONDecoder().decode(API.SendServerRecords.Output.self, from: answer.body)
    #expect(output.batchID == id.uuidString.lowercased())
    #expect(output.settings.rate == 1)
    #expect(output.settings.threshold == .error)
    #expect(output.settings.origins.map(\.service) == ["shop-api"])
    #expect(output.settings.origins.map(\.rates) == [[1]])

    let rows = try await deploys(server, token: token)
    #expect(rows.map(\.service) == ["shop-api"])
    #expect(rows.map(\.version) == [c1])
    try await waitForJournal(server, #""msg":"ingest: stored""#)
    let storedLine = try server.journal().first { $0.contains(#""msg":"ingest: stored""#) }
    let journaled = try #require(storedLine)
    for field in [
      #""service":"shop-api""#, #""lines":1"#, #""deploy":"#,
      #""rate_not_held":0"#, #""operations":1"#, #""roots":1"#, #""left_out":1"#,
    ] {
      #expect(journaled.contains(field), "\(journaled)")
    }

    let asked = try await settings(server, key: key, process: process(version: c2))
    #expect(asked.status == 200, "\(String(decoding: asked.body, as: UTF8.self))")
    #expect(try await deploys(server, token: token).count == 2)
    // the second was never registered, which is the setup's one gap, with the step that fills it
    let setup = try await brief(server, token: token, "setup-shop")
    #expect(
      setup.contains("the deploy step registers the release before it starts"), "\(setup)")
    #expect(setup.contains("&service=shop-api&version=<version> with a ci token"), "\(setup)")
  }
}

/// Any app binary holds an app key: one forged record with it would make a service, or a deploy of a release.
@Test func aServerBatchWithAnAppsKeyIsRefused() async throws {
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    for refused in [
      // told by the path before the body is read: these bytes are no batch
      try await server.send(
        .post, "/" + API.SendServerRecords.path,
        headers: [(name: "Authorization", value: "Bearer \(appKey)")], body: Data("x".utf8)),
      try await settings(server, key: appKey, process: process()),
    ] {
      #expect(refused.status == 403)
      let body = String(decoding: refused.body, as: UTF8.self)
      #expect(body.contains("a server's call is refused with"), "\(body)")
      #expect(body.contains("vigil key create shop --kind server makes"), "\(body)")
    }
    let listed = try await server.run(["service", "list", "shop"])
    #expect(listed.stdout.contains("shop has no service yet"), "\(listed.stdout)")
  }
}

@Test func aServerBatchWithoutAVersionIsRefused() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let loose = API.LooseLine(line: line("a"), errorSite: nil, sampledAt: nil, before: [])
    let before = API.LooseLine(
      line: line("a"), errorSite: nil, sampledAt: 1,
      before: [API.ContextLine(line: line("b"), span: nil)])
    for (records, process, parameter, words) in [
      ([], process(version: ""), "process.version", "is empty"),
      ([], process(service: "android"), "process.service", "which name the apps"),
      ([.line(loose)], process(), "records[0].line", "neither sampledAt nor errorSite"),
      ([.line(before)], process(), "records[0].line.before", "send them with one that has an"),
    ] as [([API.ServerRecord], API.ServerProcess, String, String)] {
      let refused = try await send(server, key: key, records, process: process)
      #expect(refused.status == 400)
      let body = try JSONDecoder().decode(API.ErrorBody.self, from: refused.body)
      let error = try #require(body.errors.first)
      #expect(error.source?.parameter == parameter)
      #expect(error.detail.contains(words), "\(error.detail)")
    }
  }
}

/// A flood with the key any app binary holds shuts out no server of the project.
@Test func anAppsBurstLeavesTheServersTheirOwnRate() async throws {
  // the server's clock stands still, so every call is of one second
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    var statuses: [Int] = []
    for _ in 0..<201 {
      let answer = try await sendRecords(server, key: appKey, Data("{}".utf8))
      statuses.append(answer.status)
    }
    #expect(statuses.last == 429)
    #expect(try await settings(server, key: key, process: process()).status == 200)
  }
}

/// A server has no session and sends no crash: each text that shows its verdict says the root operations it was judged
/// on, and what of its operations was judged: this finding's look came before the window's end.
@Test func aServersVerdictIsSaidInRootOperations() async throws {
  let credentials = Credentials()
  func roots(_ server: Server, _ version: String, _ count: Int, error: String? = nil) async throws {
    let sent = try await send(
      server, key: await credentials.key,
      (0..<count).map { n in
        .trace(
          API.TracePart(
            traceID: UUID().uuidString.lowercased().replacing("-", with: ""), origin: "shop-api",
            sampledAt: 1,
            spans: [
              API.Span(
                spanID: "00f067aa0ba902b7", parent: nil, name: "GET /orders",
                start: at(runStartMilliseconds), durationMicroseconds: 1_500, outcome: .ok,
                reason: nil, isPastBudget: false, attributes: [])
            ], lines: []))
      }
        + (error.map { message in
          [
            .line(
              API.LooseLine(
                line: line(message, severity: .error),
                errorSite: API.ServerSite(
                  fileID: "Shop/Orders.swift", function: "place(_:)", line: 41), sampledAt: nil,
                before: []))
          ]
        } ?? []), process: process(version: version))
    #expect(sent.status == 200, "\(String(decoding: sent.body, as: UTF8.self))")
  }
  try await hourly([
    { server in
      _ = try await createProject(server, "shop")
      let key = try await createServerKey(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      await credentials.set(key: key, ci: "", agent: agent)
      try await roots(server, c1, 3)
    },
    { server in try await roots(server, c2, 2, error: "no stock") },
    { server in
      let environment = ["VIGIL_TOKEN=\(await credentials.agent)"]
      try await roots(server, c3, 1)
      try await waitForJournal(server, #""after_root_operations_sampled":2"#)
      let judged = try server.journal().first {
        $0.contains(#""after_root_operations_sampled":2"#)
      }
      let verdict = try #require(judged)
      #expect(verdict.contains(#""before_root_operations_sampled":3"#), "\(verdict)")
      #expect(verdict.contains(#""holds_a_whole_day":false"#), "\(verdict)")
      let deploys = try await server.run(
        ["deploys", "--project", "shop"], environment: environment)
      let timeline = try await server.run(
        ["timeline", "--project", "shop"], environment: environment)
      let brief = try await brief(server, token: await credentials.agent, "1")
      #expect(deploys.stdout.contains(#""root_operations_sampled":2"#), "\(deploys.stdout)")
      #expect(
        deploys.stdout.contains(#""root_operations_sampled_to_pass":1000"#), "\(deploys.stdout)")
      #expect(deploys.stdout.contains(#""holds_a_whole_day":false"#), "\(deploys.stdout)")
      #expect(timeline.stdout.contains(#""root_operations_sampled":3"#), "\(timeline.stdout)")
      #expect(
        brief.contains(
          "2.0 root operations (2 sampled) after it, against 3.0 root operations (3 sampled) of the"
        ),
        "\(brief)")
      #expect(brief.contains("judged no rate, duration or volume of an operation"), "\(brief)")
      for text in [verdict, deploys.stdout, timeline.stdout, brief] {
        #expect(!text.contains("session"), "\(text)")
        #expect(!text.contains("crashed"), "\(text)")
      }
    },
  ])
}

/// The runs of an operation that came in with one origin's traces, a number of them failed.
private struct OriginDay {
  var origin: String
  var name: String
  var runs: Int
  var failed: Int

  var records: [API.ServerRecord] {
    (0..<runs).map { n in
      .trace(
        API.TracePart(
          traceID: UUID().uuidString.lowercased().replacing("-", with: ""), origin: origin,
          sampledAt: 1,
          spans: [
            API.Span(
              spanID: "00f067aa0ba902b7",
              // an app's trace begins at its own operation, which the server's root was made by
              parent: origin == "shop-api"
                ? nil : .remote(API.ParentSpan(spanID: "a3ce929d0e0e4736")),
              name: name, start: at(runStartMilliseconds), durationMicroseconds: 1_500,
              outcome: n < failed ? .failed : .ok, reason: n < failed ? "http 500" : nil,
              isPastBudget: false, attributes: [])
          ], lines: []))
    }
  }
}

/// A server's operation is run by its own traces and by an app's. `GET /cart` fails as often as before in each, and more
/// often in all only because the app, whose runs fail more, runs it ten times as much: no finding. `POST /orders` fails
/// more in both, in neither by enough to tell it from chance, and in the two together by enough: one finding, whose brief
/// has each origin's runs. One server runs throughout: its daily pass, which each start runs, would find the first
/// release's failures before the second deploy.
@Test func aServersOperationsAreJudgedByOriginAndSummed() async throws {
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    func ran(_ version: String, _ days: [OriginDay]) async throws {
      for day in days {
        let sent = try await send(
          server, key: key, day.records, process: process(version: version))
        #expect(sent.status == 200, "\(String(decoding: sent.body, as: UTF8.self))")
      }
    }
    try await launches(server, key: appKey, version: "219", count: 1)
    try await ran(
      c1,
      [
        OriginDay(origin: "shop-api", name: "GET /cart", runs: 1_000, failed: 2),
        OriginDay(origin: "android", name: "GET /cart", runs: 100, failed: 20),
        OriginDay(origin: "shop-api", name: "POST /orders", runs: 1_000, failed: 4),
        OriginDay(origin: "android", name: "POST /orders", runs: 500, failed: 4),
      ])
    try server.clock.advance(seconds: 23 * hourSeconds)
    try await ran(
      c2,
      [
        OriginDay(origin: "shop-api", name: "GET /cart", runs: 1_000, failed: 2),
        OriginDay(origin: "android", name: "GET /cart", runs: 1_000, failed: 200),
        OriginDay(origin: "shop-api", name: "POST /orders", runs: 1_000, failed: 12),
        OriginDay(origin: "android", name: "POST /orders", runs: 500, failed: 12),
      ])
    // the second release's window, a day from its first record, has ended
    try server.clock.advance(seconds: 25 * hourSeconds)
    try await waitForJournal(server, #""after_root_operations_sampled":3500"#)

    let found = try await work(server, token: agent, all: true).filter { $0.rule != nil }
    #expect(found.map(\.rule) == ["failureRate"])
    let brief = try await brief(server, token: agent, try #require(found.first).id)
    #expect(brief.contains("POST /orders"), "\(brief)")
    for (origin, runs) in [("shop-api", 1_000), ("android", 500)] {
      #expect(
        brief.contains(
          "\(origin): \(runs).0 runs (\(runs) sampled, 12 of them problems) after, "
            + "\(runs).0 runs (\(runs) sampled, 4 of them problems) before"), "\(brief)")
    }
  }
}
