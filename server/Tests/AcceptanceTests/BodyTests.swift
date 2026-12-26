import Foundation
import Testing
import VigilHarness
import VigilServerWire
import VigilWire

@testable import AcceptanceFixtures

// server/SPEC.md 6.1 says what bounds the bodies of requests, and RUNBOOK.md what each line says.

/// The most bytes of the bodies of one kind of key held at once (`appBytesHeld` and `keyedBytesHeld` in HTTP).
let bytesHeld = 16 << 20

func bearer(_ secret: String) -> [(name: String, value: String)] {
  [(name: "Authorization", value: "Bearer \(secret)")]
}

struct BodyLine: Decodable, Equatable {
  var level: String
  var msg: String
  var path: String
  var bytes: Int
  var share: String?
  var project: String?
  var isProjectAtItsPart: Bool?
  var calls: Int

  enum CodingKeys: String, CodingKey {
    case level, msg, path, bytes, share, project, calls
    case isProjectAtItsPart = "project_at_its_part"
  }
}

func bodyLines(_ server: Server) throws -> [BodyLine] {
  try server.journal().filter { $0.contains(#""msg":"body: "#) }
    .map { try JSONDecoder().decode(BodyLine.self, from: Data($0.utf8)) }
}

func batchAtTheLimit() throws -> Data {
  try batch(ofBytes: batchLimitBytes)
}

/// A batch of one long text, `bytes` in all.
func batch(ofBytes bytes: Int) throws -> Data {
  let empty = try makeBatch(logs: [log(runStartMilliseconds, .info, "")]).count
  return try makeBatch(logs: [
    log(runStartMilliseconds, .info, String(repeating: "a", count: bytes - empty))
  ])
}

/// Sends `body`, one past 4 MiB, and answers its status. The client that `send` uses hands such a one on from a job of the tasks'
/// pool, for which it could wait longer than the server gives a body that brings nothing.
func statusOfALongBody(
  _ server: Server, _ path: String = "/v1/SendRecords", key: String, _ body: Data
) async throws -> Int? {
  try await server.statuses(ofPostsAtOnce: 1, path, headers: [bearer(key)], body: body)[0]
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

/// An SDK drops a batch that is answered 400, and sends one answered 408 again: a slow network, or one that broke, loses none.
/// The time of a body is real here, one `bodyStretch` in HTTP.
@Test func aBodyThatComesTooSlowlyOrIsCutOffIsAnsweredToBeSentAgain() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let head = "POST /v1/SendRecords HTTP/1.1\r\nHost: vigil\r\nAuthorization: Bearer \(key)\r\n"
    for (rest, msg) in [
      ("Transfer-Encoding: chunked\r\n\r\n9\r\n{12345678\r\nno chunk\r\n", "body: cut off"),
      ("Content-Length: 1000\r\n\r\n{12345678", "body: too slow"),
    ] {
      let status = try await onThreadsOfItsOwn { try server.status(ofHead: head + rest) }
      #expect(status == 408, "\(msg)")
      #expect(
        try bodyLines(server).last
          == BodyLine(level: "notice", msg: msg, path: "/v1/SendRecords", bytes: 9, calls: 1))
    }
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

/// The bodies of `/v1/batches`, which asks for no key, have a share of their own, however many come: an app's batch, a
/// server's and an agent's call have their room, and one past that share is read to its end, as another gives way to it.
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
      try await waitForJournal(server, #""msg":"body: gave way""#)
      let refused = try await server.send(.post, "/v1/batches", body: Data("{}".utf8))
      #expect(refused.status == 400)
      let others = try bodyLines(server).filter {
        $0.msg != "body: gave way" || $0.path != "/v1/batches" || $0.share != "old_format"
          || $0.isProjectAtItsPart != false || $0.project != nil
      }
      #expect(others.isEmpty, "\(others)")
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

/// More connections than there may be (`maxConnections` in HTTP) that ask for nothing, or read no answer: those that are silent
/// longest give way, as the journal says, and a batch is stored and `/health` answered.
@Test(arguments: ["", "GET /health HTTP/1.1\r\nHost: vigil\r\n\r\n"])
func aCallFindsAPlaceWhileSilentConnectionsHoldThemAll(asking: String) async throws {
  try await withServer { server in
    let most = 768
    let key = try await createProject(server, "shop")
    let batch = try makeBatch(start: true)
    try await server.withSilentConnections(most + 100, sending: asking) {
      let stored = try await statusOfALongBody(server, key: key, batch)
      #expect(stored == 200)
      let health = try server.status(ofHead: "GET /health HTTP/1.1\r\nHost: vigil\r\n\r\n")
      #expect(health == 200)
    }
    let lines = try server.journal()
    let full = lines.filter { $0.contains(#""msg":"serve: connections full""#) }
    // the server's clock stands still, and each has a line a second
    #expect(full.count == 1, "\(full)")
    #expect(full.first?.contains(#""connections":768"#) == true, "\(full)")
    let gaveWay = lines.filter { $0.contains(#""msg":"serve: connection gave way""#) }
    #expect(gaveWay.count == 1, "\(gaveWay)")
    #expect(gaveWay.first?.contains(#""was":"silent""#) == true, "\(gaveWay)")
    #expect(gaveWay.first?.contains(#""level":"notice""#) == true, "\(gaveWay)")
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
  /// are to be sent again, as they gave way or found no room, and the memory is the room's, not theirs. It may be twice what the room's bytes take, as the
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
      // one that gave way while its client still wrote may have its answer lost with the connection
      let (stored, sentAgain) = (
        statuses.count { $0 == 200 }, statuses.count { [429, 408, nil].contains($0) }
      )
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
