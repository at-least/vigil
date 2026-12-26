import Foundation
import Testing
import VigilHarness
import VigilServerWire

@testable import AcceptanceFixtures

// What a server sends by SendServerBatch, from its key to the rows and the counts. As in TimedAppTests, a batch is of the
// time at which it arrives unless the test gives one by the server's clock.

private let trace = "4bf92f3577b34da6a3ce929d0e0e4736"

func serverRun(
  _ instance: UUID = UUID(), service: String = "shop-api", version: String = c1,
  environment: API.ServerEnvironment = .production, host: String = "web-1",
  startedAt: Int64 = runStartMilliseconds
) -> API.ServerProcessRun {
  API.ServerProcessRun(
    service: service, version: version, environment: environment,
    instance: instance.uuidString.lowercased(), host: host, startedAt: at(startedAt))
}

private func operation(
  _ kind: API.OperationKind = .flow, _ name: String = "signIn", part: String? = nil,
  _ outcome: API.Outcome = .ok, word: String? = nil, start: Int64 = runStartMilliseconds,
  microseconds: Int64 = 30_000, database: Int64 = 0, outside: Int64 = 0
) -> API.ServerOperation {
  API.ServerOperation(
    kind: kind, name: name, part: part, traceID: trace, spanID: "00f067aa0ba902b7",
    start: at(start), durationMicroseconds: microseconds, outcome: outcome, word: word,
    databaseMicroseconds: database, outsideMicroseconds: outside, calls: [], callsLeftOut: 0)
}

private func body(
  _ records: [API.ServerSent], process: API.ServerProcessRun = serverRun(),
  sentAt: Int64 = runStartMilliseconds, id: UUID = UUID()
) throws -> Data {
  try OneRPCWire.json(
    of: API.SendServerBatch.Input(
      batchID: id.uuidString.lowercased(), sentAt: at(sentAt), process: process, records: records),
    nameOfTheWhole: "the batch")
}

private func send(_ server: Server, key: String, _ body: Data) async throws -> Response {
  try await server.send(
    .post, "/" + API.SendServerBatch.path,
    headers: [(name: "Authorization", value: "Bearer \(key)")], body: body)
}

/// Sends a batch that is to be stored.
private func store(_ server: Server, key: String, _ body: Data) async throws {
  let answer = try await send(server, key: key, body)
  try #require(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
}

private func error(
  _ message: String, _ severity: API.ErrorSeverity = .error, line: Int = 41,
  requestID: String? = nil,
  at time: Int64 = runStartMilliseconds, before: [API.LineBefore] = []
) -> API.ServerSent {
  .loggedError(
    API.ServerError(
      at: at(time), severity: severity, message: message,
      attributes: [API.ServerAttribute(key: "shop", value: "7")],
      site: API.ServerSite(fileID: "Shop/Orders.swift", function: "place(_:)", line: line),
      traceID: trace, spanID: "00f067aa0ba902b7", requestID: requestID, before: before))
}

/// Each hour of a day two processes send requests, flows and work of every outcome, part and word: what is counted is what
/// was sent, with the time in the database and in other services, and what today's methods fill stays empty.
@Test func whatAServerSendsInADayIsWhatIsCounted() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let now = try server.clock.milliseconds()
    let firstHour = (now / hourMilliseconds - 30) * hourMilliseconds
    let processes = [
      serverRun(startedAt: firstHour), serverRun(host: "web-2", startedAt: firstHour),
    ]
    var tally = RunTally()
    typealias End = (
      kind: API.OperationKind, name: String, part: String?, outcome: API.Outcome, word: String?
    )
    let ends: [End] = [
      (.request, "GET /orders", nil, .ok, nil), (.request, "GET /orders", nil, .refused, "404"),
      (.request, "GET /orders", nil, .failed, "500"), (.flow, "signIn", "passkey", .ok, nil),
      (.flow, "signIn", "mail", .ok, "asNew"), (.flow, "signIn", "mail", .refused, "unknown"),
      (.flow, "signIn", "passkey", .refused, "unknown"), (.flow, "signIn", nil, .failed, "noMail"),
      (.work, "sweep", nil, .ok, nil), (.work, "sweep", nil, .failed, nil),
    ]
    for hour in Int64(0)..<24 {
      for (place, process) in processes.enumerated() {
        let begin = firstHour + hour * hourMilliseconds
        var records: [API.ServerSent] = []
        for (number, end) in ends.enumerated() {
          for run in 0..<(Int(hour) + 2 * place + number) % 6 {
            let start = begin + Int64(run) * hourMilliseconds / 6
            let (database, outside) = (Int64(run * 1_000 + number), Int64(number * 100))
            records.append(
              .operation(
                operation(
                  end.kind, end.name, part: end.part, end.outcome, word: end.word, start: start,
                  microseconds: Int64(run * 90_000 + 2_000), database: database, outside: outside)))
            tally.add(
              end.name, kind: end.kind.rawValue, part: end.part ?? "",
              outcome: end.outcome.rawValue,
              word: end.word ?? "", atMilliseconds: start, database: database, outside: outside)
          }
        }
        try await store(server, key: key, try body(records, process: process, sentAt: now))
      }
    }
    // the rows of the hours are of one release, which both processes run
    #expect(try countedRuns(server) == tally.rows)
    try requireRows(server, "SELECT count(*) FROM runs", is: ["\(tally.count)"])
    try requireRows(server, "SELECT count(*) FROM launch_hours", is: ["0"])
    #expect(try filledByToday(server) == [])
    try await store(
      server, key: key,
      try body([.operation(operation())], process: serverRun(environment: .debug)))
    #expect(try countedRuns(server) == tally.rows)
    try requireRows(server, "SELECT count(*) FROM runs WHERE NOT counts", is: ["1"])
  }
}

/// An app's key is in every copy of the app: a run or a flow's rule sent with it would be a server's.
@Test func anAppsKeySendsNoServersBatch() async throws {
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    let refused = try await send(server, key: appKey, try body([.operation(operation())]))
    #expect(refused.status == 403)
    let words = String(decoding: refused.body, as: UTF8.self)
    #expect(words.contains("a server's call is refused with"), "\(words)")
    try requireRows(server, "SELECT count(*) FROM services", is: ["0"])
  }
}

/// A run's row holds all that was said of it, its ids as bytes, with its name, its part, its outcome and its word by its end; what a
/// clock measured past the run is held to it.
@Test func aRunsRowHoldsWhatWasSaidOfIt() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    var run = operation(
      .flow, "pay", part: "card", .refused, word: "declined", database: 20_000, outside: 25_000)
    run.parentSpanID = "b7ad6b7169203331"
    run.detail = "TW"
    run.caller = API.Caller(kind: .hash, id: "9f2c")
    run.subject = "order-7"
    run.requestID = "3F2504E0-4F89-11D3-9A0C-0305E82C3301"
    run.calls = (1...4).map {
      API.CallsMade(to: .database, name: "q\($0)", count: $0, microseconds: 5)
    }
    run.callsLeftOut = 2
    let process = serverRun()
    try await store(server, key: key, try body([.operation(run)], process: process))
    let now = try server.clock.milliseconds()
    let (at, instance): (Int64, String) = try {
      let row = try #require(
        try stored(server, "SELECT at / 1000, instance FROM runs").first
      ).split(separator: "|")
      return (try #require(Int64(row[0])), String(row[1]))
    }()
    #expect((now - 60_000...now).contains(at), "\(at) of \(now)")
    #expect(instance == process.instance)
    try requireRows(
      server,
      """
      SELECT run_names.kind, name, part, outcome, word, version FROM runs JOIN run_ends ON run_ends.id = end_id
      JOIN run_names ON run_names.id = name_id JOIN releases ON releases.id = release_id
      """, is: ["flow|pay|card|refused|declined|\(c1)"])
    try requireRows(
      server,
      """
      SELECT duration_us, database_us, outside_us, detail, caller, subject, request_id, lower(hex(trace_id)),
      lower(hex(span_id)), lower(hex(parent_span_id)), before IS NULL, counts, calls ->> 'count',
      json_array_length(calls, '$.rows'), calls ->> '$.rows[2].name' FROM runs
      """,
      is: [
        "30000|20000|10000|TW|hash:9f2c|order-7|3F2504E0-4F89-11D3-9A0C-0305E82C3301|\(trace)|00f067aa0ba902b7|b7ad6b7169203331|1|1|6|3|q3"
      ])
  }
}

/// A server's error is in its group at once, as nothing of it waits for a file, with its request's id, its attributes and the
/// newest 20 lines before it. Those past what a minute sends whole are events of the same group, and of one that no error
/// sent whole has made, and no row.
@Test func aServersErrorsAreInTheirGroupAndTheFurtherOnesAreCounted() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let now = try server.clock.milliseconds()
    let lines = (1...25).map {
      API.LineBefore(at: at(now), severity: .info, message: "line \($0)", attributes: [])
    }
    func more(_ count: Int, line: Int, _ severity: API.ErrorSeverity = .error) -> API.ServerSent {
      .moreErrors(
        API.MoreErrors(
          at: at(now - hourMilliseconds),
          site: API.ServerSite(fileID: "Shop/Orders.swift", function: "place(_:)", line: line),
          severity: severity, message: "no stock of 9", count: count))
    }
    try await store(
      server, key: key,
      try body(
        [
          error("no stock of 7", requestID: "r-1", at: now, before: lines), more(300, line: 41),
          more(5, line: 90, .warn),
        ], sentAt: now))
    try requireRows(
      server,
      """
      SELECT group_id, kind, request_id, trace_id, span_id, attributes ->> '$[0].value', json_array_length(before),
      before ->> '$[0].message', symbolication -> 'done' IS NOT NULL, blob_key IS NULL FROM reports
      """, is: ["1|loggedError|r-1|\(trace)|00f067aa0ba902b7|7|20|line 6|1|1"])
    let hour = now / hourMilliseconds
    try requireRows(
      server, "SELECT group_id, hour, events FROM group_hours ORDER BY 1, 2",
      is: ["1|\(hour - 1)|300", "1|\(hour)|1", "2|\(hour - 1)|5"])
    #expect(try filledByToday(server) == [])
  }
}

/// What the code says of a flow stands on its name: of two processes the one that started later has the word, whichever sends
/// last, so two releases side by side do not turn it back and forth. A debug process says nothing of what runs.
@Test func aFlowsRuleIsOfTheProcessThatStartedLater() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let now = try server.clock.milliseconds()
    func says(
      _ repeatedAfter: Int, startedAt: Int64, environment: API.ServerEnvironment = .production
    ) async throws {
      try await store(
        server, key: key,
        try body(
          [
            .flow(
              API.FlowRule(
                name: "signUp", faults: ["noMail"], repeatedAfter: repeatedAfter,
                longestSilenceSeconds: 3_600,
                followedBy: [API.FollowRule(word: "asNew", flow: "verify", withinSeconds: 900)]))
          ], process: serverRun(environment: environment, startedAt: startedAt), sentAt: now))
    }
    func rule() throws -> [String] {
      try stored(
        server, "SELECT kind, rule ->> 'repeatedAfter', rule_from / 1000 FROM run_names")
    }
    try await says(3, startedAt: now - 2_000)
    #expect(try rule() == ["flow|3|\(now - 2_000)"])
    try await says(5, startedAt: now - 1_000)
    try await says(3, startedAt: now - 2_000)
    try await says(9, startedAt: now, environment: .debug)
    #expect(try rule() == ["flow|5|\(now - 1_000)"])
    try requireRows(
      server, "SELECT rule FROM run_names",
      is: [
        #"{"faults":["noMail"],"followedBy":[{"flow":"verify","withinSeconds":900,"word":"asNew"}],"longestSilenceSeconds":3600,"repeatedAfter":5}"#
      ])
    // the flow of a span by the same name stays a flow
    try await store(server, key: key, try body([.operation(operation(.work, "signUp"))]))
    try requireRows(server, "SELECT kind FROM run_names", is: ["flow"])
  }
}

/// Each batch of a process is a sign of its life by the server's clock, one with no record too, and the end that it said
/// stands.
@Test func aProcessIsKeptWithItsSignsOfLifeAndItsEnd() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let start = try server.clock.milliseconds()
    let process = serverRun(startedAt: start - 60_000)
    func row() throws -> [String] {
      try stored(
        server,
        """
        SELECT host, first_seen / 1000, started_at / 1000, last_at / 1000, stopped_at / 1000, version, instances.counts
        FROM instances JOIN releases ON releases.id = release_id
        """)
    }
    func beginning(_ last: Int64) -> String { "web-1|\(start)|\(start - 60_000)|\(last)" }
    try await store(server, key: key, try body([], process: process, sentAt: start))
    #expect(try row() == ["\(beginning(start))||\(c1)|1"])
    try server.clock.advance(seconds: 60)
    let next = start + 60_000
    try await store(server, key: key, try body([], process: process, sentAt: next))
    #expect(try row() == ["\(beginning(next))||\(c1)|1"])
    try await store(
      server, key: key,
      try body(
        [.stopped(API.Stopped(at: at(next - 5)))], process: process, sentAt: next))
    try await store(server, key: key, try body([], process: process, sentAt: next))
    #expect(try row() == ["\(beginning(next))|\(next - 5)|\(c1)|1"])
  }
}

/// A name with an id in it would grow the tables with the traffic: past a service's most of names, and a name's of parts and
/// of words, the runs are counted together as `(other)`, and none is lost. The journal says what came past, a few lines a
/// second at the most.
@Test func whatIsPastABoundOfNamesPartsOrWordsIsCountedAsOther() async throws {
  let (names, parts, words) = (200, 20, 50)
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let records =
      (1...words + 3).map { operation(.flow, "a", .refused, word: "word \($0)") }
      + (1...parts + 2).map { operation(.flow, "a", part: "part \($0)") }
      + (2...names + 5).map { operation(.request, "GET /orders/\($0)") }
    try await store(server, key: key, try body(records.map(API.ServerSent.operation)))
    try requireRows(server, "SELECT count(*) FROM run_names", is: ["\(names + 1)"])
    try requireRows(
      server,
      """
      SELECT name, part, outcome, word, sum(runs) FROM run_hours JOIN run_ends ON run_ends.id = end_id
      JOIN run_names ON run_names.id = name_id WHERE '(other)' IN (name, part, word) GROUP BY end_id ORDER BY 1, 2
      """,
      is: ["(other)||ok||5", "a||refused|(other)|3", "a|(other)|ok||2"])
    try requireRows(server, "SELECT sum(runs) FROM run_hours", is: ["\(records.count)"])
    let line = try await lastLine(server, "ingest: counted as other")
    for field in [
      #""names":5,"#, #""parts":2,"#, #""words":3"#, #""first":"word 51""#, #""level":"notice""#,
    ] { #expect(line.contains(field), "\(field): \(line)") }
    let flood = 12
    for _ in 0..<flood {
      try await store(
        server, key: key, try body([.operation(operation(.request, "GET /orders/999"))]))
    }
    func said() throws -> Int {
      try server.journal().count { $0.contains(#""msg":"ingest: counted as other""#) }
    }
    #expect(try said() == 5, "the bound of a second")
    try server.clock.advance(seconds: 1)
    try await waitForJournal(server, #""msg":"ingest: counted as other""#, count: 6)
    #expect(try await lastLine(server, "ingest: counted as other").contains(#""calls":8"#))
  }
}

/// The apps of a project and its servers each have a day of their own, as an app's key is in every copy of the app: one that
/// fills the apps' day, all but the last rows of which are put in by hand here, takes nothing of the servers'. What an app
/// sends past it is counted still.
@Test func anAppsKeyThatFillsItsDayTakesNothingOfTheServers() async throws {
  let most = 500_000
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    try await fillTheAppsDay(server, key: appKey, to: most)
    try requireRows(
      server,
      "SELECT sender, rows, problems_alone_since IS NOT NULL, counts_alone_since IS NOT NULL FROM sender_days",
      is: ["app|\(most)|1|1"])
    let full = try await lastLine(server, "ingest: sender's day full")
    #expect(full.contains(#""sender":"app""#), "\(full)")
    #expect(full.contains(#""stores":"countsAlone""#), "\(full)")
    #expect(full.contains(#""level":"notice""#), "\(full)")
    try await store(
      server, key: key,
      try body([.operation(operation()), .operation(operation(.request, "GET /")), error("e")]))
    try requireRows(
      server, "SELECT rows, problems_alone_since IS NULL FROM sender_days WHERE sender = 'server'",
      is: ["3|1"])
    try requireRows(
      server,
      """
      SELECT (SELECT count(*) FROM runs JOIN releases ON releases.id = release_id JOIN services ON services.id = service_id
      WHERE services.kind = 'server'), (SELECT count(*) FROM reports WHERE launch_id IS NULL)
      """, is: ["2|1"])
  }
}

/// A day's journal says for each bound that a project's apps or its servers reach what becomes of what they send from then on,
/// when the day ends and what to look at, and once a day.
@Test(arguments: [
  (
    375_000, "problemsAlone",
    "a run that ended ok is counted and gets no row; all else is stored and counted as before"
  ), (500_000, "countsAlone", "everything that comes is counted, and nothing of it is stored"),
])
func aServersFullDaySaysWhatBecomesOfWhatComes(rows: Int, stores: String, what: String)
  async throws
{
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    func sent() throws -> Data {
      try body([
        .operation(operation()), .operation(operation(.flow, "signIn", .failed)), error("e"),
      ])
    }
    try await store(server, key: key, try sent())
    let isOfProblems = stores == "problemsAlone"
    // the batch that reaches the bound is stored as the room before it says: whole, or without the run that ended ok
    try change(
      server,
      isOfProblems
        ? "UPDATE sender_days SET rows = \(rows - 3)"
        : "UPDATE sender_days SET rows = \(rows - 2), problems_alone_since = \(runStartMilliseconds)000"
    )
    for _ in 1...3 { try await store(server, key: key, try sent()) }
    let line = try await lastLine(server, "ingest: sender's day full")
    #expect(line.contains(#""sender":"server""#), "\(line)")
    #expect(line.contains(#""stores":"\#(stores)""#), "\(line)")
    let detail =
      what
      + ". The day ends at midnight UTC. Look at which server sends the most, and what: `runs` and `reports` of the lines "
      + "`ingest: batch stored`, by their `service`"
    #expect(line.contains(#""detail":"\#(detail)""#), "\(line)")
    let said = try server.journal().count { $0.contains("ingest: sender's day full") }
    #expect(said == 1)
    try requireRows(
      server,
      """
      SELECT (SELECT count(*) FROM runs JOIN run_ends ON run_ends.id = end_id WHERE outcome = 'ok'),
      (SELECT count(*) FROM runs), (SELECT count(*) FROM reports), (SELECT sum(runs) FROM run_hours),
      (SELECT sum(events) FROM group_hours)
      """, is: [isOfProblems ? "2|6|4|8|4" : "1|3|2|8|4"])
    let past = try await lastLine(server, "ingest: batch stored")
    #expect(past.contains(#""past_day":\#(isOfProblems ? 1 : 3),"#), "\(past)")
  }
}

/// The day's new rows of counts that its runs may make are said to be made once a day, with what to look at, and a batch's line
/// says how many of its runs were counted under `(other)` for it.
@Test func aDayThatMadeItsCountsSaysSoOnce() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    try await store(server, key: key, try body([.operation(operation())]))
    try change(server, "UPDATE sender_days SET new_counts = 37499")
    for number in 1...3 {
      try await store(
        server, key: key, try body([.operation(operation(.request, "GET /\(number)"))]))
    }
    let line = try await lastLine(server, "ingest: sender's counts full")
    for words in [
      #""sender":"server""#, #""level":"notice""#, "made 37500 new rows of counts",
      "Until midnight UTC",
      "is counted as (other), by its outcome, in its release and hour",
    ] { #expect(line.contains(words), "\(words): \(line)") }
    let said = try server.journal().count { $0.contains("ingest: sender's counts full") }
    #expect(said == 1)
    #expect(try await lastLine(server, "ingest: batch stored").contains(#""past_counts":1,"#))
    try requireRows(
      server,
      """
      SELECT name, runs FROM run_hours JOIN run_ends ON run_ends.id = end_id JOIN run_names ON run_names.id = name_id
      ORDER BY 1
      """, is: ["(other)|2", "GET /1|1", "signIn|1"])
  }
}

/// An agent that reads a report which a timed batch brought days after it happened is told both times, and what the report's row
/// holds of what was sent: by the report's id, among its group's and among what a trace has.
@Test func aReportThatLayIsShownByItsOwnTimeWithWhatItsRowHolds() async throws {
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let now = try server.clock.milliseconds()
    let ago = now - 6 * 24 * hourMilliseconds
    let line = API.LineBefore(
      at: at(ago - 7), severity: .info, message: "opened the cart", attributes: [])
    try await store(
      server, key: key,
      try body(
        [
          error("cannot save", requestID: "req-7", at: ago, before: [line]),
          .operation(operation(start: ago + 1_000)),
        ], sentAt: now))
    let sent = try await sendAppBatch(
      server, key: appKey, try appBatchOfALoggedError(ago, sentAt: now))
    #expect(sent.status == 200)
    try await waitForTheWorker(server)
    let happened = "happened=\(shownTime(ago))"
    let ofTheServer = try await lines(server, token: agent, ["report", "--id", "1"])
    #expect(ofTheServer.head.contains(happened), "\(ofTheServer.head)")
    #expect(ofTheServer.head.contains("arrived=\(shownTime(now))"), "\(ofTheServer.head)")
    let rowsTexts = "its body is what its row holds as it was sent, as JSON"
    #expect(ofTheServer.head.contains(rowsTexts), "\(ofTheServer.head)")
    let body = try ofTheServer.records("body").values("text").compactMap(\.self).joined()
    for words in [#""requestID":"req-7""#, #""key":"shop""#, #""message":"opened the cart""#] {
      #expect(body.contains(words), "\(words): \(body)")
    }
    let ofTheApp = try await lines(server, token: agent, ["report", "--id", "2"])
    #expect(ofTheApp.head.contains(happened), "\(ofTheApp.head)")
    let logged = try ofTheApp.records("body").values("text").compactMap(\.self).joined()
    for words in [#""message":"cannot open""#, #""method":"save""#, #""message":"tapped""#] {
      #expect(logged.contains(words), "\(words): \(logged)")
    }

    // the trace begins where the error happened, a second before the run
    let traced = try await lines(
      server, token: agent, ["trace", "--project", "shop", "--id", trace])
    #expect(traced.head.contains("at_ms counts from \(shownTime(ago))"), "\(traced.head)")
    #expect(try traced.records("errors").values("at_ms") == ["0"])

    let group = try await lines(
      server, token: agent,
      ["groups", "--project", "shop", "--service", "shop-api", "--group", "1"]
        + ["--from", shownTime(now - 1_000), "--to", shownTime(now + 1_000)])
    let listed = group.records("reports")
    #expect(try listed.values("happened") == [shownTime(ago)])
    #expect(try listed.values("arrived") == [shownTime(now)])
    #expect(try listed.values("body") == ["kept"])
  }
}

/// The bounds of today's methods hold for these: a body's bytes, and a second's calls of a project's keys of one kind.
@Test func theBoundsOfABodyAndOfASecondsCallsHold() async throws {
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    let past = Data(repeating: 32, count: 5 << 20 + 1)
    let refused = [
      try await send(server, key: key, past), try await sendAppBatch(server, key: appKey, past),
    ]
    for answer in refused {
      #expect(answer.status == 400)
      let words = String(decoding: answer.body, as: UTF8.self)
      #expect(words.contains("the batch is past the 5242880-byte limit"), "\(words)")
    }
    try server.clock.advance(seconds: 1)
    // each kind's calls take nothing of the other's
    for (path, key, batch) in [
      (API.SendServerBatch.path, key, try body([])), (sendAppBatchPath, appKey, try appBatch([])),
    ] {
      // of the bodies that come at once a project's apps have room for fewer than 200
      var statuses: [Int?] = []
      for atOnce in [50, 50, 50, 50, 1] {
        statuses += try await server.statuses(
          ofPostsAtOnce: atOnce, "/" + path,
          headers: [[(name: "Authorization", value: "Bearer \(key)")]], body: batch)
      }
      #expect(Set(statuses.prefix(200)) == [200], "\(path): \(statuses)")
      #expect(statuses.last == 429, "\(path)")
    }
  }
}

#if os(Linux)
  /// Ten times what a busy server is asked in a day, 200,000 requests, each a run, are stored within that day while an app's
  /// batches are answered beside them; each is counted; and neither storing them nor the pass that deletes them takes memory
  /// that grows with their number.
  @Test func tenTimesADaysRequestsAreStoredWhileAnotherCallerIsAnswered() async throws {
    let (batches, runsEach, atOnce) = (200, 1_000, 5)
    let all = batches * runsEach + batches / atOnce
    let most = 64 << 20
    try await withFolder { folder in
      try await withServer(in: folder) { server in
        let appKey = try await createProject(server, "shop")
        let key = try await createServerKey(server, "shop")
        let id = UUID()
        let records = (0..<runsEach).map { number in
          var run = operation(
            .request, "GET /orders/\(number % 20)", number % 50 == 0 ? .failed : .ok,
            word: number % 50 == 0 ? "500" : nil, microseconds: Int64(number * 311 % 900_000))
          run.caller = API.Caller(kind: .device, id: "device-\(number)")
          run.requestID = UUID().uuidString
          return API.ServerSent.operation(run)
        }
        let whole = String(
          decoding: try body(records, process: serverRun(), id: id), as: UTF8.self)
        var before = 0
        for number in 0..<batches / atOnce {
          // the first tenth is what a day has, and shows what the server takes for it
          if number == batches / atOnce / 10 { before = try server.peakMemory() }
          let statuses = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<atOnce {
              let next = whole.replacing(
                id.uuidString.lowercased(), with: UUID().uuidString.lowercased())
              group.addTask { try await send(server, key: key, Data(next.utf8)).status }
            }
            group.addTask {
              try await sendAppBatch(server, key: appKey, try appBatch([appRun("beside")])).status
            }
            return try await group.reduce(into: []) { $0.append($1) }
          }
          #expect(statuses == Array(repeating: 200, count: atOnce + 1), "after \(number) turns")
          try server.clock.advance(seconds: daySeconds * Int64(atOnce) / Int64(batches) - 1)
        }
        let peak = try server.peakMemory()
        #expect(peak - before < most, "\(before) then \(peak)")
        try requireRows(
          server,
          """
          SELECT kind, sum(runs) FROM run_hours JOIN run_ends ON run_ends.id = end_id
          JOIN run_names ON run_names.id = name_id GROUP BY kind
          """, is: ["app|\(batches / atOnce)", "request|\(batches * runsEach)"])
        try requireRows(server, "SELECT count(*) FROM runs", is: ["\(all)"])
      }
      // a run that ended ok is kept for a week, and each other for 30 days; the app's counts go with its release, which nobody
      // registered
      try await withServer(in: folder, clockOffsetSeconds: 41 * daySeconds) { server in
        try await waitForTheStartPasses(server)
        let sweep = try await lastLine(server, "sweep")
        #expect(sweep.contains(#""runs":\#(all),"#), "\(sweep)")
        try requireRows(server, "SELECT count(*) FROM runs", is: ["0"])
        try requireRows(server, "SELECT sum(runs) FROM run_hours", is: ["\(batches * runsEach)"])
        let peak = try server.peakMemory()
        #expect(peak < 3 * most, "\(peak)")
      }
    }
  }
#endif
