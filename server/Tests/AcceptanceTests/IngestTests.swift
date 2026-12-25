import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

@Test func aBatchSentAgainIsStoredOnce() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    let batchID = UUID()
    let batch = try makeBatch(
      start: true,
      logs: [
        log(runStartMilliseconds - 1_500, .warn, "cart is empty"),
        log(runStartMilliseconds - 1_000, .error, "checkout failed"),
      ], batchID: batchID)
    let first = try await sendRecords(server, key: key, batch)
    let again = try await sendRecords(server, key: key, batch, gzipped: true)
    for answer in [first, again] {
      #expect(answer.status == 200)
      let output = try JSONDecoder().decode(API.SendRecords.Output.self, from: answer.body)
      #expect(output.batchID == batchID.uuidString.lowercased())
    }
    let rows = try await lines(
      server, token: token, ["logs", "--project", "shop", "--service", "android"]
    ).records("lines")
    #expect(try rows.values("message") == ["cart is empty", "checkout failed"])
    #expect(try rows.values("severity") == ["warn", "error"])
    let journal = try server.journal()
    let stored = journal.filter { $0.contains(#""msg":"ingest: stored""#) }
    let storedAlready = journal.filter { $0.contains(#""msg":"ingest: already stored""#) }
    #expect(stored.count == 1)
    #expect(storedAlready.count == 1)
  }
}

@Test func aLineOfAnUnknownSeverityIsLeftOut() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    let batch = try makeBatch(logs: [
      log(runStartMilliseconds - 1_000, .info, "kept"),
      log(runStartMilliseconds - 900, API.LogSeverity(rawValue: "trace"), "left out"),
    ])
    let response = try await sendRecords(server, key: key, batch)
    #expect(response.status == 200)
    #expect(try await messages(server, token: token) == ["kept"])
    let unreadable = try server.journal().filter { $0.contains(#""unreadable":1"#) }
    #expect(!unreadable.isEmpty)
  }
}

@Test func aBurstPastTheRateLimitIsAnswered429() async throws {
  try await withFolder { folder in
    // serve's clock stands still, so the whole burst falls in one second however slow the machine is
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      let statuses = try await withThrowingTaskGroup(of: (Int, Data, String?).self) { group in
        for _ in 0..<250 {
          group.addTask {
            let response = try await sendRecords(server, key: key, Data("{}".utf8))
            return (response.status, response.body, response.header("Retry-After"))
          }
        }
        var all: [(Int, Data, String?)] = []
        for try await answer in group {
          all.append(answer)
        }
        return all
      }
      // the 200 admitted are read, and refused as no batch
      let admitted = statuses.filter { $0.0 == 400 }
      #expect(admitted.count == 200)
      let refused = statuses.filter { $0.0 == 429 }
      #expect(refused.count == 50)
      let first = try #require(refused.first)
      #expect(try errors(first.1).map(\.code) == ["BUSY"])
      #expect(first.1.range(of: Data(#""retry_after_seconds":1"#.utf8)) != nil)
      #expect(first.2 == "1")
      let logged = try server.journal().filter { $0.contains(#""limit":200"#) }
      #expect(logged.count == 1)
      #expect(logged.first?.contains(#""key":"app""#) == true)
    }
  }
}

/// The batches of a day are answered alike whatever of them is stored, and the journal says once of each bound of the day that
/// it was reached, by the batch that reached it.
@Test func aFullDaysBatchesAreAnsweredAsAnyAndTheJournalSaysOnceOfEachBound() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    func send(_ message: String) async throws {
      let answer = try await sendRecords(
        server, key: key,
        try makeBatch(start: true, logs: [log(runStartMilliseconds - 1_000, .info, message)]))
      #expect(answer.status == 200)
    }
    /// Leaves the day room for one row before the part of its rows that `share` is.
    func fill(to share: String) throws {
      try command([
        "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path,
        "UPDATE project_days SET rows = \(share) - 1",
      ])
    }
    try await send("on an empty day")
    try fill(to: "750000")
    for message in ["the last of everything", "past the share", "past it again"] {
      try await send(message)
    }
    try fill(to: "1000000")
    // the row that reaches the day's whole number is a problem's, as no other is stored
    for pid: Int32 in 1...3 {
      let answer = try await sendRecords(
        server, key: key, try makeBatch(start: true, exits: [exitRecord(reason: 4, pid: pid)]))
      #expect(answer.status == 200)
    }
    #expect(
      try await messages(server, token: token) == ["on an empty day", "the last of everything"])
    try await waitForJournal(server, #""stores":"countsAlone""#)
    let full = try server.journal().filter { $0.contains(#""msg":"ingest: day full""#) }
    #expect(full.count == 2, "\(full)")
    #expect(full.first?.contains(#""stores":"problemsAlone""#) == true, "\(full)")
    #expect(full.last?.contains(#""stores":"countsAlone""#) == true, "\(full)")
    let status = try await server.run(
      ["status", "--project", "shop"], environment: ["VIGIL_TOKEN=\(token)"])
    let told = status.stdout.split(separator: "\n").filter { $0.contains("dayFull") }
    #expect(told.count == 1, "\(told)")
    #expect(told.first?.contains("android sent the most rows, ") == true, "\(told)")
  }
}

/// What an SDK is told of a new release past the day's most, and the journal, which writes no line a call: whoever has the
/// app makes them. A batch of a release that is held is taken, and counts in its line the report that names a new one.
@Test func aNewReleasePastTheDaysMostIsAnswered429TillTheDayIsOver() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    #expect(try await getSettings(server, key: key, settingsCall()).status == 200)
    try command([
      "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path,
      """
      WITH RECURSIVE made(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM made WHERE i < 199)
      INSERT INTO releases (service_id, version, build, made_day, seen_day)
      SELECT service_id, 'made up ' || i, build, made_day, seen_day FROM releases, made
      """,
    ])
    for _ in 0..<3 {
      let refused = try await sendRecords(
        server, key: key, try makeBatch(start: true, version: "2.0", build: "2.0"))
      #expect(refused.status == 429)
      let refusal = try errors(refused.body)
      #expect(refusal.map(\.code) == ["BUSY"])
      #expect(
        refusal.first?.detail.hasPrefix(
          "this call is of a new release, and today's calls named 200")
          == true, "\(refusal)")
      let wait = try #require(refused.header("Retry-After").flatMap(Int.init))
      #expect((1...86_400).contains(wait))
    }
    var crash = exitRecord(reason: 4, pid: 1)
    crash.releaseVersion = "2.0"
    crash.releaseBuild = "2.0"
    let held = try await sendRecords(
      server, key: key, try makeBatch(start: true, exits: [crash]))
    #expect(held.status == 200)
    try await waitForJournal(server, #""msg":"ingest: stored""#)
    let stored = try server.journal().first { $0.contains(#""msg":"ingest: stored""#) } ?? ""
    #expect(stored.contains(#""reports":0,"#), "\(stored)")
    #expect(stored.contains(#""unreadable":1}"#), "\(stored)")
    try await waitForJournal(server, #""msg":"ingest: refused""#)
    let lines = try server.journal().filter { $0.contains(#""msg":"ingest: refused""#) }
    // serve's clock stands still, so all three are of one second
    #expect(lines.count == 1, "\(lines)")
    #expect(lines.first?.contains(#""status":429"#) == true, "\(lines)")
    // as RUNBOOK.md registers the deploy check's
    try await registerRelease(
      server, ci: try await createToken(server, "release-step", scope: "ci"), "2.0",
      [String(repeating: "0", count: 40)])
    let registered = try await sendRecords(
      server, key: key, try makeBatch(start: true, version: "2.0", build: "2.0"))
    #expect(registered.status == 200)
  }
}

/// What a caller is told of a version that is no release's: what is wrong, and what to send in its place.
@Test func aVersionPastItsMostIsRefusedWithWhatToSend() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let refused = try await sendRecords(
      server, key: key, try makeBatch(start: true, version: String(repeating: "7", count: 1_025)))
    #expect(refused.status == 400)
    #expect(
      try errors(refused.body).map(\.detail) == [
        "launch.version is 1025 bytes long, past its most, 1024: it is not cut, as a cut one would name another release or "
          + "host: send one of 1024 bytes at the most"
      ])
  }
}

@Test func aBatchPastTheBodyLimitIsRefused() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let empty = try makeBatch(logs: [log(runStartMilliseconds, .info, "")])
    let padding = batchLimitBytes - empty.count
    let fits = try makeBatch(logs: [
      log(runStartMilliseconds, .info, String(repeating: "a", count: padding))
    ])
    #expect(fits.count == batchLimitBytes)
    #expect(try await sendRecords(server, key: key, fits).status == 200)
    let past = try makeBatch(logs: [
      log(runStartMilliseconds, .info, String(repeating: "b", count: padding + 1))
    ])
    for gzipped in [false, true] {
      let response = try await sendRecords(server, key: key, past, gzipped: gzipped)
      #expect(response.status == 400)
      let refusal = try errors(response.body)
      #expect(refusal.map(\.code) == ["PARAMETER_ERROR.INVALID"])
      #expect(refusal.first?.detail.contains("\(batchLimitBytes)-byte limit") == true)
    }
  }
}

/// A time outside the years OneRPC's times are in, as no SDK of ours writes it, so the body is edited as text.
@Test func aTimeOutsideTheYearsTheAPITakesIsRefused() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let taken = runStartMilliseconds
    var exit = exitRecord(reason: 4, pid: 1)
    exit.at = at(taken)
    let line = try makeBatch(logs: [log(taken, .info, "x")])
    let record = try makeBatch(exits: [exit])
    for (parameter, batch, time) in [
      ("records[0].line.at", line, "253402300800000"),
      ("records[0].line.at", line, "-377705116800001"),
      ("records[0].androidExit.at", record, "253402300800000"),
    ] {
      let body = String(decoding: batch, as: UTF8.self)
        .replacing(#""at":\#(taken)"#, with: #""at":\#(time)"#)
      #expect(body.contains(time), "\(parameter)")
      let response = try await sendRecords(server, key: key, Data(body.utf8))
      #expect(response.status == 400, "\(parameter)")
      let refusal = try errors(response.body)
      #expect(refusal.map(\.code) == ["PARAMETER_ERROR.INVALID"], "\(parameter)")
      #expect(
        refusal.first?.detail.contains("\(parameter): expected a time") == true,
        "\(refusal.map(\.detail))")
      #expect(refusal.map(\.source) == [ErrorItem.Source(parameter: parameter)])
    }
    #expect(try await server.send(.get, "/health").status == 200)
  }
}

/// A missing field is named as a refused one is, and so is one whose number it cannot take, as a fraction in an integer field.
/// A body that is wrong as a whole has none to name: the answer then has no `source`.
@Test func aBodyThatIsNoBatchIsRefusedWithItsFieldWhereOneIsKnown() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    var exit = exitRecord(reason: 4, pid: 1)
    exit.rssKB = 4_242
    let record = String(decoding: try makeBatch(exits: [exit]), as: UTF8.self)
    let fraction = record.replacing(#""rssKB":4242"#, with: #""rssKB":4242.5"#)
    #expect(fraction != record)
    let taken = runStartMilliseconds
    exit.at = at(taken)
    let untimed = try [makeBatch(logs: [log(taken, .info, "x")]), makeBatch(exits: [exit])].map {
      let body = String(decoding: $0, as: UTF8.self)
      let without = body.replacing(#""at":\#(taken),"#, with: "")
      #expect(without != body)
      return without
    }
    for (body, parameter) in [
      ("{}", "batchID"), ("{", nil), ("[]", nil), ("null", nil),
      (fraction, "records[0].androidExit.rssKB"),
      (untimed[0], "records[0].line.at"), (untimed[1], "records[0].androidExit.at"),
    ] as [(String, String?)] {
      let response = try await sendRecords(server, key: key, Data(body.utf8))
      #expect(response.status == 400, "\(body)")
      let refusal = try errors(response.body)
      #expect(refusal.map(\.code) == ["PARAMETER_ERROR.INVALID"], "\(body)")
      #expect(refusal.map(\.source) == [parameter.map(ErrorItem.Source.init)], "\(body)")
      let place = parameter.map { "\($0): " } ?? ""
      #expect(
        refusal.first?.detail.hasPrefix("the body is not a batch: the body: \(place)") == true,
        "\(refusal.map(\.detail))")
    }
    let refused = try await sendRecords(server, key: key, Data(fraction.utf8))
    #expect(
      try errors(refused.body).first?.detail.contains(
        "rssKB: expected a whole number from -2^63 to 2^63 - 1, found another number") == true)
    let asked = try await server.send(
      .post, "/" + API.GetSettings.path,
      headers: [(name: "Authorization", value: "Bearer \(key)")], body: Data("{}".utf8))
    let detail = try errors(asked.body).first?.detail
    #expect(
      detail?.hasPrefix("the body is not a settings call: ") == true, "\(detail ?? "none")")
  }
}

@Test func everyLineTheServerWritesIsJSONWithTheCommonKeys() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    #expect(
      try await sendRecords(server, key: key, makeBatch(exits: [javaCrash(pid: 1, message: "x")]))
        .status
        == 200)
    try await waitForTheWorker(server)
    // systemd's journal keeps stdout and stderr alike
    let lines = try ["serve.out", "serve.err"].flatMap {
      try String(contentsOf: server.folder.appending(path: $0), encoding: .utf8).split(
        separator: "\n")
    }
    #expect(lines.count >= 3)
    for line in lines {
      let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
      #expect(object != nil, "not JSON: \(line)")
      for key in ["time", "level", "msg"] {
        #expect(object?[key] != nil, "no \(key): \(line)")
      }
    }
  }
}

@Test func anOldSDKsBatchIsAnswered400SoItsBuildDropsIt() async throws {
  try await withFolder { folder in
    // serve's clock stands still, so every refusal falls in one second and the journal says one line of them
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      // an installed build's queue at its cap, which gzip cannot shrink: bytes no pattern repeats in
      let random = try #require(FileHandle(forReadingAtPath: "/dev/urandom"))
      let queue = try #require(try random.read(upToCount: 4 << 20))
      #expect(queue.count == 4 << 20)
      let sent: [(headers: [(name: String, value: String)], body: Data)] = [
        // an old build holds a key this server never made, or none it reads
        ([], Data("{}".utf8)),
        (
          [(name: "Authorization", value: "Bearer 0123456789abcdef0123456789abcdef")],
          Data("{}".utf8)
        ),
        ([(name: "Authorization", value: "Bearer \(key)")], Data("{}".utf8)),
        (
          [
            (name: "Authorization", value: "Bearer not-a-key"),
            (name: "Content-Encoding", value: "gzip"),
          ], try gzip(queue)
        ),
      ]
      for request in sent {
        let answer = try await server.send(
          .post, "/v1/batches", headers: request.headers, body: request.body)
        // the one status an SDK of that route drops its batch on: any other it sends again for good
        #expect(answer.status == 400, "\(request.headers)")
        #expect(try errors(answer.body).map(\.code) == ["PARAMETER_ERROR.INVALID"])
      }
      #expect(try await server.send(.get, "/v1/batches").status == 405)
      let journal = try server.journal()
      let counted = journal.filter { $0.contains(#""msg":"ingest: old format refused""#) }
      #expect(counted.count == 1, "\(journal)")
      #expect(counted.first?.contains(#""answered":1"#) == true, "\(counted)")
      // its own line alone: an `api: refused` a try would be a line a batch for the months old builds live
      let perRequest = journal.filter {
        $0.contains(#""msg":"api: refused""#) && $0.contains(#""method":"POST""#)
      }
      #expect(perRequest.isEmpty, "\(perRequest)")
    }
  }
}
