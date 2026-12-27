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

/// The first call of a session: of each service its newest release and when it was last heard, and what keeps an answer from
/// holding all that happened.
@Test func theStatusSaysOfEachServiceItsNewestReleaseAndWhenItWasLastHeard() async throws {
  try await withFolder { folder in
    let (key, agent) = try await withServer(in: folder) { server in
      let agent = try await createToken(server, "daily-agent")
      #expect(try await status(server, token: agent).answer.head.contains("no data"))
      let key = try await createProject(server, "shop")
      let never = try await status(server, token: agent)
      #expect(never.standing.map(\.line) == ["noSignal"])
      #expect(never.standing.first?.project == "shop")
      #expect(never.standing.first?.words.contains("no batch ever arrived") == true)
      for version in ["1.0", "2.0"] {
        let sent = try await sendAppBatch(
          server, key: key, appBatch([appRun()], launch: appLaunch(version: version)))
        #expect(sent.status == 200)
      }
      let heard = shownTime(try server.clock.milliseconds())
      let now = try await status(server, token: agent)
      #expect(now.standing.isEmpty)
      let android = try now.service("android")
      #expect(try android.value("newest_release") == "2.0 (212)")
      #expect(try android.value("last_heard") == heard)
      // a project is asked for by its slug, and one that is not there is refused by what lists them
      let one = try await lines(server, token: agent, ["status", "--project", "shop"])
      #expect(one.head.hasPrefix("status project=shop; "), "\(one.head)")
      #expect(one.tables.map(\.records) == now.answer.tables.map(\.records))
      let unknown = try await verb(server, token: agent, ["status", "--project", "nosuch"])
      #expect(unknown.end == .exited(2))
      #expect(
        try errors(Data(unknown.stdout.utf8)).map(\.detail) == [
          "no project is named \"nosuch\": vigil status lists them"
        ])
      return (key, agent)
    }
    try await withServer(in: folder, clockOffsetSeconds: 28 * hourSeconds) { server in
      let silent = try await status(server, token: agent)
      #expect(silent.standing.map(\.line) == ["staleSignal"])
      #expect(silent.standing.first?.service == "android")
      // a release of before that sends again is no newer one
      let sent = try await sendAppBatch(
        server, key: key, appBatch([], launch: appLaunch(version: "1.0")))
      #expect(sent.status == 200)
      let again = try await status(server, token: agent)
      #expect(again.standing.isEmpty)
      #expect(try again.service("android").value("newest_release") == "2.0 (212)")
    }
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
    let agent = try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      let uploaded = try await uploadSymbolFile(
        server, ci: ci, project: "shop", fixture("symbolicate/libcrasher.so"))
      #expect(uploaded.status == 200)
      // a symbol file the worker cannot open: the report's read fails
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o000], ofItemAtPath: try theSymbolFile(in: folder).path)
      let sent = try await sendAppBatch(
        server, key: key, appBatch([appExit(try nativeCrash(pid: 7))]))
      #expect(sent.status == 200)
      try await waitForJournal(server, #""msg":"worker: failed""#)
      return try await createToken(server, "daily-agent")
    }
    // no worker: the next report waits, and nine minutes of waiting are no backlog
    let receivedAt = try await withServer(in: folder, environment: ["WORKER_OFF=1"]) { server in
      let key = try #require(try await keyOf(server))
      let sent = try await sendAppBatch(
        server, key: key, appBatch([appExit(javaCrash(pid: 8, message: "cart is empty"))]))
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
