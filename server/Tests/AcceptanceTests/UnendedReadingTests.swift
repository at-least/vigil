import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

// server/SPEC.md 6.2 says what becomes of a report whose reading vigil did not end.

/// How many readings of a report may end vigil (`maxUnendedReadings` in Service).
private let maxUnendedReadings = 3

private struct Waiting: Decodable {
  var id: Int64
  var isBeingRead: Int
  var unendedReadings: Int
}

/// A report of the server, by the operator's query of what waits; nil once it was read or given up.
private func waiting(_ server: Server, report id: Int64) throws -> Waiting? {
  let queries = try runbookQueries().filter { $0.contains("unended_readings") }
  let query = try #require(queries.count == 1 ? queries.first : nil)
  let answer = try command([
    "sqlite3", "-bail", "-json", server.folder.appending(path: "vigil.db").path, query,
  ])
  let decoder = JSONDecoder()
  decoder.keyDecodingStrategy = .convertFromSnakeCase
  // no row is no text, and no array of none
  return try decoder.decode([Waiting].self, from: Data((answer.isEmpty ? "[]" : answer).utf8))
    .first { $0.id == id }
}

/// Whether the server's worker is reading the report.
func isBeingRead(_ server: Server, report id: Int64) throws -> Bool {
  try waiting(server, report: id)?.isBeingRead == 1
}

/// Waits until the server's worker has begun to read its first report, `unended` readings of which it knows did not end: one
/// that it has not counted yet is still said to be on.
private func waitForAReading(_ server: Server, unended: Int) async throws {
  let hasBegun = try await becomesTrue {
    let first = try waiting(server, report: 1)
    return first?.isBeingRead == 1 && first?.unendedReadings == unended
  }
  guard hasBegun else {
    throw HarnessError(description: "no reading began: \(try server.journal())")
  }
}

/// The lines of the server's journal of what became of a report's reading, each its `msg`, its report, and its reason or
/// how many times.
private func readings(_ server: Server) throws -> [String] {
  struct Line: Decodable {
    var msg: String
    var report: Int64?
    var reason: String?
    var times: Int?
  }
  return try server.journal().map { try JSONDecoder().decode(Line.self, from: Data($0.utf8)) }
    .filter { $0.msg.hasPrefix("worker: ") }.map { line in
      [line.msg, line.report.map { "\($0)" }, line.reason, line.times.map { "\($0)" }]
        .compactMap { $0 }.joined(separator: " ")
    }
}

/// Sends two crashes to a server that holds each reading, then ends it by `end` in the middle of the first one's, and so
/// each server after it, `maxUnendedReadings` in all; answers what the last one, which holds no reading, does with them,
/// and what each of those before it said of a reading that did not end. The last one's journal is read once it says that
/// it read as many reports as `read`; `countsEnds` is whether each start counts the end before it.
private func readAfterEnds(
  read: Int, countsEnds: Bool, _ end: (Server) async throws -> Void
) async throws -> (last: [String], said: [[String]], first: (isRead: Bool, head: String)) {
  try await withFolder { folder in
    let hold = folder.appending(path: "hold")
    try Data().write(to: hold)
    let lever = ["READING_HELD_WHILE=\(hold.path)"]
    var token = ""
    var said: [[String]] = []
    for start in 1...maxUnendedReadings {
      try await withServer(in: folder, environment: lever) { server in
        if start == 1 {
          let key = try await createProject(server, "shop")
          token = try await createToken(server, "daily-agent")
          let batch = try appBatch([
            appExit(javaCrash(pid: 1, message: "x")), appExit(javaCrash(pid: 2, message: "x")),
          ])
          let sent = try await sendAppBatch(server, key: key, batch)
          try #require(sent.status == 200)
        }
        try await waitForAReading(server, unended: countsEnds ? start - 1 : 0)
        said.append(try readings(server))
        try await end(server)
      }
    }
    try FileManager.default.removeItem(at: hold)
    let secret = token
    return try await withServer(in: folder, environment: lever) { server in
      try await waitForTheWorker(server)
      try await waitForJournal(server, #""msg":"worker: symbolicated""#, count: read)
      let first = try await answeredReport(server, token: secret, 1)
      return (try readings(server), said, (first.isRead, first.answer.head))
    }
  }
}

/// Killed in the middle of one report's reading as often as may be, the next start reads it no more: it is said why, and
/// the report behind it is read.
@Test func aReportWhoseReadingEndsVigilIsGivenUpAndHoldsNoOther() async throws {
  let (last, said, first) = try await readAfterEnds(read: 1, countsEnds: true) {
    try await $0.endAtOnce()
  }
  #expect(said == [[], ["worker: reading did not end 1 1"], ["worker: reading did not end 1 2"]])
  #expect(
    last == [
      "worker: reading did not end 1 3", "worker: not read 1 neverEnded", "worker: symbolicated 2",
    ])
  #expect(!first.isRead)
  #expect(first.head.contains("; not read, and never will be: neverEnded"), "\(first.head)")
}

/// A stop in order, as an upgrade's, in the middle of a report's reading is no fault of the report's, however often.
@Test func aReportWhoseReadingAStopEndedIsReadByTheNextStart() async throws {
  // the harness stops the server in order once the body returns
  let (last, said, first) = try await readAfterEnds(read: 2, countsEnds: false) { _ in }
  #expect(said == [[], [], []])
  #expect(last == ["worker: symbolicated 1", "worker: symbolicated 2"])
  #expect(first.isRead)
}

/// A stop waits for the requests under way, and systemd kills one that takes long: the reading was taken back before that.
@Test func aStopThatWaitsForAnUploadAndIsKilledCountsNoReading() async throws {
  try await withFolder { folder in
    let hold = folder.appending(path: "hold")
    try Data().write(to: hold)
    let lever = ["READING_HELD_WHILE=\(hold.path)"]
    try await withServer(in: folder, environment: lever) { server in
      let key = try await createProject(server, "shop")
      let batch = try appBatch([appExit(javaCrash(pid: 1, message: "x"))])
      #expect(try await sendAppBatch(server, key: key, batch).status == 200)
      try await waitForAReading(server, unended: 0)
      let ci = try await createToken(server, "ci", scope: "ci")
      try await server.whilePosting(
        "/api/v1/symbols?project=shop", declaringBytes: 1_000,
        headers: [(name: "Authorization", value: "Bearer \(ci)")]
      ) {
        try server.askToStop()
        let isTakenBack = try await becomesTrue { try waiting(server, report: 1)?.isBeingRead == 0 }
        #expect(isTakenBack, "the reading stands while the stop waits for the upload")
        try await server.endAtOnce()
      }
    }
    try FileManager.default.removeItem(at: hold)
    try await withServer(in: folder, environment: lever) { server in
      try await waitForJournal(server, #""msg":"worker: symbolicated""#)
      #expect(try readings(server) == ["worker: symbolicated 1"])
    }
  }
}

/// A database that takes no write as vigil starts, a full disk's, keeps the reading that did not end from being counted:
/// serve starts all the same, reads no report before it could, and counts it once the database answers.
@Test func aStartWhoseDatabaseFailsCountsTheReadingOnceItAnswers() async throws {
  try await withFolder { folder in
    let hold = folder.appending(path: "hold")
    let fails = folder.appending(path: "fails")
    try Data().write(to: hold)
    let levers = [
      "READING_HELD_WHILE=\(hold.path)", "DATABASE_FAILS_WHILE=\(fails.path)",
    ]
    try await withServer(in: folder, environment: levers) { server in
      let key = try await createProject(server, "shop")
      let batch = try appBatch([appExit(javaCrash(pid: 1, message: "x"))])
      #expect(try await sendAppBatch(server, key: key, batch).status == 200)
      try await waitForAReading(server, unended: 0)
      try await server.endAtOnce()
    }
    try FileManager.default.removeItem(at: hold)
    try Data("writes".utf8).write(to: fails)
    try await withServer(in: folder, environment: levers) { server in
      try await waitForJournal(server, #""msg":"worker: stopped""#)
      #expect(try await server.send(.get, "/health").status == 503)
      try FileManager.default.removeItem(at: fails)
      try await waitForJournal(server, #""msg":"worker: symbolicated""#)
      let said = try readings(server).filter { $0 != "worker: stopped" }
      #expect(said == ["worker: reading did not end 1 1", "worker: symbolicated 1"])
    }
  }
}
