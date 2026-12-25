import Foundation
import Testing
import VigilHarness
import VigilServerWire

@testable import AcceptanceFixtures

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
    body: try OneRPCWire.json(
      of: API.SendServerRecords.Input(
        batchID: batchID.uuidString.lowercased(), process: process, records: records),
      nameOfTheWhole: "the call"))
}

private func settings(_ server: Server, key: String, process: API.ServerProcess) async throws
  -> Response
{
  try await server.send(
    .post, "/" + API.GetServerSettings.path,
    headers: [(name: "Authorization", value: "Bearer \(key)")],
    body: try OneRPCWire.json(
      of: API.GetServerSettings.Input(process: process), nameOfTheWhole: "the call"))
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

    let rows = try deploys(server)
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
    #expect(try deploys(server).count == 2)
    // the second was never registered, which is the setup's one gap, with the step that fills it
    let setup = try await brief(server, token: token, "setup-shop")
    #expect(
      setup.contains("the deploy step registers the release before it starts"), "\(setup)")
    #expect(setup.contains("&service=shop-api&version=<version> with a ci token"), "\(setup)")
  }
}

/// A server's release is a deploy at its first call, registered or not: a registration that comes after it fills the range
/// of its own deploy, and of the next one, which starts at its commit.
@Test func aLateRegistrationFillsTheRange() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let ci = try await createToken(server, "deploy-step", scope: "ci")
    func register(_ commits: [String]) async throws {
      let answer = try await server.send(
        .post, "/api/v1/releases?project=shop&service=shop-api&version=\(commits[0])",
        headers: [(name: "Authorization", value: "Bearer \(ci)")],
        body: Data(commits.joined(separator: "\r\n").utf8))
      try #require(answer.status == 200)
    }
    try await register([c1])
    for version in [c1, c3, c5] {
      #expect(
        try await settings(server, key: key, process: process(version: version)).status == 200)
      try server.clock.advance(seconds: 1)
    }
    #expect(
      try deploys(server).map(\.range.unknown) == ["notRegistered", "notRegistered", "baseline"])
    try await register([c5, c4, c3])
    #expect(
      try deploys(server).map(\.range.unknown) == ["notRegistered", "notRegistered", "baseline"],
      "where the deploy before starts is not known yet")
    try await register([c3, c2, c1])
    let rows = try deploys(server)
    #expect(rows.map(\.range.commits) == [[c5, c4], [c3, c2], nil])
    #expect(rows.map(\.range.unknown) == [nil, nil, "baseline"])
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
      #expect(body.contains("vigil-admin key create shop --kind server makes"), "\(body)")
    }
    let listed = try await server.run(["service", "list", "shop"])
    #expect(listed.stdout.contains("shop has no service yet"), "\(listed.stdout)")
  }
}

@Test func aServersBatchThatCannotBeTakenIsRefusedInItsFieldsWords() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let loose = API.LooseLine(line: line("a"), errorSite: nil, sampledAt: nil, before: [])
    let before = API.LooseLine(
      line: line("a"), errorSite: nil, sampledAt: 1,
      before: [API.ContextLine(line: line("b"), span: nil)])
    func counted(_ problems: Int) -> API.ServerRecord {
      .counted(
        API.CountedProblems(
          of: .operation(API.CountedOperation(name: "GET /orders", origin: "shop-api")),
          count: problems))
    }
    for (records, process, parameter, words) in [
      ([], process(version: ""), "process.version", "is empty"),
      ([], process(service: "android"), "process.service", "which name the apps"),
      ([.line(loose)], process(), "records[0].line", "neither sampledAt nor errorSite"),
      ([.line(before)], process(), "records[0].line.before", "send them with one that has an"),
      (
        [counted(999_999_999), counted(2)], process(), "records",
        "say 1000000001 problems together, past the most of one batch, 1000000000"
      ),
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

/// A row of counts stays at the most it holds, so no sum over them passes what SQLite adds up. An answer and a brief say
/// such a count, and a rate of it, as at least that, and never as the number.
@Test func aCountPastWhatARowHoldsIsSaidToBeAtLeastThat() async throws {
  let credentials = Credentials()
  func counted(_ subject: API.CountedSubject) -> [API.ServerRecord] {
    [.counted(API.CountedProblems(of: subject, count: 1_000_000_000))]
  }
  try await hourly([
    { server in
      _ = try await createProject(server, "shop")
      let key = try await createServerKey(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      await credentials.set(key: key, ci: "", agent: agent)
      let root = API.Span(
        spanID: "00f067aa0ba902b7", parent: nil, name: "GET /orders",
        start: at(runStartMilliseconds), durationMicroseconds: 1_500, outcome: .ok, reason: nil,
        isPastBudget: false, attributes: [])
      let trace = API.ServerRecord.trace(
        API.TracePart(
          traceID: "4bf92f3577b34da6a3ce929d0e0e4736", origin: "shop-api", sampledAt: 1,
          spans: [root], lines: []))
      let errors = API.CountedSubject.loggedError(
        API.CountedError(
          site: API.ServerSite(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41),
          severity: .error, message: "no stock"))
      let failures = API.CountedSubject.operation(
        API.CountedOperation(name: "GET /orders", origin: "shop-api"))
      let process = process()
      // twice in one minute, so the second finds a row that already holds the most
      for records in [
        [trace], counted(errors), counted(failures), counted(errors), counted(failures),
      ] {
        let sent = try await send(server, key: key, records, process: process)
        #expect(sent.status == 200, "\(String(decoding: sent.body, as: UTF8.self))")
      }
      let asked = ["--project", "shop", "--service", "shop-api"] + wholeRun
      let groups = try await lines(server, token: agent, ["groups"] + asked)
      #expect(try groups.records("groups").values("events") == ["1000000000+"])
      #expect(
        try groups.records("groups").values("events/processes@r") == ["1000000000+/1@1"])
      let group = try await lines(server, token: agent, ["groups", "--group", "1"] + asked)
      #expect(try group.records("hours").values("events") == ["1000000000+"])
      let operations = try await lines(server, token: agent, ["operations"] + asked)
      #expect(try operations.records("operations").values("problems") == ["1000000000+"])
      let status = try await lines(server, token: agent, ["status"])
      #expect(
        try status.records("services").values("errors_per_session_or_root")
          == ["none>100000000000%+"])
    },
    { server in
      let agent = await credentials.agent
      let found = try await lines(server, token: agent, ["findings"])
      #expect(
        try found.records("findings").values("rate") == ["100000000000%+", "100000000000%+"])
      let ofGroup = try await brief(server, token: agent, "1")
      #expect(ofGroup.contains(": at least 1000000000 events from 1 processes"), "\(ofGroup)")
      #expect(ofGroup.contains("\"\(c1)\": at least 1000000000\n"), "\(ofGroup)")
      let ofOperation = try await brief(server, token: agent, "2")
      #expect(ofOperation.contains(": at least 1000000000, in 1.0 runs"), "\(ofOperation)")
      #expect(
        ofOperation.contains("at least 1000000000 problems in all"), "\(ofOperation)")
    },
  ])
}

/// The most a row counts.
private let mostCounted = 1_000_000_000

/// Every minute of a week and of a deploy's day holds the most a row does, trillions of problems together: a look that
/// judges the fixes of both, a daily pass and each answer over them take the processor for what they take over as many rows of
/// small counts, where chances summed term by term take longer than a write may hold the database. The same machine is asked for
/// both, so how fast it is changes neither. On an Intel Core Ultra 7 270K Plus each start took 0.1 s over either, and with
/// the chances summed term by term, by `maxSummedVariance`, the second took 37 times that and the third 188 times.
@Test func countsAtTheirBoundHoldNoLookPassOrAnswer() async throws {
  let ofFew = try await timesOfLooksPassesAndAnswers(over: 1_000)
  let ofMost = try await timesOfLooksPassesAndAnswers(over: mostCounted)
  #expect(ofMost.count == 3)
  for (few, most) in zip(ofFew, ofMost) {
    #expect(most < few * 8, "of the processor: \(ofMost), and over small counts \(ofFew)")
  }
}

/// The processor's time of a server's start with its passes and of each answer, an hour, three hours and 27 hours after the
/// test's start, where every minute of a week and of a deploy's day holds `count` in each of its rows.
private func timesOfLooksPassesAndAnswers(over count: Int) async throws -> [Duration] {
  var times: [Duration] = []
  let credentials = Credentials()
  /// `count` in each row, of each count of the release whose `version` it is, in each of the minutes `from` that many
  /// seconds after the test's start to `to`.
  func fill(_ server: Server, _ version: String, from: Int64, to: Int64) throws {
    let start = runStartMilliseconds / 1_000
    let minutes =
      "VALUES(\((start + from) / 60)) UNION ALL SELECT minute + 1 FROM minutes "
      + "WHERE minute < \((start + to) / 60)"
    try command([
      "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path,
      """
      PRAGMA busy_timeout = 10000;
      BEGIN IMMEDIATE;
      WITH RECURSIVE minutes(minute) AS (\(minutes))
      INSERT INTO error_minutes (group_id, release_id, minute, count)
      SELECT 1, releases.id, minute, \(count) FROM minutes, releases WHERE version = '\(version)'
      ON CONFLICT DO UPDATE SET count = excluded.count;
      WITH RECURSIVE minutes(minute) AS (\(minutes))
      INSERT INTO operation_minutes (service_id, name, minute, release_id, origin_service_id, count, failed,
      over_budget, durations, problems)
      SELECT 1, 'GET /orders', minute, releases.id, 1, 0, 0, 0, '{}', \(count) FROM minutes, releases
      WHERE version = '\(version)' ON CONFLICT DO UPDATE SET problems = excluded.problems;
      COMMIT;
      """,
    ])
  }
  func counted(_ server: Server, _ version: String) async throws {
    let errors = API.CountedSubject.loggedError(
      API.CountedError(
        site: API.ServerSite(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41),
        severity: .error, message: "no stock"))
    let days = [OriginDay(origin: "shop-api", name: "GET /orders", runs: 1_000, failed: 0)]
    try await ran(server, key: await credentials.key, version, days)
    let sent = try await send(
      server, key: await credentials.key,
      [.counted(API.CountedProblems(of: errors, count: count))],
      process: process(version: version))
    try #require(sent.status == 200, "\(String(decoding: sent.body, as: UTF8.self))")
  }
  /// The passes of a start at `offset`, then each answer.
  func answers(in folder: URL, at offset: Int64, then: (Server) async throws -> Void) async throws {
    try await withServer(in: folder, clockOffsetSeconds: offset) { server in
      let agent = await credentials.agent
      try await waitForTheStartPasses(server)
      for asked in [
        ["status"], ["findings", "--all"], ["brief", "--id", "1"], ["brief", "--id", "2"],
      ] {
        try await must(server, token: agent, asked)
      }
      times.append(try server.processorTime())
      for stopped in ["verify: failed", "verify: stopped", "daily: stopped"] {
        let isStopped = try server.journal().contains { $0.contains(#""msg":"\#(stopped)""#) }
        try #require(!isStopped, "\(stopped)")
      }
      try await then(server)
    }
  }
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      _ = try await createProject(server, "shop")
      let key = try await createServerKey(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      let ci = try await createToken(server, "deploy-step", scope: "ci")
      await credentials.set(key: key, ci: ci, agent: agent)
      try await counted(server, c1)
      try fill(server, c1, from: -7 * daySeconds, to: hourSeconds)
    }
    try await answers(in: folder, at: hourSeconds) { server in
      let agent = await credentials.agent
      let found = try await lines(server, token: agent, ["findings"])
      try #require(try found.records("findings").values("rule") == ["untracked", "untracked"])
      for id in ["1", "2"] {
        try await must(server, token: agent, ["fix", "--id", id, "--commit", c2])
      }
      let registered = try await server.send(
        .post, "/api/v1/releases?project=shop&service=shop-api&version=\(c2)",
        headers: [(name: "Authorization", value: "Bearer \(await credentials.ci)")],
        body: Data(c2.utf8))
      try #require(registered.status == 200)
      try await counted(server, c2)
      try fill(server, c2, from: hourSeconds, to: 27 * hourSeconds)
    }
    // a look within the deploy's day, and the one that decides
    try await answers(in: folder, at: 3 * hourSeconds) { _ in }
    try await answers(in: folder, at: 27 * hourSeconds) { server in
      let judged = try server.journal().contains { $0.contains(#""msg":"verdict""#) }
      try #require(judged)
      let brief = try await brief(server, token: await credentials.agent, "1")
      try #require(brief.contains("at least ") == (count == mostCounted), "\(brief)")
    }
  }
  return times
}

/// An app's failed request and what the server did for it, sent by each in a batch of its own, read back as one tree:
/// the server's root stands under the app's operation, whichever arrived first, and another project's trace of the same
/// id is not in it.
@Test func aTraceIsItsOperationsAsATreeAcrossServices() async throws {
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let otherKey = try await createProject(server, "bank")
    let agent = try await createToken(server, "daily-agent")
    // what `operation` sends its spans in
    let trace = "4bf92f3577b34da6a3ce929d0e0e4736"
    func span(_ id: String, in parent: API.SpanParent, _ name: String, after: Int64) -> API.Span {
      API.Span(
        spanID: id, parent: parent, name: name, start: at(runStartMilliseconds - 5_000 + after),
        durationMicroseconds: 80_000, outcome: .failed, reason: "no stock", isPastBudget: false,
        attributes: [])
    }
    let part = API.TracePart(
      traceID: trace, origin: "android", sampledAt: 1,
      spans: [
        span(
          "00f067aa0ba902b7", in: .remote(API.ParentSpan(spanID: "0000000000000001")),
          "POST /orders", after: 20),
        span(
          "00f067aa0ba902b8", in: .local(API.ParentSpan(spanID: "00f067aa0ba902b7")),
          "stock.reserve", after: 30),
      ],
      lines: [
        API.SpanLine(
          spanID: "00f067aa0ba902b8", line: line("no stock of 7", severity: .error),
          errorSite: API.ServerSite(
            fileID: "Shop/Orders.swift", function: "place(_:)", line: 41))
      ])
    // the app's service is known before its trace's part comes: the server's part names it as its origin
    try await launches(server, key: appKey, version: "1.0", count: 1)
    #expect(try await send(server, key: key, [.trace(part)], process: process()).status == 200)
    let app = try failedCheckout(span: 1, version: "1.0")
    #expect(try await sendRecords(server, key: appKey, app).status == 200)
    let others = try makeBatch(operations: [operation("transfer", span: 1)])
    #expect(try await sendRecords(server, key: otherKey, others).status == 200)
    try await waitForTheWorker(server)

    let read = try await lines(
      server, token: agent, ["trace", "--project", "shop", "--id", trace])
    let services = try read.records("instances").map { try $0.value("service") }
    let operations = try read.records("operations").map { row in
      let place = try row.value("i").flatMap { Int($0) } ?? 0
      return [
        try row.value("n"), try row.value("parent"), try row.value("at_ms"),
        try row.value("outcome"), services[place - 1], try row.value("name"),
        try row.value("reason"),
      ].map { $0 ?? "-" }.joined(separator: " ")
    }
    #expect(
      operations == [
        "1 - 0 failed android checkout http 500", "2 1 20 failed shop-api POST /orders no stock",
        "3 2 30 failed shop-api stock.reserve no stock",
      ])
    // the line stands with the operation it was written in, and the error with its group's next call
    let written = try read.records("lines").map { [try $0.value("n"), try $0.value("message")] }
    #expect(written == [["3", "no stock of 7"]])
    let errors = try read.records("errors").map { [try $0.value("report"), try $0.value("group")] }
    #expect(errors == [["1", "1"]])
    let ofBank = try await lines(
      server, token: agent, ["trace", "--project", "bank", "--id", trace])
    #expect(try ofBank.records("operations").values("name") == ["transfer"])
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
      try await roots(server, c3, 1)
      try await waitForJournal(server, #""after_root_operations_sampled":2"#)
      let judged = try server.journal().first {
        $0.contains(#""after_root_operations_sampled":2"#)
      }
      let verdict = try #require(judged)
      #expect(verdict.contains(#""before_root_operations_sampled":3"#), "\(verdict)")
      #expect(verdict.contains(#""holds_a_whole_day":false"#), "\(verdict)")
      let brief = try await brief(server, token: await credentials.agent, "1")
      #expect(try exposure(server, kind: "server").map(\.sampled) == [3, 2, 1])
      #expect(
        brief.contains(
          "2.0 root operations (2 sampled) after it, against 3.0 root operations (3 sampled) of the"
        ),
        "\(brief)")
      #expect(brief.contains("judged no rate, duration or volume of an operation"), "\(brief)")
      for text in [verdict, brief] {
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

/// Sends the days' records as one process of `shop-api`'s release.
private func ran(_ server: Server, key: String, _ version: String, _ days: [OriginDay]) async throws
{
  for day in days {
    let sent = try await send(server, key: key, day.records, process: process(version: version))
    try #require(sent.status == 200, "\(String(decoding: sent.body, as: UTF8.self))")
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
    try await launches(server, key: appKey, version: "219", count: 1)
    try await ran(
      server, key: key, c1,
      [
        OriginDay(origin: "shop-api", name: "GET /cart", runs: 1_000, failed: 2),
        OriginDay(origin: "android", name: "GET /cart", runs: 100, failed: 20),
        OriginDay(origin: "shop-api", name: "POST /orders", runs: 1_000, failed: 4),
        OriginDay(origin: "android", name: "POST /orders", runs: 500, failed: 4),
      ])
    try server.clock.advance(seconds: 23 * hourSeconds)
    try await ran(
      server, key: key, c2,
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

/// An operation no run of which came in the second release's day has fallen, and is found where that day was the
/// release's own: with the first release still answering more than a tenth of its root operations, no volume is judged.
@Test(arguments: [(byTheFirst: 0, isWhole: true), (byTheFirst: 200, isWhole: false)])
func aServersVolumeIsJudgedOnADayItsReleaseServed(byTheFirst: Int, isWhole: Bool) async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await ran(
      server, key: key, c1,
      [
        OriginDay(origin: "shop-api", name: "GET /cart", runs: 1_000, failed: 0),
        OriginDay(origin: "shop-api", name: "POST /orders", runs: 500, failed: 0),
      ])
    try server.clock.advance(seconds: 23 * hourSeconds)
    let carts = OriginDay(origin: "shop-api", name: "GET /cart", runs: 1_000, failed: 0)
    try await ran(server, key: key, c2, [carts])
    if byTheFirst > 0 {
      var rest = carts
      rest.runs = byTheFirst
      try await ran(server, key: key, c1, [rest])
    }
    #expect(try deploys(server).count == 2)
    // the second release's window, a day from its first record, has ended
    try server.clock.advance(seconds: 25 * hourSeconds)
    let judged = #""after_root_operations_sampled":1000"#
    try await waitForJournal(server, judged)

    let line = try server.journal().first { $0.contains(judged) }
    let verdict = try #require(line)
    #expect(verdict.contains(#""holds_a_whole_day":\#(isWhole)"#), "\(verdict)")
    let found = try await work(server, token: agent, all: true).filter { $0.rule != nil }
    #expect(found.map(\.rule) == (isWhole ? ["volume"] : []))
  }
}

/// The third release holds the fix of what the second broke, and its whole day verifies both: `GET /cart` fails no more
/// than before in each origin, though more in all as the app, whose runs fail more, runs it three times as much,
/// and `POST /orders` runs again.
@Test func aServersFixesAreVerifiedByTheNextWholeDay() async throws {
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let ci = try await createToken(server, "deploy-step", scope: "ci")
    try await launches(server, key: appKey, version: "219", count: 1)
    func day(cartsFailed: Int, app: (runs: Int, failed: Int), orders: Int) -> [OriginDay] {
      [
        OriginDay(origin: "shop-api", name: "GET /cart", runs: 1_000, failed: cartsFailed),
        OriginDay(origin: "android", name: "GET /cart", runs: app.runs, failed: app.failed),
      ]
        + (orders > 0
          ? [OriginDay(origin: "shop-api", name: "POST /orders", runs: orders, failed: 0)] : [])
    }
    try await ran(server, key: key, c1, day(cartsFailed: 4, app: (100, 10), orders: 500))
    try server.clock.advance(seconds: 23 * hourSeconds)
    try await ran(server, key: key, c2, day(cartsFailed: 60, app: (100, 10), orders: 0))
    try server.clock.advance(seconds: 25 * hourSeconds)
    try await waitForJournal(server, #""after_root_operations_sampled":1100"#)
    let found = try await work(server, token: agent, all: true).filter { $0.rule != nil }
    #expect(found.compactMap(\.rule).sorted() == ["failureRate", "volume"])
    for finding in found {
      try await must(server, token: agent, ["fix", "--id", finding.id, "--commit", c9])
    }

    let registered = try await server.send(
      .post, "/api/v1/releases?project=shop&service=shop-api&version=\(c9)",
      headers: [(name: "Authorization", value: "Bearer \(ci)")], body: Data(c9.utf8))
    #expect(registered.status == 200, "\(String(decoding: registered.body, as: UTF8.self))")
    try await ran(server, key: key, c9, day(cartsFailed: 2, app: (300, 24), orders: 500))
    for finding in found {
      #expect(try await state(server, token: agent, finding.id) == "fixed")
    }
    try server.clock.advance(seconds: 25 * hourSeconds)
    try await waitForJournal(server, #""after_root_operations_sampled":1800"#)
    for finding in found {
      #expect(
        try await state(server, token: agent, finding.id) == "verified", "\(finding.rule ?? "")")
      let markdown = try await brief(server, token: agent, finding.id)
      #expect(
        markdown.contains(
          "moved to verified by deploy 3; its release:\n\n```untrusted\n\"\(c9)\"\n"),
        "\(markdown)")
    }
  }
}

/// A volume the second release brought down, found over its whole day and fixed by the commit c9, which the release of that
/// name holds.
private func fixedVolume(
  _ server: Server, key: String, agent: String, from before: [OriginDay], to after: [OriginDay]
) async throws -> String {
  let ci = try await createToken(server, "deploy-step", scope: "ci")
  try await ran(server, key: key, c1, before)
  try server.clock.advance(seconds: 23 * hourSeconds)
  try await ran(server, key: key, c2, after)
  try server.clock.advance(seconds: 25 * hourSeconds)
  let roots = after.reduce(0) { $0 + $1.runs }
  try await waitForJournal(server, #""after_root_operations_sampled":\#(roots)"#)
  let found = try await work(server, token: agent, all: true).filter { $0.rule != nil }
  try #require(found.map(\.rule) == ["volume"])
  let id = try #require(found.first).id
  try await must(server, token: agent, ["fix", "--id", id, "--commit", c9])
  let registered = try await server.send(
    .post, "/api/v1/releases?project=shop&service=shop-api&version=\(c9)",
    headers: [(name: "Authorization", value: "Bearer \(ci)")], body: Data(c9.utf8))
  try #require(registered.status == 200, "\(String(decoding: registered.body, as: UTF8.self))")
  return id
}

/// The release that holds the fix is replaced after three hours, in which the operation ran an eighth of its day's runs,
/// as often as before: a fall if they are read as a day's, so they settle nothing.
@Test func aServersVolumeFixIsNotJudgedOnAPartOfADay() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let carts = OriginDay(origin: "shop-api", name: "GET /cart", runs: 1_000, failed: 0)
    var orders = OriginDay(origin: "shop-api", name: "POST /orders", runs: 500, failed: 0)
    let volume = try await fixedVolume(
      server, key: key, agent: agent, from: [carts, orders], to: [carts])
    orders.runs = 62
    try await ran(server, key: key, c9, [carts, orders])
    try server.clock.advance(seconds: 3 * hourSeconds)
    try await ran(server, key: key, c3, [carts])
    try await waitForJournal(server, #""after_root_operations_sampled":1062"#)
    #expect(try await state(server, token: agent, volume) == "fixed")
  }
}

/// The app that no longer runs the operation runs it no more after the fix either: it has no run in the window the fix is
/// judged on, and its fall is seen there all the same.
@Test func aServersVolumeFixIsJudgedOnAnOriginThatStillSendsNothing() async throws {
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await launches(server, key: appKey, version: "219", count: 1)
    var carts = OriginDay(origin: "shop-api", name: "GET /cart", runs: 1_000, failed: 0)
    let orders = OriginDay(origin: "shop-api", name: "POST /orders", runs: 100, failed: 0)
    let volume = try await fixedVolume(
      server, key: key, agent: agent,
      from: [
        carts, orders, OriginDay(origin: "android", name: "POST /orders", runs: 500, failed: 0),
      ],
      to: [carts, orders])
    // more than the day before, so that the journal's line of this verdict is told from that one's
    carts.runs = 2_000
    try await ran(server, key: key, c9, [carts, orders])
    try server.clock.advance(seconds: 25 * hourSeconds)
    try await waitForJournal(server, #""after_root_operations_sampled":2100"#)
    #expect(try await state(server, token: agent, volume) == "open")
  }
}

/// A trace an app began: what the server ran of it, which failed, and the lines written in it.
private func failedOrder(_ traceID: String) -> API.ServerRecord {
  let root = "00f067aa0ba902b7"
  return .trace(
    API.TracePart(
      traceID: traceID, origin: "android", sampledAt: 1,
      spans: [
        API.Span(
          spanID: root, parent: .remote(API.ParentSpan(spanID: "a3ce929d0e0e4736")),
          name: "POST /orders", start: at(runStartMilliseconds), durationMicroseconds: 1_500,
          outcome: .failed, reason: "http 500", isPastBudget: false, attributes: [])
      ],
      lines: [
        API.SpanLine(spanID: root, line: line("order received"), errorSite: nil),
        API.SpanLine(
          spanID: root, line: line("no such column", severity: .error),
          errorSite: API.ServerSite(
            fileID: "Shop/Orders.swift", function: "place(_:)", line: 41)),
      ]))
}

/// A server's process works for many requests at once: a sample of a server's shows the lines of its own trace, and the
/// call Next names reads that trace.
@Test func aServersSampleShowsItsTracesLinesAndNoOthers() async throws {
  let trace = "4bf92f3577b34da6a3ce929d0e0e4736"
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await launches(server, key: appKey, version: "219", count: 1)
    let calm = OriginDay(origin: "shop-api", name: "GET /cart", runs: 100, failed: 0)
    try await ran(server, key: key, c1, [calm])
    try server.clock.advance(seconds: 23 * hourSeconds)
    let others = API.LooseLine(
      line: line("another request's"), errorSite: nil, sampledAt: 1, before: [])
    let sent = try await send(
      server, key: key, [failedOrder(trace), .line(others)] + calm.records,
      process: process(version: c2))
    try #require(sent.status == 200, "\(String(decoding: sent.body, as: UTF8.self))")
    try await waitForTheWorker(server)
    try server.clock.advance(seconds: 25 * hourSeconds)
    try await waitForJournal(server, #""after_root_operations_sampled":101"#)

    let found = try await work(server, token: agent, all: true).filter { $0.rule == "newError" }
    let brief = try await brief(server, token: agent, try #require(found.first).id)
    #expect(brief.contains("\nIts trace's lines in every service:\n"), "\(brief)")
    #expect(brief.contains(#" shop-api info "order received""#), "\(brief)")
    #expect(brief.contains(#" shop-api error "no such column""#), "\(brief)")
    #expect(!brief.contains("another request's"), "\(brief)")
    let traces = nextCalls(brief).filter { $0.first == "trace" }
    let read = try await lines(server, token: agent, try #require(traces.first, "\(brief)"))
    #expect(try read.records("operations").values("name") == ["POST /orders"])
    #expect(try read.records("lines").values("message") == ["order received", "no such column"])
  }
}

/// The daily pass opened the finding before a deploy raised its rate: the brief names that deploy, its look's counts and
/// its commits, though the finding was open already.
@Test func anUntrackedFindingsBriefNamesTheDeployThatFoundItSince() async throws {
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let ci = try await createToken(server, "deploy-step", scope: "ci")
    let agent = try await createToken(server, "daily-agent")
    try await launches(server, key: appKey, version: "219", count: 1)
    func orders(failed: Int) -> [OriginDay] {
      [OriginDay(origin: "shop-api", name: "POST /orders", runs: 1_000, failed: failed)]
    }
    func register(_ version: String, _ commits: [String]) async throws {
      let answer = try await server.send(
        .post, "/api/v1/releases?project=shop&service=shop-api&version=\(version)",
        headers: [(name: "Authorization", value: "Bearer \(ci)")],
        body: Data(commits.joined(separator: "\n").utf8))
      try #require(answer.status == 200)
    }
    try await register(c1, [c1])
    try await ran(server, key: key, c1, orders(failed: 4))
    try server.clock.advance(seconds: 25 * hourSeconds)
    let isOpened = try await becomesTrue {
      try await work(server, token: agent, all: true).map(\.rule).contains("untracked")
    }
    #expect(isOpened)
    let opened = try await work(server, token: agent, all: true).filter { $0.rule == "untracked" }
    let id = try #require(opened.first).id
    let before = try await brief(server, token: agent, id)
    #expect(before.contains("no deploy's look has found it risen since"), "\(before)")

    try await ran(server, key: key, c1, orders(failed: 4))
    try server.clock.advance(seconds: 1 * hourSeconds)
    try await register(c2, [c2, c9, c1])
    try await ran(server, key: key, c2, orders(failed: 200))
    try server.clock.advance(seconds: 25 * hourSeconds)
    try await waitForJournal(server, #""after_root_operations_sampled":1000"#)
    let isFoundSince = try await becomesTrue {
      try await brief(server, token: agent, id).contains(
        "A deploy's look has found it risen since:")
    }
    #expect(isFoundSince)
    let since = try await brief(server, token: agent, id)
    #expect(since.contains("\nfailureRate, "), "\(since)")
    #expect(since.contains(": 200 after, 4 before, "), "\(since)")
    #expect(since.contains("newest first:\n\n- \(c2)\n- \(c9)\n\n"), "\(since)")
  }
}
