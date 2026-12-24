import Foundation
import Testing
import VigilHarness
import VigilServerWire
import VigilWire

// server/SPEC.md 5.1 says what bounds the bodies of requests, and RUNBOOK.md what each line says.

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
  var calls: Int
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
    let said = try bodyLines(server)
    let wanted = paths.map { path, _ in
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

/// Bodies that are declared and do not come take the apps' room: one more is answered 429 before it is read, with when to
/// send it again, and a server's batch, an agent's call and `/health` are answered as ever. Once they are gone the same
/// batch is stored.
@Test func aBodyPastItsShareOfTheRoomIsSentAgainLaterAndTheOtherShareIsWhole() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let serverKey = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let batch = try batchAtTheLimit()
    let fits = bytesHeld / batchLimitBytes
    try await server.whilePosting(
      "/v1/SendRecords", declaringBytes: batchLimitBytes, headers: bearer(key), count: fits + 1
    ) {
      // one of them had no room, so the others hold it
      try await waitForJournal(server, #""msg":"body: no room""#)
      #expect(
        try bodyLines(server) == [
          BodyLine(
            level: "notice", msg: "body: no room", path: "/v1/SendRecords", bytes: batchLimitBytes,
            share: "apps", calls: 1)
        ])
      let refused = try await sendRecords(server, key: key, batch)
      #expect(refused.status == 429)
      #expect(refused.header("Retry-After") == "1")
      #expect(try errors(refused.body).map(\.code) == ["BUSY"])
      #expect(refused.body.range(of: Data(#""retry_after_seconds":1"#.utf8)) != nil)
      // a gzipped one takes room for what it inflates to
      #expect(try await sendRecords(server, key: key, batch, gzipped: true).status == 429)
      // one that says no length takes room for the most it may bring, and one whose length no number holds none at all
      let post = "POST /v1/SendRecords HTTP/1.1\r\nHost: vigil\r\nAuthorization: Bearer \(key)\r\n"
      let inChunks = try server.status(
        ofHead: post + "Transfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n")
      #expect(inChunks == 429)
      let past = try server.status(ofHead: post + "Content-Length: 9223372036854775808\r\n\r\n")
      #expect(past == 400)
      // what is left of the room is still given
      #expect(try await sendRecords(server, key: key, makeBatch(start: true)).status == 200)

      typealias Wire = VigilServerWire.API
      let ofAServer = try await server.send(
        .post, "/" + Wire.SendServerRecords.path, headers: bearer(serverKey),
        body: try VigilServerWire.OneRPCWire.encoder.encode(
          Wire.SendServerRecords.Input(
            batchID: UUID().uuidString.lowercased(),
            process: Wire.ServerProcess(
              service: "shop-api", version: "1", environment: .production,
              instance: UUID().uuidString.lowercased(), host: "web-1"),
            records: [
              .line(
                Wire.LooseLine(
                  line: Wire.ServerLine(
                    at: at(runStartMilliseconds), severity: .info,
                    message: String(repeating: "a", count: 4 << 20), attributes: []),
                  errorSite: nil, sampledAt: 1, before: []))
            ])))
      #expect(ofAServer.status == 200, "\(String(decoding: ofAServer.body, as: UTF8.self))")
      #expect(try await !mcpCall(server, token: agent, #"{"name":"status"}"#).isError)
      #expect(try await server.send(.get, "/health").status == 200)
      // one line a second, and the clock stands still
      #expect(try bodyLines(server).count == 1)
    }
    let isStored = try await becomesTrue {
      try await sendRecords(server, key: key, batch).status == 200
    }
    #expect(isStored)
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
        let clock = ContinuousClock()
        let asked = clock.now
        try server.askToStop()
        #expect(try await server.end() == .exited(0))
        // under two stretches, which it would take were the stop no matter to the body
        #expect(clock.now - asked < .seconds(25))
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

  /// What the most bytes held at once take in memory, of bodies that are one long text: 3 for each byte, by the bound's own
  /// words (`appBytesHeld` in HTTP), and as much again for what the allocator keeps of those before.
  private let mostOfAShare = 2 * 3 * bytesHeld

  /// Many more batches at once than there is room for, each at the limit: most are to be sent again, and the memory is the
  /// room's, not theirs: as they are sent alone they are past `mostOfAShare`.
  @Test(arguments: [false, true])
  func theMemoryOfAFloodOfBatchesIsItsShares(gzipped: Bool) async throws {
    try await withServer { server in
      let key = try await createProject(server, "shop")
      let batch = try batchAtTheLimit()
      let sent = gzipped ? try gzip(batch) : batch
      #expect(try await sendRecords(server, key: key, makeBatch(start: true)).status == 200)
      let before = try server.peakMemory()
      let statuses = try server.statuses(
        ofPostsAtOnce: 60, "/v1/SendRecords",
        headers: bearer(key) + (gzipped ? [(name: "Content-Encoding", value: "gzip")] : []),
        body: sent)
      let peak = try server.peakMemory()
      let (stored, sentAgain) = (statuses.count { $0 == 200 }, statuses.count { $0 == 429 })
      #expect(stored + sentAgain == statuses.count, "\(statuses)")
      #expect(stored > 0)
      #expect(sentAgain > stored, "\(statuses)")
      #expect(peak - before < mostOfAShare, "\(before) then \(peak)")
    }
  }

  /// Bodies that are dropped take none, however many come and however near their end each is.
  @Test func theMemoryOfBodiesThatAreDroppedIsNotTheirs() async throws {
    try await withServer { server in
      #expect(try await server.send(.get, "/health").status == 200)
      let before = try server.peakMemory()
      let peak = try await server.whilePosting(
        "/v1/batches", declaringBytes: batchLimitBytes, headers: [],
        sending: Data(repeating: 7, count: batchLimitBytes - 1), count: 60
      ) { try server.peakMemory() }
      // each takes the least of its share, and not the 300 MiB sent
      #expect(peak - before < mostOfAShare, "\(before) then \(peak)")
    }
  }
#endif
