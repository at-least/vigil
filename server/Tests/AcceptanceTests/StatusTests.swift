import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

/// A line of the status tool's `standing` table.
struct StatusLine {
  var line: String
  var project: String?
  var service: String?
  var names: String?
  /// What it means and what mends it.
  var words: String
}

/// The status tool's answer, as an agent reads it.
struct ReadStatus {
  var answer: Lines
  var standing: [StatusLine]

  init(_ answer: Lines) throws {
    self.answer = answer
    standing = try answer.records("standing").map { row in
      StatusLine(
        line: try row.value("line") ?? "-", project: try row.value("project"),
        service: try row.value("service"), names: try row.value("names"),
        words: try row.value("what") ?? "-")
    }
  }

  /// The service's line of the table of services.
  func service(_ name: String) throws -> Lines.Record {
    guard let row = try answer.records("services").first(where: { try $0.value("service") == name })
    else { throw HarnessError(description: "no service \(name): \(answer.tables)") }
    return row
  }
}

func status(_ server: Server, token: String) async throws -> ReadStatus {
  try ReadStatus(try await lines(server, token: token, ["status"]))
}

@Test func aProjectThatNeverSentAndOneWithNoDeployAreStatusLines() async throws {
  try await withServer { server in
    let agent = try await createToken(server, "daily-agent")
    #expect(try await status(server, token: agent).answer.head.contains("no data"))
    let key = try await createProject(server, "shop")
    let never = try await status(server, token: agent)
    #expect(never.standing.map(\.line) == ["noSignal"])
    #expect(never.standing.first?.project == "shop")
    #expect(never.standing.first?.words.contains("no batch ever arrived") == true)
    // registered, and two installs are no deploy: three production installs make it one
    try await launches(server, key: key, version: "1.0", count: 2)
    let undeployed = try await status(server, token: agent).standing
    #expect(undeployed.map(\.line) == ["noDeploy"])
    #expect(undeployed.first?.words.contains("3 production installs") == true)
    try await launches(server, key: key, version: "1.0", count: 2)
    #expect(try await status(server, token: agent).standing.isEmpty)
    // the next one runs beside it, and its release step never registered it
    try await launchesUnregistered(server, key: key, version: "2.0")
    let unregistered = try await status(server, token: agent).standing
    #expect(unregistered.map(\.line) == ["unregistered", "setupGap"])
    #expect(
      unregistered.last?.words
        == "1 gap of the release steps: vigil brief --id setup-shop lists them, each with its step, "
        + "as many as a brief holds")
  }
}

@Test func theStatusToolAnswersTheServersStatusToAnAgentToken() async throws {
  try await withServer { server in
    let agent = try await createToken(server, "daily-agent")
    let ci = try await createToken(server, "release-step", scope: "ci")
    _ = try await createProject(server, "shop")
    let byCI = try await server.run(["status"], environment: ["VIGIL_TOKEN=\(ci)"])
    #expect(byCI.end == .exited(2))
    #expect(try errors(Data(byCI.stdout.utf8)).first?.code == "FORBIDDEN_ERROR")
    let argued = try await server.send(
      .get, "/api/v1/status?projects=shop",
      headers: [(name: "Authorization", value: "Bearer \(agent)")])
    #expect(argued.status == 400)
    #expect(try errors(argued.body).first?.source?.parameter == #""projects""#)
    let byCLI = try await status(server, token: agent)
    #expect(byCLI.standing.map(\.line) == ["noSignal"])
    let byMCP = try await mcpCall(server, token: agent, #"{"name":"status","arguments":{}}"#)
    #expect(!byMCP.isError)
    #expect(byMCP.text.contains("\nnoSignal shop - - no batch"), "\(byMCP.text)")
  }
}

/// The work list says how many status lines stand and repeats none: a session that calls both reads each once.
@Test func findingsNameTheStatusAndRepeatNoneOfIt() async throws {
  try await withFolder { folder in
    let agent = try await findingOne(folder)
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      let key = try #require(try await keyOf(server))
      try await launchesUnregistered(server, key: key, version: "2.1")
    }
    try await withServer(in: folder, clockOffsetSeconds: 28 * hourSeconds) { server in
      try await waitForTheStartPasses(server)
      let standing = try await status(server, token: agent).standing
      // shop last sent 26 hours ago, and 2.1 was never registered
      #expect(standing.map(\.line) == ["staleSignal", "unregistered", "setupGap"])
      let run = try await server.run(["findings"], environment: ["VIGIL_TOKEN=\(agent)"])
      #expect(run.end == .exited(0))
      let found = try Lines(run.stdout)
      #expect(
        found.head.hasPrefix("findings; status lines that stand: 3, which vigil status reads"))
      #expect(try ListedWork.all(of: found).map(\.id) == ["1", "setup-shop"])
      for line in standing {
        #expect(!run.stdout.contains(line.line), "\(line.line): \(run.stdout)")
        #expect(!run.stdout.contains(line.words.prefix(40)), "\(line.line): \(run.stdout)")
      }
    }
    try await withServer(in: folder, clockOffsetSeconds: 28 * hourSeconds) { server in
      let key = try #require(try await keyOf(server))
      try await launches(server, key: key, version: "2.0", count: 1)
      let run = try await server.run(["findings"], environment: ["VIGIL_TOKEN=\(agent)"])
      #expect(
        run.stdout.hasPrefix("findings; status lines that stand: 2, which vigil status reads"))
    }
  }
}

/// The first call of a session shows a deploy that broke something: beside the release before it, its sessions, crashes,
/// errors and the operation whose failures rose, with the finding its look opened, under the names the next calls take.
@Test func theStatusShowsWhatADeployBroke() async throws {
  let credentials = Credentials()
  try await hourly([
    { server in
      let key = try await createProject(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      await credentials.set(key: key, ci: "", agent: agent)
      try await rateRelease(server, credentials, "1.0", 0, kills: 4)
      try await sendOperations(
        server, key: key, version: "1.0",
        runs("checkout", 300, firstSpan: 1) + runs("sync", 300, firstSpan: 1_001))
    },
    { server in
      let key = await credentials.key
      try await rateRelease(server, credentials, "2.0", 20)
      try await sendOperations(
        server, key: key, version: "2.0",
        runs("checkout", 300, failed: 60, firstSpan: 10_001) + runs("sync", 300, firstSpan: 11_001))
    },
    { server in
      let agent = await credentials.agent
      let answer = try await status(server, token: agent)
      let android = try answer.service("android")
      #expect(try android.value("release") == "2.0 (2.0)")
      #expect(try android.value("verdict") == "regressed")
      #expect(try android.value("sessions_or_roots/sampled") == "100/100>100/100")
      #expect(try android.value("crashed") == "4%>20%")
      #expect(try android.value("errors_per_session_or_root") == "0%>20%")
      #expect(try android.value("failed_or_over_budget") == "0%>10%")
      #expect(try android.value("open_findings") == "crashRate:1,failureRate:1,newError:1")
      let moved = answer.answer.records("moved_most")
      let movedNames = try moved.map { try $0.value("operation") }
      #expect(movedNames == ["checkout"])
      let movedFailures = try moved.map { try $0.value("failed_or_over_budget") }
      #expect(movedFailures == ["0%>20%"])
      // a project is asked for by its slug, and one that is not there is refused by what lists them
      let one = try await lines(server, token: agent, ["status", "--project", "shop"])
      #expect(one.head.hasPrefix("status project=shop; "), "\(one.head)")
      #expect(one.tables.map(\.records) == answer.answer.tables.map(\.records))
      let unknown = try await verb(server, token: agent, ["status", "--project", "nosuch"])
      #expect(unknown.end == .exited(2))
      #expect(
        try errors(Data(unknown.stdout.utf8)).map(\.detail) == [
          "no project is named \"nosuch\": vigil status lists them"
        ])
    },
  ])
}

@Test func noPageIsServed() async throws {
  try await withServer { server in
    let answer = try await server.send(.get, "/")
    #expect(answer.status == 404)
    #expect(try errors(answer.body).first?.code == "NOT_FOUND")
    #expect(answer.header("Content-Type") == "application/json")
  }
}

@Test func aHeadIsAnsweredAsItsGetWithoutTheBody() async throws {
  try await withServer { server in
    let agent = [(name: "Authorization", value: "Bearer \(try await createToken(server, "a"))")]
    for (path, headers, status) in [
      ("/health", [], 200), ("/api/v1/status", agent, 200), ("/api/v1/status", [], 401),
      ("/nothing", [], 404),
    ] {
      let get = try await server.send(.get, path, headers: headers)
      let head = try await server.send(.head, path, headers: headers)
      #expect(head.status == status, "\(path)")
      #expect(head.status == get.status, "\(path)")
      #expect(head.body.isEmpty, "\(path)")
      #expect(head.header("Content-Type") == get.header("Content-Type"), "\(path)")
    }
    // a probe's HEAD of /health is no refusal: only the paths that refuse a GET are
    let refused = try server.journal().filter { $0.contains(#""msg":"api: refused""#) }
    // of a caller with no token one line a second, and serve's clock stands still
    #expect(refused.count == 2, "\(refused)")
    let ofHealth = refused.filter { $0.contains(#""path":"/health""#) }
    #expect(ofHealth.isEmpty, "\(refused)")
  }
}

@Test func reportsNobodyReadAreStatusLines() async throws {
  try await withFolder { folder in
    let file = folder.appending(path: "blobs/symbols/1/elf/\(libcrasher)")
    let agent = try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      let uploaded = try await uploadSymbolFile(
        server, ci: ci, project: "shop", fixture("symbolicate/libcrasher.so"))
      #expect(uploaded.status == 200)
      // a symbol file the worker cannot open: the report's read fails
      try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
      let sent = try await sendRecords(
        server, key: key, makeBatch(exits: [try nativeCrash(pid: 7)]))
      #expect(sent.status == 200)
      try await waitForJournal(server, #""msg":"worker: failed""#)
      return try await createToken(server, "daily-agent")
    }
    // no worker: the next report waits, and nine minutes of waiting are no backlog
    let receivedAt = try await withServer(in: folder, environment: ["WORKER_OFF=1"]) { server in
      let key = try #require(try await keyOf(server))
      let sent = try await sendRecords(
        server, key: key, makeBatch(exits: [javaCrash(pid: 8, message: "cart is empty")]))
      #expect(sent.status == 200)
      let failed = try await status(server, token: agent).standing.filter {
        $0.line.hasPrefix("reports")
      }
      #expect(failed.map(\.line) == ["reportsFailed"])
      #expect(failed.first?.words.hasPrefix("read failed: 1 report,") == true)
      return try server.clock.milliseconds()
    }
    try await withServer(
      in: folder, clockOffsetSeconds: 11 * 60, environment: ["WORKER_OFF=1"]
    ) { server in
      let standing = try await status(server, token: agent).standing.filter {
        $0.line.hasPrefix("reports")
      }
      #expect(standing.map(\.line) == ["reportsWaiting", "reportsFailed"])
      let words = try #require(standing.first?.words)
      #expect(words.hasPrefix("unread: 1 report, the oldest since "), "\(words)")
      let since = words.dropFirst("unread: 1 report, the oldest since ".count).prefix {
        $0 != ","
      }
      let whole = Date.ISO8601FormatStyle(includingFractionalSeconds: since.contains("."))
      let oldest = try whole.parse(String(since)).timeIntervalSince1970
      #expect(Int64((oldest * 1_000).rounded()) == receivedAt, "\(words)")
      #expect(standing.last?.words.contains("read again later") == true)
    }
  }
}
