import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

/// DATABASE_FAILS_WHILE's file in a test's folder, and the setting that names it.
func lever(in folder: URL) -> (file: URL, setting: String) {
  let file = folder.appending(path: "database-fails")
  return (file, "DATABASE_FAILS_WHILE=\(file.path)")
}

@Test func healthAnswers503WhileTheWriterFailsThoughReadersAnswer() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      #expect(try await server.send(.get, "/health").status == 200)
      try Data("writes".utf8).write(to: lever.file)
      // the answer stands for a second, and the clock stands still
      #expect(try await server.send(.get, "/health").status == 200)
      try server.clock.advance(seconds: 1)
      let failing = try await server.send(.get, "/health")
      #expect(failing.status == 503)
      #expect(try await server.send(.get, "/health").body == failing.body)
      #expect(try errors(failing.body).map(\.code) == ["SERVICE_UNAVAILABLE"])
      // the reason is the journal's, never the answer's
      #expect(!String(decoding: failing.body, as: UTF8.self).contains(lever.file.path))
      // one line, the cause's: an `api: refused` beside it would count the failure twice
      let reasons = try server.journal().filter { $0.contains(#""path":"/health""#) }
      #expect(reasons.count == 1, "\(reasons)")
      #expect(reasons.first?.contains(#""msg":"api: unexpected""#) == true, "\(reasons)")
      #expect(
        reasons.first?.contains("the tests' lever DATABASE_FAILS_WHILE") == true, "\(reasons)")
      try FileManager.default.removeItem(at: lever.file)
      try server.clock.advance(seconds: 1)
      #expect(try await server.send(.get, "/health").status == 200)
    }
  }
}

@Test func aBatchTheServerCannotStoreIsAnswered500AndJournaledOnce() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      let key = try await createProject(server, "shop")
      try Data("writes".utf8).write(to: lever.file)
      let failed = try await sendRecords(server, key: key, makeBatch(start: true))
      #expect(failed.status == 500)
      #expect(try errors(failed.body).map(\.code) == ["UNEXPECTED_ERROR"])
      // one line, the cause's: the SDK sends the batch again, and a second line would count the failure twice
      let lines = try server.journal().filter { $0.contains(#""path":"/v1/SendRecords""#) }
      #expect(lines.count == 1, "\(lines)")
      #expect(lines.first?.contains(#""msg":"api: unexpected""#) == true, "\(lines)")
      #expect(lines.first?.contains("the tests' lever DATABASE_FAILS_WHILE") == true, "\(lines)")
    }
  }
}

/// Where the database fails the look for a call's key, the caller may be anybody: one line a second says such calls of a path, with how
/// many each line stands for, however right their keys are.
@Test func callsWhoseKeyTheDatabaseCannotLookForHaveOneLineASecond() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      let key = try await createProject(server, "shop")
      try Data().write(to: lever.file)
      let calls = 12
      for _ in 0..<calls {
        #expect(try await sendRecords(server, key: key, makeBatch(start: true)).status == 500)
      }
      func said() throws -> [Int?] {
        struct Line: Decodable { var calls: Int? }
        return try server.journal().filter {
          $0.contains(#""msg":"api: unexpected""#) && $0.contains(#""path":"/v1/SendRecords""#)
        }.map { try JSONDecoder().decode(Line.self, from: Data($0.utf8)).calls }
      }
      // the clock stands still, so all came in one second
      #expect(try said() == [1])
      try server.clock.advance(seconds: 1)
      let isTheRestSaid = try await becomesTrue { try said() == [1, calls - 1] }
      let lines = try said()
      #expect(isTheRestSaid, "\(lines)")
    }
  }
}

@Test func aToolTheServerCannotReadForIsAnsweredWithoutTheCauseAndThePassesStop() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      let agent = [
        (name: "Authorization", value: "Bearer \(try await createToken(server, "daily-agent"))")
      ]
      #expect(try await server.send(.get, "/api/v1/status", headers: agent).status == 200)
      try Data().write(to: lever.file)
      let failed = try await server.send(.get, "/api/v1/status", headers: agent)
      #expect(failed.status == 500)
      #expect(try errors(failed.body).map(\.code) == ["UNEXPECTED_ERROR"])
      #expect(
        !String(decoding: failed.body, as: UTF8.self).contains(
          "the tests' lever DATABASE_FAILS_WHILE"))
      // the cause is the journal's
      let causes = try server.journal().filter {
        $0.contains(#""msg":"api: unexpected""#)
          && $0.contains("the tests' lever DATABASE_FAILS_WHILE")
      }
      #expect(causes.count == 1, "\(causes)")
      try await waitForJournal(server, #""msg":"verify: stopped""#)
      // a failure of the server's is found by its level, whatever its msg
      let failures = try server.journal().filter {
        $0.contains("the tests' lever DATABASE_FAILS_WHILE") && !$0.contains(#""level":"error""#)
      }
      #expect(failures.isEmpty, "\(failures)")
      try FileManager.default.removeItem(at: lever.file)
      #expect(try await server.send(.get, "/api/v1/status", headers: agent).status == 200)
    }
  }
}

@Test func aReleaseTheServerCannotStoreIsJournaledOnceWithItsRoute() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      _ = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      try Data("writes".utf8).write(to: lever.file)
      let failed = try await server.send(
        .post, "/api/v1/releases?project=shop&service=android&version=1&build=1",
        headers: [(name: "Authorization", value: "Bearer \(ci)")],
        body: Data(String(repeating: "a", count: 40).utf8))
      #expect(failed.status == 500)
      #expect(try errors(failed.body).map(\.code) == ["UNEXPECTED_ERROR"])
      // one line, the cause's, of the request's own route: an `api: refused` beside it would count the failure twice
      let lines = try server.journal().filter { $0.contains(#""path":"/api/v1/releases""#) }
      #expect(lines.count == 1, "\(lines)")
      #expect(lines.first?.contains(#""msg":"api: unexpected""#) == true, "\(lines)")
      #expect(lines.first?.contains(#""method":"POST""#) == true, "\(lines)")
      #expect(lines.first?.contains("the tests' lever DATABASE_FAILS_WHILE") == true, "\(lines)")
      // whose release step it was, as a refused one's line says
      #expect(lines.first?.contains(#""token":"release-step""#) == true, "\(lines)")
      #expect(lines.first?.contains(#""project":"shop""#) == true, "\(lines)")
      let unrouted = try server.journal().filter { $0.contains(#""path":"tools""#) }
      #expect(unrouted.isEmpty, "\(unrouted)")
    }
  }
}

@Test func aVerbTheServerCannotStoreIsJournaledWithItsMethodAndPath() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      _ = try await createProject(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      try Data("writes".utf8).write(to: lever.file)
      let failed = try await server.send(
        .post, "/api/v1/findings/note",
        headers: [(name: "Authorization", value: "Bearer \(agent)")],
        body: Data(#"{"id":"1","text":"x"}"#.utf8))
      #expect(failed.status == 500, "\(String(decoding: failed.body, as: UTF8.self))")
      #expect(try errors(failed.body).map(\.code) == ["UNEXPECTED_ERROR"])
      // the verb's failure and its count's, each of the verb's own route
      let lines = try server.journal().filter { $0.contains(#""msg":"api: unexpected""#) }
      #expect(lines.count == 2, "\(lines)")
      let elsewhere = lines.filter {
        !$0.contains(#""method":"POST""#) || !$0.contains(#""path":"/api/v1/findings/note""#)
      }
      #expect(elsewhere.isEmpty, "\(lines)")
    }
  }
}

/// A read tool answered while the database's writer fails and its readers answer writes one api: unexpected line, its
/// error beginning "not counted": the call was answered, its count was lost, and no 500 or other line went with it.
@Test func aReadToolAnsweredWhoseCountFailsWritesNotCountedAlone() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      _ = try await createProject(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      try Data("writes".utf8).write(to: lever.file)
      let answered = try await server.send(
        .get, "/api/v1/status", headers: [(name: "Authorization", value: "Bearer \(agent)")])
      #expect(answered.status == 200, "\(String(decoding: answered.body, as: UTF8.self))")
      let lines = try server.journal().filter { $0.contains(#""msg":"api: unexpected""#) }
      #expect(lines.count == 1, "\(lines)")
      #expect(lines.first?.contains(#""error":"not counted"#) == true, "\(lines)")
      #expect(lines.first?.contains(#""path":"/api/v1/status""#) == true, "\(lines)")
    }
  }
}

@Test func aReportWaitsWhileTheDatabaseFailsAndIsReadOnceItAnswers() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: ["WORKER_OFF=1"]) { server in
      let key = try await createProject(server, "shop")
      let crash = javaCrash(pid: 1, message: "cart is empty")
      #expect(try await sendRecords(server, key: key, makeBatch(exits: [crash])).status == 200)
    }
    try Data("writes".utf8).write(to: lever.file)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      try await waitForJournal(server, #""msg":"worker: stopped""#)
      try await waitForJournal(server, #""msg":"daily: stopped""#)
      let failures = try server.journal().filter {
        $0.contains("the tests' lever DATABASE_FAILS_WHILE") && !$0.contains(#""level":"error""#)
      }
      #expect(failures.isEmpty, "\(failures)")
      #expect(try await server.send(.get, "/health").status == 503)
      let key = try #require(
        try await server.run(["key", "list", "shop"]).stdout.split(separator: " ").first)
      // a batch the database cannot take is answered 500, which an SDK sends again, never a 400 it would drop
      let refused = try await sendRecords(
        server, key: String(key), makeBatch(exits: [javaCrash(pid: 2, message: "y")]))
      #expect(refused.status == 500)
      let readWhileFailing = try server.journal().filter {
        $0.contains(#""msg":"worker: symbolicated""#)
      }
      #expect(readWhileFailing.isEmpty, "\(readWhileFailing)")
      try FileManager.default.removeItem(at: lever.file)
      try await waitForJournal(server, #""msg":"worker: symbolicated""#)
      let read = try server.journal().filter { $0.contains(#""msg":"worker: symbolicated""#) }
      #expect(read.count == 1, "\(read)")
    }
  }
}

@Test func aDatabaseLeverThatIsNoAbsolutePathIsRefused() async throws {
  try await withServer { server in
    let run = try await server.run(["version"], environment: ["DATABASE_FAILS_WHILE=fails"])
    #expect(run.end == .exited(2))
    #expect(
      run.stderr.contains("DATABASE_FAILS_WHILE is fails, not an absolute path"), "\(run.stderr)")
  }
}

/// Where a stop finds the server: its daily pass, the first at a start, or its worker once it read `read` reports, by two
/// writes each after the start's two, where the one or the other of what the next one writes waits: that its reading
/// begins, or what was read.
@Test(arguments: [
  (freeWrites: 0, read: 0), (freeWrites: 20, read: 9), (freeWrites: 21, read: 9),
])
func aStopIsNoFailureInTheJournal(freeWrites: Int, read: Int) async throws {
  let inWorker = read > 0
  try await withFolder { folder in
    try await withServer(in: folder, environment: ["WORKER_OFF=1"]) { server in
      let key = try await createProject(server, "shop")
      let crashes = (1...40).map { javaCrash(pid: Int32($0), message: "cart \($0) is empty") }
      #expect(try await sendRecords(server, key: key, makeBatch(exits: crashes)).status == 200)
    }
    let lever = lever(in: folder)
    try Data("held \(freeWrites)".utf8).write(to: lever.file)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      if inWorker {
        // A stop before the writer holds would find nothing that waits. That the tenth's beginning waits is seen nowhere
        // outside the server: a stop in the moment between the ninth's line and it passes the case too.
        try await waitForJournal(server, #""msg":"worker: symbolicated""#, count: read)
      }
      if freeWrites == 21 {
        let waits = try await becomesTrue { try isBeingRead(server, report: Int64(read) + 1) }
        #expect(waits, "the next report's reading began, and what was read waits")
      }
      // a refusal a client caused is a notice, never the server's failure
      let refused = try await server.send(.get, "/nowhere")
      #expect(refused.status == 404)
    }
    let journal = try String(contentsOf: folder.appending(path: "serve.out"), encoding: .utf8)
      .split(separator: "\n").map(String.init)
    let lines = journal.filter { $0.contains(#""msg":"worker: symbolicated""#) }
    #expect(lines.count == read)
    let hasSwept = journal.contains { $0.contains(#""msg":"sweep""#) }
    #expect(hasSwept == inWorker)
    let hasCaughtUp = journal.contains { $0.contains(#""msg":"serve: caught up""#) }
    #expect(hasCaughtUp == inWorker, "the start's passes ran only where the stop came after them")
    let levels = journal.filter {
      !$0.contains(#""level":"info""#) && !$0.contains(#""msg":"api: refused""#)
        && !$0.contains(#""msg":"serve: test levers set""#)
    }
    #expect(levels.isEmpty, "\(levels)")
    let refusals = journal.filter { $0.contains(#""msg":"api: refused""#) }
    #expect(refusals.count == 1, "\(refusals)")
    #expect(refusals.first?.contains(#""level":"notice""#) == true, "\(refusals)")
  }
}

/// Where a stop finds the look of the one deploy due: its own write, the next after the daily pass's two, waits, or it
/// failed and the write of its next look waits.
@Test(arguments: [(freeWrites: 2, lookFails: false), (freeWrites: 3, lookFails: true)])
func aStopInALookIsNoFailureInTheJournal(freeWrites: Int, lookFails: Bool) async throws {
  let spilledBytes = 16 << 20
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      try await launches(
        server, key: try await createProject(server, "shop"), version: "1.0", count: 4)
      guard lookFails else { return }
      // what a look writes before it is refused is more than SQLite keeps in memory, so the log's length shows it
      try command([
        "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path,
        """
        CREATE TABLE spilled (bytes BLOB);
        CREATE TRIGGER refused BEFORE UPDATE ON deploys
        BEGIN
          INSERT INTO spilled VALUES (zeroblob(\(spilledBytes)));
          SELECT RAISE(ABORT, 'no look is written');
        END
        """,
      ])
    }
    let lever = lever(in: folder)
    try Data("held \(freeWrites)".utf8).write(to: lever.file)
    try await withServer(
      in: folder, clockOffsetSeconds: hourSeconds, environment: [lever.setting, "WORKER_OFF=1"]
    ) { server in
      try await waitForJournal(server, #""msg":"sweep""#)
      if lookFails {
        let log = server.folder.appending(path: "vigil.db-wal").path
        let hasFailed = try await becomesTrue {
          let size = try FileManager.default.attributesOfItem(atPath: log)[.size] as? Int
          return size ?? 0 > spilledBytes / 2
        }
        #expect(hasFailed, "no look wrote to the log")
      }
      #expect(try await server.send(.get, "/nowhere").status == 404)
    }
    let journal = try String(contentsOf: folder.appending(path: "serve.out"), encoding: .utf8)
      .split(separator: "\n").filter { $0.contains(#""msg":"verify"#) }
    #expect(journal.isEmpty, "\(journal)")
  }
}

@Test func theTestLeversSetAreAWarningAtStart() async throws {
  try await withFolder { folder in
    try await withServer(in: folder, environment: ["WORKER_OFF=1"]) { server in
      let lines = try server.journal().filter { $0.contains(#""msg":"serve: test levers set""#) }
      #expect(lines.count == 1, "\(lines)")
      #expect(lines.first?.contains(#""levers":["CLOCK_FILE","WORKER_OFF"]"#) == true, "\(lines)")
      #expect(lines.first?.contains(#""level":"warning""#) == true, "\(lines)")
    }
  }
  try await withServerOnTheMachinesClock { server in
    let lines = try server.journal().filter { $0.contains(#""msg":"serve: test levers set""#) }
    #expect(lines.isEmpty, "\(lines)")
  }
}

/// A tick that could not read the table compares with what it last read, so both commands are in one round: a binary
/// declared again with another reason was undeclared first, and the journal's last line says how it stands.
@Test func aBinaryDeclaredAgainWithinARoundIsJournaledUndeclaredFirst() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      _ = try await createProject(server, "shop")
      func admin(_ arguments: String...) async throws {
        let run = try await server.run(["binary"] + arguments)
        #expect(run.end == .exited(0), "\(arguments): \(run.stderr)")
      }
      try await waitForTheStartPasses(server)
      try await admin("declare", "shop", "libvendor.so", "--reason", "first")
      try await waitForJournal(server, #""msg":"binary: declared""#)
      try Data().write(to: lever.file)
      try await admin("undeclare", "shop", "libvendor.so")
      try await admin("declare", "shop", "libvendor.so", "--reason", "second")
      try FileManager.default.removeItem(at: lever.file)
      try await waitForJournal(server, #""msg":"binary: declared""#, count: 2)
      try await waitForJournal(server, #""msg":"binary: undeclared""#)
      let said = try server.journal().compactMap { line in
        ["declared", "undeclared"].first { line.contains(#""msg":"binary: \#($0)""#) }
      }
      #expect(said == ["declared", "undeclared", "declared"])
    }
  }
}

@Test func aLogLevelThatIsNoLevelIsRefused() async throws {
  try await withServer { server in
    for level in ["verbose", "DEBUG"] {
      let run = try await server.run(["version"], environment: ["LOG_LEVEL=\(level)"])
      #expect(run.end == .exited(2))
      #expect(
        run.stderr.contains(
          "LOG_LEVEL is \(level), not one of trace, debug, info, notice, warning, error, critical"),
        "\(run.stderr)")
    }
    #expect(try await server.run(["version"], environment: ["LOG_LEVEL=debug"]).end == .exited(0))
  }
}

@Test func aQuestionNoReaderWasFreeForIsAnsweredBusyAndToAskAgain() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      _ = try await createProject(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      try Data("crowded".utf8).write(to: lever.file)
      let busy = try await server.run(
        ["groups", "--project", "shop", "--service", "android"],
        environment: ["VIGIL_TOKEN=\(agent)"])
      #expect(busy.end == .exited(1))
      let refusal = try #require(try errors(Data(busy.stdout.utf8)).first, "\(busy.stdout)")
      #expect(refusal.status == "503")
      #expect(refusal.code == "BUSY")
      // the question is not at fault: a shorter window would wait as long
      #expect(refusal.detail.contains("ask it again"), "\(refusal.detail)")
      #expect(busy.stdout.contains(#""retry_after_seconds":10"#), "\(busy.stdout)")
      // the API's answer says when in its header too, as ingest's 429 does
      let byAPI = try await server.send(
        .get, "/api/v1/groups?project=shop&service=android",
        headers: [(name: "Authorization", value: "Bearer \(agent)")])
      #expect(byAPI.status == 503)
      #expect(byAPI.header("Retry-After") == "10", "\(byAPI.headers)")
    }
  }
}

@Test func aQuestionPastItsTimeLimitIsAnsweredQueryTimeout() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      let key = try await createProject(server, "shop")
      // a service is made by its first batch
      #expect(try await sendRecords(server, key: key, makeBatch(start: true)).status == 200)
      let agent = try await createToken(server, "daily-agent")
      try Data("late".utf8).write(to: lever.file)
      let late = try await server.run(
        ["groups", "--project", "shop", "--service", "android"],
        environment: ["VIGIL_TOKEN=\(agent)"])
      // the server's, not the call's: asking again unchanged takes as long
      #expect(late.end == .exited(1))
      let refusal = try #require(try errors(Data(late.stdout.utf8)).first, "\(late.stdout)")
      #expect(refusal.status == "504")
      #expect(refusal.code == "QUERY_TIMEOUT")
      // each call is told what of its own arguments reads less
      let hour: Int64 = 3_600_000
      let end = runStartMilliseconds - 3 * 24 * hour
      func before(_ hours: Int64) -> String { shownTime(end - hours * hour) }
      let to = before(0)
      let ofShop = ["--project", "shop", "--service", "android"]
      for (arguments, words) in [
        (
          ["groups"] + ofShop + ["--from", before(192), "--to", to],
          "takes as long: ask it with --from \(before(48)), the last quarter of its window"
        ),
        (
          ["operations"] + ofShop + ["--from", before(192), "--to", to],
          "--from \(before(48)), the last quarter of its window, or with --name <an operation's name>, which"
        ),
        (
          ["operations"] + ofShop + ["--to", to, "--name", "checkout"],
          "takes as long: ask it with --from \(before(6)), the last quarter of its window"
        ),
        (
          ["logs"] + ofShop + ["--to", to, "--text", "cart"],
          "--from \(before(6)), the last quarter of its window, or with --severity warn, which"
        ),
        (
          // no line of info is left out by asking for it, and a skip is of the rows of the call it was given with
          ["logs"] + ofShop
            + ["--to", to, "--text", "cart", "--severity", "info", "--skip", "50"],
          "--from \(before(6)), the last quarter of its window, without --skip, or with --severity warn, which reads the "
            + "lines at or above it alone, without --skip\n"
        ),
        (
          ["logs"] + ofShop + ["--to", to, "--severity", "error"],
          "takes as long: ask it with --from \(before(6)), the last quarter of its window\n"
        ),
        (
          ["groups"] + ofShop + ["--from", before(192), "--to", to, "--skip", "50"],
          "--from \(before(48)), the last quarter of its window, without --skip\n"
        ),
        // lines are by their instances' clocks, which may stand long before the kept days
        (
          ["logs"] + ofShop + ["--from", before(24 * 200 + 8), "--to", before(24 * 200)],
          "takes as long: ask it with --from \(before(24 * 200 + 2)), the last quarter of its window, or with --severity"
        ),
        // a window that is refused says so, whatever the database does
        (
          ["logs"] + ofShop + ["--from", before(192), "--to", to, "--skip", "50"],
          "hours one logs answer reads: give --to "
        ),
        (["status"], "ask it with --project <slug>, which reads that project alone"),
        (["findings"], "takes as long: no argument of it reads less"),
      ] {
        let late = try await server.run(arguments, environment: ["VIGIL_TOKEN=\(agent)"])
        let detail = try errors(Data(late.stdout.utf8)).first?.detail ?? late.stdout
        #expect((detail + "\n").contains(words), "\(arguments): \(detail)")
      }
      /// What begins the last quarter of the window, in milliseconds as the server's clock gives them.
      func lastQuarter(from start: Int64, to end: Int64) -> String {
        shownTime((3 * end + start) / 4)
      }
      // the clock stands still
      let now = try server.clock.milliseconds()
      // of a window that reaches past what is kept, less than what it read: a quarter of what lies between the first of the
      // 30 kept days, counted from now, and its end
      let past = try await server.run(
        ["groups"] + ofShop + ["--from", before(24 * 200), "--to", to],
        environment: ["VIGIL_TOKEN=\(agent)"])
      let ofThePast = try #require(try errors(Data(past.stdout.utf8)).first, "\(past.stdout)")
        .detail
      let ofTheKeptDays = lastQuarter(from: now - 30 * 24 * hour, to: end)
      #expect(
        ofThePast.hasSuffix(
          "ask it with --from \(ofTheKeptDays), the last quarter of its window's kept days"),
        "\(ofThePast)")
      // of a window that ends hours from now, what came before now: a quarter of the 4 hours, and none of the 12 to come
      let today = try await server.run(
        ["operations"] + ofShop
          + [
            "--from", shownTime(now - 4 * hour), "--to", shownTime(now + 12 * hour), "--name",
            "checkout",
          ],
        environment: ["VIGIL_TOKEN=\(agent)"])
      let ofToday = try #require(try errors(Data(today.stdout.utf8)).first, "\(today.stdout)")
        .detail
      #expect(
        ofToday.hasSuffix(
          "ask it with --from \(shownTime(now - hour)), the last quarter of its window"),
        "\(ofToday)")
      let byMCP = try await mcpCall(
        server, token: agent,
        #"{"name":"groups","arguments":{"project":"shop","service":"android"}}"#)
      #expect(byMCP.isError)
      #expect(byMCP.text.contains("QUERY_TIMEOUT"), "\(byMCP.text)")
      let counted = try server.journal().filter {
        $0.contains(#""msg":"tool""#) && $0.contains(#""outcome":"QUERY_TIMEOUT""#)
      }
      #expect(counted.count == 14, "\(counted)")
      // what no limit times (ingest, the passes) goes on
      #expect(try await server.send(.get, "/health").status == 200)
      try FileManager.default.removeItem(at: lever.file)
      let asked = try await server.run(
        ["groups", "--project", "shop", "--service", "android"],
        environment: ["VIGIL_TOKEN=\(agent)"])
      #expect(asked.end == .exited(0), "\(asked.stdout)")
    }
  }
}

/// Runs `body` while another process holds the database's one writer, as a long write of vigil's own does. A write that waits for
/// it gives up after ten seconds (OneSQLite's `busyTimeout`), so `body`, and the writer's release after it, run on threads of their
/// own.
func whileTheWriterIsHeld(_ server: Server, _ body: () async throws -> Void) async throws {
  let holding = server.folder.appending(path: "holding")
  let release = server.folder.appending(path: "release")
  let database = server.folder.appending(path: "vigil.db").path
  // the command ends once `release` is there, and its transaction with it
  let holder = Task {
    try await withCheckedThrowingContinuation { ended in
      Thread.detachNewThread {
        ended.resume(
          with: Result {
            try command([
              "sqlite3", "-bail", database, "PRAGMA busy_timeout = 10000", "BEGIN IMMEDIATE",
              ".system touch '\(holding.path)'; until [ -e '\(release.path)' ]; do sleep 0.02; done",
            ])
          })
      }
    }
  }
  let isHeld = try await becomesTrue { FileManager.default.fileExists(atPath: holding.path) }
  let ran = try await onThreadsOfItsOwn {
    let ran: Result<Void, any Error>
    do {
      ran = .success(try await body())
    } catch {
      ran = .failure(error)
    }
    try Data().write(to: release)
    return ran
  }
  _ = try await holder.value
  guard isHeld else { throw HarnessError(description: "sqlite3 did not come to hold the writer") }
  try ran.get()
}

/// Whoever likes calls `/health`, and each call that waits for the writer holds a connection: past a few, one is answered at
/// once that vigil is there and its writer is not free, and every other route's callers have the connections.
@Test func healthAnswers429WhileAsManyCallsAsMayWaitForTheWriter() async throws {
  try await withServer { server in
    let most = 16
    try server.clock.advance(seconds: 1)
    try await whileTheWriterIsHeld(server) {
      let ask = "GET /health HTTP/1.1\r\nHost: vigil\r\n\r\n"
      // one of them is a call too many, so the others wait
      try await server.withSilentConnections(most + 1, sending: ask) {
        try await waitForJournal(server, #""path":"/health""#)
        let answer = try await server.send(.get, "/health")
        #expect(answer.status == 429)
        #expect(answer.header("Retry-After") == "1")
        #expect(try errors(answer.body).map(\.code) == ["BUSY"])
        let line = try server.journal().filter { $0.contains(#""path":"/health""#) }
        #expect(line.count == 1, "\(line)")
        #expect(line.first?.contains(#""status":429"#) == true, "\(line)")
        #expect(line.first?.contains(#""level":"notice""#) == true, "\(line)")
      }
    }
    // the writer is free again
    let isAnswered = try await becomesTrue {
      try server.clock.advance(seconds: 1)
      return try await server.send(.get, "/health").status == 200
    }
    #expect(isAnswered)
  }
}

/// The operator reads what an agent was told where the agent's own output is not at hand, and never the words it searched for.
@Test func aRefusedToolCallSaysWhyInTheJournalAndNeverTheTextSearchedFor() async throws {
  struct Line: Decodable, Equatable {
    var outcome: String
    var detail: String?
    var parameter: String?
    var project: String?
    var service: String?
    var from: String?
    var to: String?
    var searched: [String]?

    enum CodingKeys: String, CodingKey {
      case outcome, detail, parameter, project, service, from, to
      case searched = "searched_text_left_out"
    }
  }
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      _ = try await createProject(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      let ofShop = ["logs", "--project", "shop", "--service", "android"]
      /// The refusal's detail, and the line of the call.
      func call(_ arguments: [String]) async throws -> (told: String?, line: Line) {
        let answer = try await server.run(arguments, environment: ["VIGIL_TOKEN=\(agent)"])
        let calls = try server.journal().filter { $0.contains(#""msg":"tool""#) }
        let line = calls.last ?? "no call is journaled"
        #expect(!line.contains("hunter2"), "\(line)")
        let isAnswered = answer.end == .exited(0)
        let told = isAnswered ? nil : try errors(Data(answer.stdout.utf8)).first?.detail
        return (told, try JSONDecoder().decode(Line.self, from: Data(line.utf8)))
      }
      let answered = try await call(["status"])
      #expect(answered.line == Line(outcome: "ok"))

      // refused for the very text that it searched for
      let unsplit = try await call(ofShop + ["--attr", "hunter2", "--severity", "warn"])
      let wanted =
        "not <key>=<value>: the attribute's key as a line of logs shows it, an equals sign, and the whole of its value"
      #expect(unsplit.told == "attr is \"hunter2\", \(wanted)")
      #expect(
        unsplit.line
          == Line(
            outcome: "PARAMETER_ERROR.INVALID", detail: "attr is \(wanted)", parameter: "attr",
            searched: ["attr"]))
      let noProject = try await call([
        "groups", "--project", "nowhere", "--service", "android",
      ])
      #expect(noProject.told?.contains("nowhere") == true)
      #expect(
        noProject.line
          == Line(outcome: "NOT_FOUND", detail: noProject.told, parameter: "project"))

      let from = shownTime(runStartMilliseconds - 3_600_000)
      let to = shownTime(runStartMilliseconds)
      for (says, outcome) in [("late", "QUERY_TIMEOUT"), ("crowded", "BUSY")] {
        try Data(says.utf8).write(to: lever.file)
        let refused = try await call(
          ofShop + ["--from", from, "--to", to, "--text", "hunter2", "--attr", "user=hunter2"])
        #expect(refused.told != nil)
        #expect(
          refused.line
            == Line(
              outcome: outcome, detail: refused.told, project: "shop", service: "android",
              from: from, to: to, searched: ["attr", "text"]))
        // what was left out is no argument of the call's
        let ofStatus = try await call(["status"])
        #expect(ofStatus.line == Line(outcome: outcome, detail: ofStatus.told))
      }
    }
  }
}

/// systemd kills a serve whose tick stands still, and the journal's last line before says which pass it stood in.
@Test(arguments: [
  // the daily pass comes a day after the start's, and the first look at a deploy an hour after it
  (pass: "daily", isDeployed: false, after: 24 * hourSeconds),
  (pass: "verify", isDeployed: true, after: 2 * hourSeconds),
])
func aPassThatDoesNotReturnIsNamedInTheJournal(pass: String, isDeployed: Bool, after: Int64)
  async throws
{
  struct Line: Decodable {
    var level: String
    var pass: String
    var started: Int64

    enum CodingKeys: String, CodingKey {
      case level, pass
      case started = "started_at_ms"
    }
  }
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      let key = try await createProject(server, "shop")
      if isDeployed {
        try await launches(server, key: key, version: "1.0", count: 3)
        try await launches(server, key: key, version: "2.0", count: 3)
      }
      try await waitForJournal(server, #""msg":"serve: caught up""#)
      // each write waits from here on
      try Data("held 0".utf8).write(to: lever.file)
      try server.clock.advance(seconds: after)
      let startedAt = try server.clock.milliseconds()
      let isSaid = try await becomesTrue {
        try server.journal().contains { $0.contains(#""msg":"serve: pass running long""#) }
      }
      #expect(isSaid)
      let said = try server.journal().filter { $0.contains(#""msg":"serve: pass running long""#) }
      #expect(said.count == 1, "\(said)")
      let line = try JSONDecoder().decode(Line.self, from: Data((said.first ?? "").utf8))
      #expect(line.level == "warning")
      #expect(line.pass == pass)
      #expect(line.started == startedAt)
    }
  }
}
