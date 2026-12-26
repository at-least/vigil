import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

// What a call has written has so many lines a second of its kind, and the rest are counted: server/SPEC.md 5.2. The server's
// clock stands still, so the calls between two of its steps are of one second.

/// The most lines a second of one kind (`linesOfAKindPerSecond` in HTTP).
private let linesOfAKind = 5

/// More calls than that, in one second.
private let flood = 12

/// What a test reads of a line that calls have written.
private struct Line: Decodable, Equatable {
  var project: String?
  var calls: Int?
  var lines: Int?
  var operations: Int?
  var commits: Int?
}

private func lines(_ server: Server, _ msg: String) throws -> [Line] {
  try server.journal().filter { $0.contains(#""msg":"\#(msg)""#) }
    .map { try JSONDecoder().decode(Line.self, from: Data($0.utf8)) }
}

/// The lines of `msg` once the second of the calls has passed, `count` of them.
private func linesOnceItPassed(_ server: Server, _ msg: String, count: Int) async throws -> [Line] {
  try server.clock.advance(seconds: 1)
  try await waitForJournal(server, #""msg":"\#(msg)""#, count: count)
  return try lines(server, msg)
}

private func batch(_ id: UUID = UUID(), span: Int = 1) throws -> Data {
  try makeBatch(
    logs: [log(runStartMilliseconds, .info, "a"), log(runStartMilliseconds, .info, "b")],
    operations: [operation(span: span)], batchID: id)
}

/// An app's key is in every copy of the app: a flood sent with it has a line for each call up to the bound, and then one for all
/// the others, which has their sums. Another project's call has its own line meanwhile.
@Test func aFloodOfBatchesHasItsLinesUpToTheBoundAndOneThatSumsTheRest() async throws {
  try await withServer { server in
    let shop = try await createProject(server, "shop")
    let bank = try await createProject(server, "bank")
    for number in 1...flood {
      #expect(try await sendRecords(server, key: shop, batch(span: number)).status == 200)
    }
    #expect(try await sendRecords(server, key: bank, batch()).status == 200)
    func own(_ project: String) -> Line { Line(project: project, lines: 2, operations: 1) }
    let ofTheSecond = Array(repeating: own("shop"), count: linesOfAKind) + [own("bank")]
    #expect(try lines(server, "ingest: stored") == ofTheSecond)
    let rest = flood - linesOfAKind
    let said = try await linesOnceItPassed(
      server, "ingest: stored", count: ofTheSecond.count + 1)
    #expect(
      said == ofTheSecond + [Line(project: "shop", calls: rest, lines: 2 * rest, operations: rest)])
  }
}

/// Each other line that a call with a project's key, a release step's token or an agent's has written has the bound too, each
/// kind its own.
@Test func eachKindOfLineThatACallHasWrittenHasTheBound() async throws {
  try await withServer { server in
    let shop = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let agent = try await createToken(server, "daily-agent")
    let bearer = { (token: String) in [(name: "Authorization", value: "Bearer \(token)")] }
    let id = UUID()
    let first = try await sendRecords(server, key: shop, batch(id))
    #expect(first.status == 200)
    let release = "/api/v1/releases?project=shop&service=android&version=1&build=1"
    let commit = Data(String(repeating: "a", count: 40).utf8)
    for _ in 0..<flood {
      #expect(try await sendRecords(server, key: shop, batch(id)).status == 200)
      #expect(try await sendRecords(server, key: shop, Data("{}".utf8)).status == 400)
      #expect(try await getSettings(server, key: shop, settingsCall()).status == 200)
      #expect(
        try await server.send(.post, release, headers: bearer(ci), body: commit).status == 200)
      #expect(
        try await uploadSymbolFile(server, ci: ci, project: "shop", mappingNamed("0a", "")).status
          == 200)
      #expect(
        try await uploadSymbolFile(server, ci: ci, project: "shop", Data()).status == 400)
      #expect(try await server.send(.get, "/api/v1/status", headers: bearer(agent)).status == 200)
      #expect(try await server.send(.get, "/api/v1/logs", headers: bearer(agent)).status == 400)
    }
    // a tool's refusals are a kind apart from its answers
    let kinds = [
      ("ingest: already stored", 1), ("ingest: refused", 1), ("settings: answered", 1),
      ("releases: registered", 1), ("symbols: stored", 1), ("api: refused", 1), ("tool", 2),
    ]
    for (msg, count) in kinds {
      let said = try lines(server, msg)
      #expect(said.map(\.calls) == Array(repeating: nil, count: count * linesOfAKind), "\(msg)")
    }
    try server.clock.advance(seconds: 1)
    for (msg, count) in kinds {
      let most = count * (linesOfAKind + 1)
      try await waitForJournal(server, #""msg":"\#(msg)""#, count: most)
      let said = try lines(server, msg)
      #expect(
        said.dropFirst(count * linesOfAKind).map(\.calls)
          == Array(repeating: flood - linesOfAKind, count: count), "\(msg): \(said)")
    }
    #expect(try lines(server, "releases: registered").last?.commits == flood - linesOfAKind)
  }
}

/// The server's own lines are held back by no flood: with the bound of a second met, in which the clock stands, the passes that
/// the database stops have their lines, and so has the verdict once it is mended.
@Test func aVerdictHasItsLineWhileAFloodWaits() async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      let key = try await createProject(server, "shop")
      try await launches(server, key: key, version: "1.0", count: 4)
      try Data("writes".utf8).write(to: lever.file)
      // past the time an app's deploy is decided by whatever it had
      try server.clock.advance(seconds: 15 * daySeconds)
      for _ in 0..<flood {
        #expect(try await sendRecords(server, key: key, batch()).status == 500)
      }
      let failed = #""path":"/v1/SendRecords""#
      func failures() throws -> [String] {
        try server.journal().filter {
          $0.contains(#""msg":"api: unexpected""#) && $0.contains(failed)
        }
      }
      try await waitForJournal(server, #""msg":"verify: stopped""#, count: 2)
      #expect(try lines(server, "verdict").isEmpty)
      try FileManager.default.removeItem(at: lever.file)
      try await waitForJournal(server, #""msg":"verdict""#)
      let ofTheSecond = try failures()
      #expect(ofTheSecond.count == linesOfAKind, "\(ofTheSecond)")
      try server.clock.advance(seconds: 1)
      try await waitForJournal(server, failed, count: linesOfAKind + 1)
      let last = try failures().last ?? ""
      #expect(last.contains(#""calls":\#(flood - linesOfAKind),"#), "\(last)")
    }
  }
}

/// A stop says what waits, though its second has not passed.
@Test func aStopSaysTheCallsThatNoLineHasSaid() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    for _ in 0..<flood {
      #expect(try await sendRecords(server, key: key, batch()).status == 200)
    }
    #expect(try lines(server, "ingest: stored").count == linesOfAKind)
    try server.askToStop()
    #expect(try await server.end() == .exited(0))
    let said = try lines(server, "ingest: stored")
    #expect(said.count == linesOfAKind + 1)
    let calls = said.map { $0.calls ?? 1 }.reduce(0, +)
    #expect(calls == flood)
    #expect(said.compactMap(\.lines).reduce(0, +) == 2 * flood)
  }
}
