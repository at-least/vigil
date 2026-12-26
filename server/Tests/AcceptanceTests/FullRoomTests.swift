import Foundation
import Synchronization
import Testing
import VigilHarness
import VigilServerWire
import VigilWire

@testable import AcceptanceFixtures

// server/SPEC.md 6.1 says what the server does while the room of the bodies is full

/// What one project's apps have of `bytesHeld` (`appBytesHeldOfAProject` in HTTP).
private let bytesHeldOfAProject = 2 * batchLimitBytes
/// The calls that fill the part of the apps' room that one project's apps have, each with the least that a body holds
/// (`leastBytesHeld` in HTTP), and a few more.
private let fillingAPart = bytesHeldOfAProject / (128 << 10) + 8
/// The most of them sent anew in a second: with those that a test sends itself they stay under `callsPerProjectPerSecond`, past
/// which a call of the project's is refused before its body is read.
private let mostSentAnew = 40

extension Server {
  /// Runs `body` while `count` calls with each of `keys` in turn fill the room, each of a batch at its limit of which one byte came.
  /// The server's clock, by which it counts the calls of a second, goes on with the seconds of the flood.
  fileprivate func whileTheRoomFills<T>(
    keys: [String], by flood: FloodOfBodies, count: Int, _ body: () async throws -> T
  ) async throws -> T {
    let clock = try clock
    return try await whileFlooded(
      "/v1/SendRecords", declaringBytes: batchLimitBytes, sending: Data(" ".utf8),
      headers: keys.map(bearer), by: flood, count: count, mostSentAnew: mostSentAnew * keys.count,
      eachSecond: { try clock.advance(seconds: 1) }, body)
  }
}

/// Waits until the journal says of a body that the room is full.
private func waitUntilTheRoomIsFull(_ server: Server) async throws {
  let isFull = try await becomesTrue {
    try bodyLines(server).contains { ["body: gave way", "body: no room"].contains($0.msg) }
  }
  try #require(isFull)
}

/// Sends a small batch and one at the limit with each of `keys`, each once, and answers those that were not stored.
private func notStoredAtOnce(_ server: Server, _ keys: [String]) async throws -> [String] {
  var wrong: [String] = []
  for key in keys {
    for body in [try makeBatch(start: true), try batchAtTheLimit()] {
      let status = try await statusOfALongBody(server, key: key, body)
      if status != 200 {
        wrong.append("\(body.count) bytes: \(status.map(String.init) ?? "closed")")
      }
    }
  }
  return wrong
}

/// The bodies of one project's apps take a part of the apps' room, and where that is full the slowest gives way to the one that
/// comes: that project's own batches are stored at once, and no other project's body ends for them.
@Test(arguments: FloodOfBodies.allCases)
func aBatchIsStoredAtOnceWhileItsProjectsPartOfTheRoomIsFull(flood: FloodOfBodies) async throws {
  try await withServer { server in
    let shop = try await createProject(server, "shop")
    let bank = try await createProject(server, "bank")
    try await server.whilePosting(
      "/v1/SendRecords", declaringBytes: 1_000, headers: bearer(bank), sending: Data("{".utf8)
    ) {
      try await server.whileTheRoomFills(keys: [shop], by: flood, count: fillingAPart) {
        try await waitUntilTheRoomIsFull(server)
        let wrong = try await notStoredAtOnce(server, [shop, shop, bank])
        let ends = wrong.isEmpty ? [] : try bodyLines(server).filter { $0.bytes > 1 << 20 }
        #expect(wrong.isEmpty, "\(wrong): \(ends)")
      }
      let ofOthers = try bodyLines(server).filter {
        $0.msg != "body: gave way" || $0.level != "notice" || $0.path != "/v1/SendRecords"
          || $0.share != "apps" || $0.project != "shop" || $0.isProjectAtItsPart != true
      }
      #expect(
        Set(ofOthers.map(\.msg)).isSubset(of: ["body: cut off", "body: too slow"]), "\(ofOthers)")
    }
  }
}

/// The bodies of two projects' apps fill the share, and each that ends is sent anew: a third project's batch is stored at once,
/// and so are a server's, an agent's call and `/health` answered.
@Test func aThirdProjectsBatchIsStoredWhileTwoProjectsBodiesFillTheShare() async throws {
  try await withServer { server in
    let keys = [try await createProject(server, "shop"), try await createProject(server, "bank")]
    let news = try await createProject(server, "news")
    let serverKey = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await server.whileTheRoomFills(keys: keys, by: .sentAnew, count: 2 * fillingAPart) {
      try await waitUntilTheRoomIsFull(server)
      let wrong = try await notStoredAtOnce(server, [news])
      #expect(wrong.isEmpty, "\(wrong)")
      let ofAServer = try await statusOfALongBody(
        server, "/" + VigilServerWire.API.SendServerRecords.path, key: serverKey,
        serversBatch(textOf: 4 << 20))
      #expect(ofAServer == 200)
      #expect(try await !mcpCall(server, token: agent, #"{"name":"status"}"#).isError)
      #expect(try await server.send(.get, "/health").status == 200)
    }
  }
}

/// What fills the room beside a steady upload.
private enum Beside: Sendable, CaseIterable {
  case silentBodies, tricklingBodies, bodiesSentAnew
  /// Gzipped batches of a few KB that are whole as they are sent. Four of them hold a project's part to the last byte: each its least and
  /// what it says that it inflates to.
  case wholeBodiesThatInflateToMuch

  /// Runs `body` while the calls go on, and ends once nothing of theirs holds room.
  func whileGoingOn(_ server: Server, key: String, _ body: () async throws -> Void) async throws {
    let flood: FloodOfBodies
    switch self {
    case .silentBodies: flood = .silent
    case .tricklingBodies: flood = .trickling
    case .bodiesSentAnew: flood = .sentAnew
    case .wholeBodiesThatInflateToMuch:
      let batch = try gzip(batch(ofBytes: bytesHeldOfAProject / 4 - 128 << 10))
      let clock = try server.clock
      let aSecondLater = { @Sendable in try clock.advance(seconds: 1) }
      try await server.whileFlooded(
        "/v1/SendRecords", declaringBytes: batch.count, sending: batch,
        headers: [bearer(key) + [(name: "Content-Encoding", value: "gzip")]], by: .sentAnew,
        count: 8, mostSentAnew: mostSentAnew, eachSecond: aSecondLater
      ) {
        // each that has its room keeps it so long
        try await whileTheWriterIsHeld(server, body)
      }
      return
    }
    try await server.whileTheRoomFills(keys: [key], by: flood, count: fillingAPart, body)
  }
}

/// A batch at the limit that comes evenly within `wholeBodyTime` (HTTP), and has gone on for a `paceSpan`, is not the one that
/// gives way, whichever calls fill the room beside it: it is stored. It brings some 43 KB in a span, and would have to bring less than
/// 4 KB (`headStart`) in one and the one before it to be of those that give way, or less than a trickling one, a seventh of its own:
/// so far may a slow machine hold it back.
@Test(arguments: Beside.allCases)
private func aSteadyUploadOutlastsTheCallsThatFillTheRoom(beside: Beside) async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let status = try await server.statusOfASteadyPost(
      "/v1/SendRecords", headers: bearer(key), body: batchAtTheLimit(),
      bytesASecond: batchLimitBytes / (10 * 60) + 1, alone: .seconds(6)
    ) {
      try await beside.whileGoingOn(server, key: key) {
        try await waitUntilTheRoomIsFull(server)
        // two spans, in which it asks for more room too; what is whole says at once whether it ends the upload
        if beside != .wholeBodiesThatInflateToMuch { try await pause(for: .seconds(11)) }
      }
    }
    #expect(status == 200)
  }
}

/// A body that is whole may be at a write, so none gives way: a batch that finds no room but theirs is answered 429, with when
/// to send it again, and each of theirs is stored once the writer is free.
@Test func wholeBodiesThatWaitForTheWriterGiveWayToNone() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    // each holds what it brought and what it inflates to, so beside three there is less than 1 MiB of the project's part
    let large = try gzip(batch(ofBytes: bytesHeldOfAProject / 16 * 5))
    let ofAMebibyte = String(repeating: " ", count: 1 << 20)
    let cutOff =
      "POST /v1/SendRecords HTTP/1.1\r\nHost: vigil\r\nAuthorization: Bearer \(key)\r\n"
      + "Content-Length: \(ofAMebibyte.utf8.count + 1)\r\n\r\n" + ofAMebibyte
    // refused for what it is where it has its room
    #expect(try await sendRecords(server, key: key, Data(ofAMebibyte.utf8)).status == 400)
    let statuses = Mutex<[Int?]>([])
    try await withThrowingTaskGroup(of: Void.self) { group in
      try await whileTheWriterIsHeld(server) {
        group.addTask {
          let answered = try await onThreadsOfItsOwn {
            try await server.statuses(
              ofPostsAtOnce: 3, "/v1/SendRecords",
              headers: [bearer(key) + [(name: "Content-Encoding", value: "gzip")]], body: large)
          }
          statuses.withLock { $0 = answered }
        }
        // one that is cut off gives way to those of the three that still ask, and finds no room once they have theirs
        let areAllWhole = try await becomesTrue(within: 100) {
          try server.cutOff(after: cutOff)
          return try bodyLines(server).contains { $0.msg == "body: no room" }
        }
        #expect(areAllWhole)
        // until the last of those that were cut off is gone, this one may be the slower of the two, and is answered 408
        var last: Response?
        let isRefused = try await becomesTrue(within: 100) {
          last = try await sendRecords(server, key: key, Data(ofAMebibyte.utf8))
          return last?.status != 408
        }
        #expect(isRefused)
        let answer = try #require(last)
        #expect(answer.status == 429)
        #expect(answer.header("Retry-After") == "1")
        let refusal = try errors(answer.body)
        #expect(refusal.map(\.code) == ["BUSY"])
        #expect(refusal.first?.detail.contains("of one project's apps") == true, "\(refusal)")
        #expect(answer.body.range(of: Data(#""retry_after_seconds":1"#.utf8)) != nil)
      }
      try await group.waitForAll()
    }
    let answered = statuses.withLock { $0 }
    #expect(answered == [200, 200, 200])
    let noRoom = try bodyLines(server).filter { $0.msg == "body: no room" }
    #expect(
      noRoom == [
        BodyLine(
          level: "notice", msg: "body: no room", path: "/v1/SendRecords", bytes: 128 << 10,
          share: "apps", project: "shop", isProjectAtItsPart: true, calls: 1)
      ])
  }
}
