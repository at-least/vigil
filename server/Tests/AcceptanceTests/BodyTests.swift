import Foundation
import Testing
import VigilHarness
import VigilServerWire
import VigilWire

@testable import AcceptanceFixtures

// server/SPEC.md 6.1 says what bounds the bodies of requests, and RUNBOOK.md what each line says.

/// The most bytes of the bodies of one kind of key held at once (`appBytesHeld` and `keyedBytesHeld` in HTTP).
private let bytesHeld = 32 << 20

private func bearer(_ secret: String) -> [(name: String, value: String)] {
  [(name: "Authorization", value: "Bearer \(secret)")]
}

private struct BodyLine: Decodable, Equatable {
  var level: String
  var msg: String
  var path: String
  var bytes: Int
  var share: String?
  var project: String?
  var isProjectAtItsHalf: Bool?
  var calls: Int

  enum CodingKeys: String, CodingKey {
    case level, msg, path, bytes, share, project, calls
    case isProjectAtItsHalf = "project_at_its_half"
  }
}

private func bodyLines(_ server: Server) throws -> [BodyLine] {
  try server.journal().filter { $0.contains(#""msg":"body: "#) }
    .map { try JSONDecoder().decode(BodyLine.self, from: Data($0.utf8)) }
}

/// A batch of one long text, `batchLimitBytes` in all.
private func batchAtTheLimit() throws -> Data {
  let empty = try makeBatch(logs: [log(runStartMilliseconds, .info, "")]).count
  return try makeBatch(logs: [
    log(runStartMilliseconds, .info, String(repeating: "a", count: batchLimitBytes - empty))
  ])
}

/// Sends `body`, one past 4 MiB, and answers its status. The client that `send` uses hands such a one on from a job of the tasks'
/// pool, for which it could wait longer than the server gives a body that brings nothing.
private func statusOfALongBody(
  _ server: Server, _ path: String = "/v1/SendRecords", key: String, _ body: Data
) async throws -> Int? {
  try await server.statuses(ofPostsAtOnce: 1, path, headers: [bearer(key)], body: body).first
}

/// A caller that goes away in the midst of its body is no failure of the server's, whichever route it was sent to: the
/// journal says it as a notice, with the route and how much of it came.
@Test func aBodyThatIsCutOffIsANoticeAndNoFailure() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let paths = [
      ("/v1/SendRecords", key), ("/mcp", agent), ("/api/v1/findings/note", agent),
      ("/api/v1/symbols?project=shop", ci),
      ("/api/v1/releases?project=shop&service=shop-api&version=1", ci),
    ]
    for (index, (path, secret)) in paths.enumerated() {
      try await server.whilePosting(
        path, declaringBytes: 1_000, headers: bearer(secret), sending: Data("{12345678".utf8)
      ) {}
      try await waitForJournal(server, #""msg":"body: cut off""#, count: index + 1)
      // one line a second
      try server.clock.advance(seconds: 1)
    }
    // one that declares no length is cut off as well, and is none that ended
    try server.cutOff(
      after: "POST /v1/SendRecords HTTP/1.1\r\nHost: vigil\r\nAuthorization: Bearer \(key)\r\n"
        + "Transfer-Encoding: chunked\r\n\r\n9\r\n{12345678\r\n")
    try await waitForJournal(server, #""msg":"body: cut off""#, count: paths.count + 1)
    let said = try bodyLines(server)
    let wanted = (paths.map(\.0) + ["/v1/SendRecords"]).map { path in
      BodyLine(
        level: "notice", msg: "body: cut off", path: String(path.prefix { $0 != "?" }), bytes: 9,
        calls: 1)
    }
    #expect(said == wanted)
    let others = try server.journal().filter {
      $0.contains(#""msg":"api: "#) || $0.contains(#""level":"error""#)
    }
    #expect(others.isEmpty, "\(others)")
  }
}

/// A server's batch with one text of `bytes`.
func serversBatch(textOf bytes: Int, isAnError: Bool = false) throws -> Data {
  typealias Wire = VigilServerWire.API
  let site = Wire.ServerSite(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41)
  return try VigilServerWire.OneRPCWire.json(
    of: Wire.SendServerRecords.Input(
      batchID: UUID().uuidString.lowercased(),
      process: Wire.ServerProcess(
        service: "shop-api", version: "1", environment: .production,
        instance: UUID().uuidString.lowercased(), host: "web-1"),
      records: [
        .line(
          Wire.LooseLine(
            line: Wire.ServerLine(
              at: at(runStartMilliseconds), severity: isAnError ? .error : .info,
              message: String(repeating: "a", count: bytes), attributes: []),
            errorSite: isAnError ? site : nil, sampledAt: 1, before: []))
      ]), nameOfTheWhole: "the batch")
}

/// A body holds the room of what it brought: more of them than would fill the apps' share by the length they declare leave
/// room for the batches of their own project's apps and of another's.
@Test func slowBodiesOfTheGreatestDeclaredLengthLeaveABatchItsRoom() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let another = try await createProject(server, "bank")
    let large = try batchAtTheLimit()
    try await server.whilePosting(
      "/v1/SendRecords", declaringBytes: batchLimitBytes, headers: bearer(key),
      sending: Data("{".utf8), count: 2 * bytesHeld / batchLimitBytes
    ) {
      let ofAnother = try await statusOfALongBody(server, key: another, large)
      #expect(ofAnother == 200)
      let ofItsOwn = try await statusOfALongBody(server, key: key, large)
      #expect(ofItsOwn == 200)
    }
    // and none of them was refused for want of room, whatever ended it: a machine too slow to store both batches within
    // `bodyStretch` has them ended as too slow
    let said = Set(try bodyLines(server).map(\.msg))
    #expect(!said.contains("body: no room"), "\(said)")
  }
}

/// What the tests of a full share send: each body that comes slowly holds the least of a body, and one more than fits is
/// sent, so the line of the one refused says that the others hold theirs. Each is fed until it has brought all that it holds, as it
/// would take more room past that: it holds it for six of `bodyStretch` in HTTP, 90 s, which the calls between have beside it.
private struct SlowApps {
  let server: Server
  static let least = 128 << 10
  static let ofAProject = bytesHeld / 2 / least

  func sending<T>(_ key: String, _ count: Int, _ body: () async throws -> T) async throws -> T {
    try await server.whilePosting(
      "/v1/SendRecords", declaringBytes: batchLimitBytes, headers: bearer(key),
      sending: Data(repeating: UInt8(ascii: " "), count: 16 << 10), fedUpTo: Self.least,
      count: count, body)
  }

  /// The lines that say there was no room, once there are `count`, the clock then a second on, so the next refusal has its
  /// own.
  func noRoom(_ count: Int) async throws -> [BodyLine] {
    try await waitForJournal(server, #""msg":"body: no room""#, count: count)
    try server.clock.advance(seconds: 1)
    return try bodyLines(server).filter { $0.msg == "body: no room" }
  }

  func line(_ project: String, isProjectAtItsHalf: Bool) -> BodyLine {
    BodyLine(
      level: "notice", msg: "body: no room", path: "/v1/SendRecords", bytes: Self.least,
      share: "apps", project: project, isProjectAtItsHalf: isProjectAtItsHalf, calls: 1)
  }
}

/// The bodies of one project's apps take half of the apps' room at the most: one more is answered 429, with when to send it
/// again, and another project's is stored. Once they are gone its own is.
@Test func theAppsOfOneProjectFillTheirHalfOfTheRoomAndNoMore() async throws {
  try await withServer { server in
    let slow = SlowApps(server: server)
    let shop = try await createProject(server, "shop")
    let bank = try await createProject(server, "bank")
    let (small, large) = (try makeBatch(start: true), try batchAtTheLimit())
    try await slow.sending(shop, SlowApps.ofAProject + 1) {
      #expect(try await slow.noRoom(1) == [slow.line("shop", isProjectAtItsHalf: true)])
      let refused = try await sendRecords(server, key: shop, small)
      #expect(refused.status == 429)
      #expect(refused.header("Retry-After") == "1")
      let refusal = try errors(refused.body)
      #expect(refusal.map(\.code) == ["BUSY"])
      #expect(refusal.first?.detail.contains("of one project's apps") == true, "\(refusal)")
      #expect(refused.body.range(of: Data(#""retry_after_seconds":1"#.utf8)) != nil)
      #expect(try await statusOfALongBody(server, key: bank, large) == 200)
    }
    let isStored = try await becomesTrue {
      try await statusOfALongBody(server, key: shop, large) == 200
    }
    #expect(isStored)
  }
}

/// The bodies of two projects' apps take all of the apps' room: a third's has none, while a server's batch, an agent's call
/// and `/health` are answered as ever.
@Test func theAppsOfTwoProjectsFillTheirShareAlone() async throws {
  try await withServer { server in
    let slow = SlowApps(server: server)
    let shop = try await createProject(server, "shop")
    let bank = try await createProject(server, "bank")
    let news = try await createProject(server, "news")
    let serverKey = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let (small, ofAServer) = (try makeBatch(start: true), try serversBatch(textOf: 4 << 20))
    try await slow.sending(shop, SlowApps.ofAProject + 1) {
      _ = try await slow.noRoom(1)
      try await slow.sending(bank, SlowApps.ofAProject + 1) {
        // the share is full, and not bank's half alone
        #expect(try await slow.noRoom(2).last == slow.line("bank", isProjectAtItsHalf: false))
        let ofAThird = try await sendRecords(server, key: news, small)
        #expect(ofAThird.status == 429)
        let detail = try errors(ofAThird.body).first?.detail ?? ""
        #expect(!detail.contains("of one project's apps"), "\(detail)")
        #expect(try await slow.noRoom(3).last == slow.line("news", isProjectAtItsHalf: false))
        // one whose length no number holds is past the limit, and asks for none
        let past = try server.status(
          ofHead:
            "POST /v1/SendRecords HTTP/1.1\r\nHost: vigil\r\nAuthorization: Bearer \(news)\r\n"
            + "Content-Length: 9223372036854775808\r\n\r\n")
        #expect(past == 400)
        let stored = try await statusOfALongBody(
          server, "/" + VigilServerWire.API.SendServerRecords.path, key: serverKey, ofAServer)
        #expect(stored == 200)
        #expect(try await !mcpCall(server, token: agent, #"{"name":"status"}"#).isError)
        #expect(try await server.send(.get, "/health").status == 200)
      }
    }
  }
}

/// A batch that has room for its beginning alone ends in its midst as it comes, and gzipped it asks for what it inflates to
/// at once.
@Test func aBatchThatFindsNoRoomInItsMidstIsSentAgainLater() async throws {
  try await withServer { server in
    let slow = SlowApps(server: server)
    let shop = try await createProject(server, "shop")
    let (small, large) = (try makeBatch(start: true), try batchAtTheLimit())
    // those that stay leave less than a batch at the limit takes, and more than a small one does
    let staying = SlowApps.ofAProject - batchLimitBytes / SlowApps.least + 2
    try await slow.sending(shop, staying) {
      try await slow.sending(shop, SlowApps.ofAProject - staying + 1) {
        _ = try await slow.noRoom(1)
      }
      let isRoomGivenBack = try await becomesTrue {
        try await sendRecords(server, key: shop, small).status == 200
      }
      #expect(isRoomGivenBack)
      try server.clock.advance(seconds: 1)
      let before = try bodyLines(server).count { $0.msg == "body: no room" }
      #expect(try await sendRecords(server, key: shop, large, gzipped: true).status == 429)
      let gzipped = try await slow.noRoom(before + 1).last
      #expect(gzipped?.bytes == batchLimitBytes)
      #expect(gzipped?.isProjectAtItsHalf == true)
      #expect(try await statusOfALongBody(server, key: shop, large) == 429)
      #expect(
        try await slow.noRoom(before + 2).last == slow.line("shop", isProjectAtItsHalf: true))
    }
  }
}

/// The bodies of `/v1/batches`, which asks for no key, have a share of their own, however many come: an app's batch, a
/// server's and an agent's call have their room, and one past that share is answered as each of them is, unread.
@Test func bodiesOfTheOldFormatInAnyNumberLeaveTheOthersTheirRoom() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let serverKey = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let large = try batchAtTheLimit()
    try await server.whilePosting(
      "/v1/batches", declaringBytes: batchLimitBytes, headers: [], sending: Data("{".utf8),
      fedUpTo: batchLimitBytes - 1, count: 300
    ) {
      try await waitForJournal(server, #""msg":"body: no room""#)
      #expect(
        try bodyLines(server) == [
          BodyLine(
            level: "notice", msg: "body: no room", path: "/v1/batches", bytes: 128 << 10,
            share: "old_format", isProjectAtItsHalf: false, calls: 1)
        ])
      let refused = try await server.send(.post, "/v1/batches", body: Data("{}".utf8))
      #expect(refused.status == 400)
      #expect(try await statusOfALongBody(server, key: key, large) == 200)
      let ofAServer = try await server.send(
        .post, "/" + VigilServerWire.API.SendServerRecords.path, headers: bearer(serverKey),
        body: serversBatch(textOf: 100))
      #expect(ofAServer.status == 200)
      #expect(try await !mcpCall(server, token: agent, #"{"name":"status"}"#).isError)
    }
  }
}

/// The time of a body is real here, `bodyStretch` in HTTP, one of which a body has once the server is told to stop, though
/// it brought enough for the stretch before: a stop ends well within `TimeoutStopSec` of deploy/vigil.service. A body of a request that
/// was refused before it was read, which the server still reads to its end, holds the stop no longer.
@Test func aStopEndsThoughBodiesStall() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    try await server.whilePosting(
      "/v1/SendRecords", declaringBytes: 100_000, headers: bearer(key),
      sending: Data(repeating: 7, count: 20_000)
    ) {
      try await server.whilePosting(
        "/v1/SendRecords", declaringBytes: 1_000, headers: bearer("no key"),
        sending: Data("{".utf8)
      ) {
        try await waitForJournal(server, #""status":401"#)
        let asked = ContinuousClock.now
        try server.askToStop()
        #expect(try await server.end() == .exited(0))
        // under two stretches, which it would take were the stop no matter to the body, and 10 s past the one it takes
        #expect(try #require(server.endedAt) - asked < .seconds(25))
      }
    }
    #expect(
      try bodyLines(server) == [
        BodyLine(
          level: "notice", msg: "body: too slow", path: "/v1/SendRecords", bytes: 20_000, calls: 1)
      ])
  }
}

/// `maxConnections` in HTTP: past it a caller waits, `/health` too, and is answered once one of the others is gone.
@Test func aConnectionPastTheMostWaitsForAnother() async throws {
  try await withServer { server in
    let most = 768
    let clock = ContinuousClock()
    let (asking, closing) = try await server.withSilentConnections(most) {
      try await waitForJournal(server, #""msg":"serve: connections full""#)
      let asking = Task { (try await server.send(.get, "/health").status, at: clock.now) }
      // time for an answer that would come at once were there a connection left
      try await Task.sleep(for: .milliseconds(500))
      return (asking, clock.now)
    }
    let answer = try await asking.value
    #expect(answer.0 == 200)
    #expect(answer.at > closing)
    let said = try server.journal().filter { $0.contains(#""msg":"serve: connections full""#) }
    #expect(said.count == 1, "\(said)")
    #expect(said.first?.contains(#""connections":768"#) == true, "\(said)")
  }
}

#if os(Linux)
  // macOS tells no one the peak of a process that still runs, and what is bounded is the same code there

  /// A body at an app's limit, and what each byte of it takes in memory until its answer is made, by the words of the bound's
  /// own comment (`appBytesHeld` in HTTP).
  enum Flood: String, CaseIterable {
    case oneText, oneTextGzipped, smallestRecords

    var memoryOfAByte: Int {
      switch self {
      case .oneText, .oneTextGzipped: 3
      case .smallestRecords: 11
      }
    }

    func body() throws -> Data {
      switch self {
      case .oneText: return try batchAtTheLimit()
      case .oneTextGzipped: return try gzip(batchAtTheLimit())
      case .smallestRecords:
        let line = log(runStartMilliseconds, .info, "m")
        let empty = try makeBatch(logs: [line]).count
        let one = try makeBatch(logs: [line, line]).count - empty
        return try makeBatch(
          logs: Array(repeating: line, count: (batchLimitBytes - empty) / one))
      }
    }
  }

  /// Many more bodies at once than there is room for, each at the limit, of two projects, which fill the apps' share: most
  /// are to be sent again, and the memory is the room's, not theirs. It may be twice what the room's bytes take, as the
  /// allocator keeps some of those before, and all that are sent would take more.
  @Test(arguments: Flood.allCases)
  func theMemoryOfAFloodOfBatchesIsItsShares(flood: Flood) async throws {
    let most = 2 * flood.memoryOfAByte * bytesHeld
    let count = 80
    try await withServer { server in
      let keys = [
        try await createProject(server, "shop"), try await createProject(server, "bank"),
      ]
      let body = try flood.body()
      for key in keys {
        #expect(try await sendRecords(server, key: key, makeBatch(start: true)).status == 200)
      }
      let before = try server.peakMemory()
      let isGzipped = flood == .oneTextGzipped
      let statuses = try await server.statuses(
        ofPostsAtOnce: count, "/v1/SendRecords",
        headers: keys.map {
          bearer($0) + (isGzipped ? [(name: "Content-Encoding", value: "gzip")] : [])
        },
        body: body)
      let peak = try server.peakMemory()
      let (stored, sentAgain) = (statuses.count { $0 == 200 }, statuses.count { $0 == 429 })
      #expect(stored + sentAgain == statuses.count, "\(statuses)")
      #expect(stored > 0)
      #expect(sentAgain > 0, "\(statuses)")
      #expect(peak - before < most, "\(before) then \(peak)")
    }
  }

  /// Bodies that are dropped take none, however near their end each is: half as many as are read at once, so one more always
  /// has its room, each read but for its last byte, as the journal says once they were cut off.
  @Test func theMemoryOfBodiesThatAreDroppedIsNotTheirs() async throws {
    try await withServer { server in
      #expect(try await server.send(.get, "/health").status == 200)
      let before = try server.peakMemory()
      let sent = batchLimitBytes - 1
      func cutOff(_ count: Int) async throws {
        try await server.whilePosting(
          "/v1/batches", declaringBytes: batchLimitBytes, headers: [],
          sending: Data(repeating: 7, count: sent), count: count
        ) {}
      }
      let atOnce = 16
      try await cutOff(atOnce)
      var count = atOnce
      // a line stands for those since the one before, so one more a second later says the rest
      let areAllSaid = try await becomesTrue {
        if try bodyLines(server).map(\.calls).reduce(0, +) == count { return true }
        try server.clock.advance(seconds: 1)
        try await cutOff(1)
        count += 1
        return false
      }
      let said = try bodyLines(server)
      #expect(areAllSaid, "\(count) were cut off: \(said)")
      let others = said.filter { $0.msg != "body: cut off" || $0.bytes != sent }
      #expect(others.isEmpty, "\(others)")
      let peak = try server.peakMemory()
      // less than half of what they brought, which is 5 MiB each
      #expect(peak - before < atOnce * sent / 2, "\(before) then \(peak)")
    }
  }
#endif
