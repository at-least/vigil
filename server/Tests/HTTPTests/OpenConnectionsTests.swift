import Blobs
import Domain
import Foundation
import HTTPTypes
import HummingbirdCore
import Logging
import NIOCore
import NIOEmbedded
import NIOHTTPTypes
import Store
import Testing
import VigilHarness

@testable import HTTP
@testable import Service

private let start = ContinuousClock.now

private func seen(_ number: Int, _ state: ConnectionState) -> SeenConnection {
  SeenConnection(number: number, requests: 1, state: state)
}

/// An answer that began `spans` before `start`, of which `lately` bytes were taken in all, the last `takenAgo` before `start`.
private func answering(spansAgo spans: Int, lately: Int, takenAgo: Duration) -> ConnectionState {
  var pace = Pace(began: start - paceSpan * spans)
  pace.count(lately, at: start - takenAgo)
  return .answering(takenAt: start - takenAgo, pace: pace)
}

private func numbers(_ count: Int, of seen: [SeenConnection]) -> [Int] {
  giveWay(count, of: seen, at: start).map(\.connection.number)
}

@Test func silentOnesGiveWayFirstThenAnswersThatNothingIsTakenOfThenTheSlowest() {
  let all = [
    seen(1, answering(spansAgo: 3, lately: 9_000, takenAgo: .milliseconds(10))),
    seen(2, answering(spansAgo: 3, lately: 100, takenAgo: .milliseconds(10))),
    seen(3, answering(spansAgo: 3, lately: 9_000, takenAgo: stillFor)),
    seen(4, answering(spansAgo: 3, lately: 9_000, takenAgo: stillFor * 2)),
    seen(5, .silent(since: start - stillFor)),
    seen(6, .silent(since: start - stillFor * 2)),
  ]
  #expect(numbers(9, of: all) == [6, 5, 4, 3, 2, 1])
  #expect(numbers(1, of: all) == [6])
}

@Test func anAnswerThatIsYoungOrAConnectionThatWasOpenedAMomentAgoGivesWayToNone() {
  let almost = stillFor - .milliseconds(1)
  let all = [
    SeenConnection(number: 1, requests: 0, state: .silent(since: start - almost)),
    seen(2, answering(spansAgo: 0, lately: 0, takenAgo: .zero)),
  ]
  #expect(numbers(9, of: all).isEmpty)
}

/// What the connection of `answers` does at `time`, nil where it may not give way.
private func state(_ answers: AnswersUnderWay, left: Int, at time: ContinuousClock.Instant)
  -> ConnectionState?
{
  var answers = answers
  return answers.seen(as: 1, left: left, at: time)?.state
}

@Test func aConnectionWhoseRequestIsReadOrAnsweredIsNotOfThoseThatMayGiveWay() {
  var answers = AnswersUnderWay(openedAt: start)
  #expect(state(answers, left: 0, at: start) == .silent(since: start))
  answers.requestCame()
  #expect(state(answers, left: 0, at: start) == nil)
  let began = start + .seconds(1)
  answers.answerBegan(at: began)
  // taken at once
  #expect(state(answers, left: 0, at: began) == .silent(since: began))
  answers.requestCame()
  #expect(state(answers, left: 0, at: began) == nil)
}

@Test func whatIsTakenOfAnAnswerIsItsPace() {
  var answers = AnswersUnderWay(openedAt: start)
  answers.requestCame()
  let began = start + .seconds(60)
  answers.answerBegan(at: began)
  answers.look(left: 1_000, at: began)
  #expect(
    state(answers, left: 1_000, at: began + .seconds(1))
      == .answering(takenAt: began, pace: Pace(began: began)))
  var pace = Pace(began: began)
  pace.count(700, at: began + .seconds(2))
  answers.look(left: 300, at: began + .seconds(2))
  #expect(
    state(answers, left: 300, at: began + .seconds(2))
      == .answering(takenAt: began + .seconds(2), pace: pace))
  #expect(
    state(answers, left: 0, at: began + .seconds(3)) == .silent(since: began + .seconds(3)))
}

/// What was left of an answer when it was last looked at says nothing of now: once its caller took the rest, a request that came
/// since is being read, and the connection is not of those that may give way.
@Test func aConnectionIsSeenByWhatIsLeftOfItsAnswerAtThatMoment() {
  var answers = AnswersUnderWay(openedAt: start)
  answers.requestCame()
  answers.answerBegan(at: start)
  for second in 0...2 { answers.look(left: 1_000, at: start + .seconds(second)) }
  // the rest is taken at 2.1 s, and nothing tells of it
  answers.requestCame()
  #expect(state(answers, left: 0, at: start + .seconds(2.5)) == nil)
}

/// Between the look and the close too: neither is one closed whose next request is being read, nor one that is silent for a moment.
@Test(arguments: [false, true])
func aConnectionIsClosedOnlyWhereItDoesStillWhatWasSeen(hasAnotherRequest: Bool) throws {
  var answers = AnswersUnderWay(openedAt: start)
  answers.requestCame()
  answers.answerBegan(at: start)
  answers.look(left: 1_000, at: start)
  // one that is sent before the answer before is taken
  if hasAnotherRequest { answers.requestCame() }
  let found = answers.seen(as: 1, left: 1_000, at: start + .seconds(2.05))
  let seen = try #require(found)
  let chosen = try #require(giveWay(1, of: [seen], at: start + .seconds(2.05)).first)
  let isTheSame = answers.doesStill(chosen, left: 1_000, at: start + .seconds(2.06))
  #expect(isTheSame)
  let isTheSameOnceTaken = answers.doesStill(chosen, left: 0, at: start + .seconds(2.1))
  #expect(!isTheSameOnceTaken)
}

/// One that is chosen as slow takes a little all the time, and no byte that it takes before its close spares it, nor an
/// answer that begins behind the one it takes: only that its caller took all that was left does. One that is chosen as nothing was
/// taken for `stillFor` is spared by a byte.
@Test func aSlowAnswerIsClosedThoughAByteOfItWasTakenSinceTheLook() throws {
  func chosen(at time: ContinuousClock.Instant) throws -> (AnswersUnderWay, GivesWay) {
    var answers = AnswersUnderWay(openedAt: start)
    answers.requestCame()
    answers.answerBegan(at: start)
    answers.look(left: 1_001, at: start)
    // sent before the answer before is taken
    answers.requestCame()
    answers.look(left: 1_000, at: start + paceSpan)
    let found = answers.seen(as: 1, left: 1_000, at: time)
    let seen = try #require(found)
    return (answers, try #require(giveWay(1, of: [seen], at: time).first))
  }
  func isClosed(
    _ found: (AnswersUnderWay, GivesWay), left: Int, hasAnotherRequest: Bool = false,
    leftAsTheNextBegan: Int? = nil
  ) -> Bool {
    var answers = found.0
    if hasAnotherRequest { answers.requestCame() }
    let time = start + paceSpan + stillFor + .milliseconds(1)
    if let leftAsTheNextBegan {
      answers.look(left: leftAsTheNextBegan, at: time)
      answers.answerBegan(at: time)
    }
    return answers.doesStill(found.1, left: left, at: time)
  }
  let slow = try chosen(at: start + paceSpan + .milliseconds(1))
  #expect(isClosed(slow, left: 1_000))
  #expect(isClosed(slow, left: 999))
  #expect(isClosed(slow, left: 999, hasAnotherRequest: true))
  #expect(!isClosed(slow, left: 0))
  #expect(isClosed(slow, left: 1_000, leftAsTheNextBegan: 1_000))
  #expect(!isClosed(slow, left: 1_000, leftAsTheNextBegan: 0))
  let untaken = try chosen(at: start + paceSpan + stillFor)
  #expect(isClosed(untaken, left: 1_000))
  #expect(!isClosed(untaken, left: 1_000, hasAnotherRequest: true))
  #expect(!isClosed(untaken, left: 999))
}

/// Callers that each ask for something every now and then are never silent for long.
@Test func thoseThatWereAnsweredAMomentAgoGiveWayLastTheLongestSilentFirst() {
  func seen(_ number: Int, _ requests: Int, _ state: ConnectionState) -> SeenConnection {
    SeenConnection(number: number, requests: requests, state: state)
  }
  let all = [
    seen(1, 3, .silent(since: start - .milliseconds(100))),
    seen(2, 1, .silent(since: start - .milliseconds(1_900))),
    // one that is open for a moment, and whose first request is on its way
    seen(3, 0, .silent(since: start - .milliseconds(1_900))),
    seen(4, 1, answering(spansAgo: 3, lately: 9_000, takenAgo: .milliseconds(10))),
  ]
  #expect(numbers(9, of: all) == [4, 2, 1])
  #expect(numbers(1, of: all) == [4])
}

/// However the connections come and go, and though none may give way: here is one, of the kept places' last, whose request is being
/// answered. A round that comes late is one less, so no machine is too slow for it.
@Test func theConnectionsAreLookedOverNoOftenerThanEveryRound() async throws {
  let connections = OpenConnections(most: placesKept, clock: { Timestamp(rawValue: 0) })
  let channel = NIOAsyncTestingChannel()
  await connections.holding(channel, from: anyAddress) {
    let began = ContinuousClock.now
    let keeping = Task { await connections.keepPlaces() }
    let goesOn = (try? await becomesTrue { await connections.rounds >= 10 }) ?? false
    #expect(goesOn)
    let rounds = await connections.rounds
    let most = (ContinuousClock.now - began) / roundEvery + 1
    #expect(Double(rounds) <= most)
    keeping.cancel()
    await keeping.value
  }
}

/// The round counts the kept places that are taken before it asks the connections what they do: here one of the two ends while the
/// loop of the other is held, so the place is free by the time that the other, the one chosen, answers.
@Test func noConnectionIsClosedForAPlaceThatAnotherFreedByItselfMeanwhile() async throws {
  let connections = OpenConnections(most: placesKept + 1, clock: { Timestamp(rawValue: 0) })
  let (untilItEnds, ending) = AsyncStream.makeStream(of: Void.self)
  let other = Task {
    await connections.holding(NIOAsyncTestingChannel(), from: anyAddress) {
      for await _ in untilItEnds {}
    }
  }
  let answered = try await NIOAsyncTestingChannel { channel in
    try channel.pipeline.syncOperations.addHandler(AnswerWatch())
  }
  try await answered.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1))
  try await answered.writeInbound(
    HTTPRequestPart.head(
      HTTPRequest(method: .get, scheme: "http", authority: "vigil", path: "/health")))
  try await answered.writeOutbound(HTTPResponsePart.head(HTTPResponse(status: .ok)))
  await connections.holding(answered, from: anyAddress) {
    let (untilHeld, held) = AsyncStream.makeStream(of: Void.self)
    let goesOn = DispatchSemaphore(value: 0)
    let holding = Task {
      try await answered.testingEventLoop.executeInContext {
        held.finish()
        goesOn.wait()
      }
    }
    for await _ in untilHeld {}
    let keeping = Task { await connections.keepPlaces() }
    // once it is seen from here that the round began, it waits for the loop that is held
    let hasBegun = (try? await becomesTrue { await connections.rounds == 1 }) ?? false
    #expect(hasBegun)
    ending.finish()
    await other.value
    // the round under way goes on to its end, and is the last
    keeping.cancel()
    goesOn.signal()
    await keeping.value
    _ = await holding.result
    #expect(answered.isActive)
  }
}

/// Hummingbird drops a connection that it is handed as the server ends, and NIO would end the process for it.
@Test func aConnectionThatNobodyTakesUpIsClosed() async throws {
  let channel = NIOAsyncTestingChannel()
  func accept() async throws {
    let accepted = try await channel.testingEventLoop.executeInContext {
      AcceptedConnection(try NIOAsyncChannel(wrappingChannelSynchronously: channel))
    }
    // NIO holds the writer itself until then
    try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1))
    #expect(accepted.channel.isActive)
  }
  try await accept()
  try await channel.closeFuture.get()
}

/// More than the buffers of a connection hold, on Linux and on macOS.
private let largeAnswer = ByteBuffer(repeating: 7, count: 16 << 20)
private let askForALargeOne = "GET /large HTTP/1.1\r\nHost: vigil\r\nConnection: close\r\n\r\n"
/// The most connections of the tests' own server.
private let most = 100

/// Runs `body` with the port of a server of at most `most` connections, that answers as vigil does, but for a route of a large
/// answer, and with the key of a project's app. One on which nothing comes is closed after `idleTimeout`: by itself that comes long after
/// a call that finds no place is taken for one that hangs.
private func withListener(
  idleTimeout: TimeAmount = .hours(1),
  _ body: @escaping @Sendable (Int, String) async throws -> Void
) async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let service = Service(store: try await Store(path: path), blobs: Blobs(root: folder))
    let clock = { @Sendable () -> Timestamp in Timestamp(rawValue: 1_765_400_000_000_000) }
    let (_, key) = try await service.createProject(slug: "shop", now: clock())
    let routes = Routes(
      service: service, version: "test", callerAddressHeader: nil, reportsStored: {}, clock: clock)
    let (ports, bound) = AsyncStream.makeStream(of: Int.self)
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        try await listen(
          host: "127.0.0.1", port: 0, most: most, idleTimeout: idleTimeout, clock: clock,
          answering: { request, connection in
            guard request.uri.path == "/large" else {
              return await routes.respond(to: request, on: connection)
            }
            return Response(status: .ok, body: ResponseBody(byteBuffer: largeAnswer))
          },
          listening: { channel in
            if let port = channel.localAddress?.port { bound.yield(port) }
          })
      }
      var iterator = ports.makeAsyncIterator()
      let port = try #require(await iterator.next())
      try await body(port, key)
      group.cancelAll()
    }
    try await service.close()
  }
}

private func statusOfABatch(toPort port: Int, key: String) throws -> Int {
  let batch = try jsonOf(aBatch(of: []))
  return try status(
    ofHead:
      "POST \(sendBatchPath) HTTP/1.1\r\nHost: vigil\r\nAuthorization: Bearer \(key)\r\n"
      + "Content-Length: \(batch.utf8.count)\r\n\r\n\(batch)", toPort: port)
}

private func statusOfHealth(toPort port: Int) throws -> Int {
  try status(ofHead: "GET /health HTTP/1.1\r\nHost: vigil\r\n\r\n", toPort: port)
}

/// As many more calls than there may be connections, of an answer that is not taken, or slowly: a batch is stored and
/// `/health` answered while none of them is.
@Test(arguments: [0, 200])
func aCallFindsAPlaceWhileAnswersAreNotTaken(bytesASecond: Int) async throws {
  try await withListener { port, key in
    try await whileAnswersAreUntaken(
      toPort: port, ask: askForALargeOne, count: most + 50, bytesASecond: bytesASecond
    ) {
      let stored = try statusOfABatch(toPort: port, key: key)
      #expect(stored == 200)
      let health = try statusOfHealth(toPort: port)
      #expect(health == 200)
    }
  }
}

/// As many more callers than there may be connections, each of which has an answer every second and so is never silent for
/// `stillFor`: a batch is stored and `/health` answered while they all go on.
@Test func aCallFindsAPlaceWhileConnectionsAskOften() async throws {
  try await withListener { port, key in
    try await whileConnectionsAsk(
      toPort: port, "GET /none HTTP/1.1\r\nHost: vigil\r\n\r\n", count: most + 50,
      every: .seconds(1)
    ) {
      let stored = try statusOfABatch(toPort: port, key: key)
      #expect(stored == 200)
      let health = try statusOfHealth(toPort: port)
      #expect(health == 200)
    }
  }
}

/// While places are free a caller that takes little goes on with its answer: it would have to stop for `idleTimeout` to lose it, and it
/// takes the rest after two spans.
@Test func aSlowCallerGetsItsWholeAnswerWhilePlacesAreFree() async throws {
  try await withListener { port, _ in
    let taken = try await bytesAnswered(
      to: askForALargeOne, onPort: port, bytesASecond: 200, slowly: paceSpan * 2 + .seconds(1))
    #expect(taken > largeAnswer.readableBytes, "\(taken)")
  }
}

/// A caller that is slower than that has what it took within the time and no more: Hummingbird counts a request as over once its answer is
/// written, so nothing comes on the connection by its count. The caller stays slow for ten times as long, so that a slow machine has closed
/// it by then too.
@Test func aCallerHasTheIdleTimeoutToTakeItsAnswerIn() async throws {
  let time = 1
  try await withListener(idleTimeout: .seconds(Int64(time))) { port, _ in
    let taken = try await bytesAnswered(
      to: askForALargeOne, onPort: port, bytesASecond: 200, slowly: .seconds(10 * time))
    #expect(taken < largeAnswer.readableBytes, "\(taken)")
  }
}

/// A caller that closes its connection while its call is answered is counted by its own address all the same: the call here goes on once
/// the connection is closed at the server and its channel has forgotten the address.
@Test func aCallerThatClosesItsConnectionMeanwhileIsKnownByItsAddress() async throws {
  let (ports, bound) = AsyncStream.makeStream(of: Int.self)
  let (untilHeard, heard) = AsyncStream.makeStream(of: Void.self)
  let (addresses, known) = AsyncStream.makeStream(of: SocketAddress.self)
  try await withThrowingTaskGroup(of: Void.self) { group in
    group.addTask {
      try await listen(
        host: "127.0.0.1", port: 0, most: most, idleTimeout: .hours(1),
        clock: { Timestamp(rawValue: 0) },
        answering: { _, connection in
          heard.finish()
          let isForgotten =
            (try? await becomesTrue { connection.channel.remoteAddress == nil }) ?? false
          #expect(isForgotten)
          known.yield(connection.from)
          known.finish()
          return Response(status: .ok)
        },
        listening: { channel in
          if let port = channel.localAddress?.port { bound.yield(port) }
        })
    }
    var iterator = ports.makeAsyncIterator()
    let port = try #require(await iterator.next())
    try await reset(ofHead: "GET /health HTTP/1.1\r\nHost: vigil\r\n\r\n", toPort: port) {
      for await _ in untilHeard {}
    }
    var found = addresses.makeAsyncIterator()
    let address = await found.next()
    #expect(address?.ipAddress == "127.0.0.1")
    group.cancelAll()
  }
}

/// Where a connection comes from is read as it is accepted: a call whose head comes once the channel has forgotten it is counted by it. A
/// connection that was reset before it was accepted has none, and what its caller sent may still be read: no call on it is answered.
@Test(arguments: ["198.51.100.9", nil])
func aConnectionIsKnownByTheAddressThatItHadAsItWasAccepted(address: String?) async throws {
  let connections = OpenConnections(most: most, clock: { Timestamp(rawValue: 0) })
  let (calls, answered) = AsyncStream.makeStream(of: String?.self)
  let watched = WatchedHTTP1(
    http: HTTP1Channel(responder: { _, writer, channel in
      answered.yield(await connections.callers(channel).from.ipAddress)
      try await writer.writeResponse(HTTPResponse(status: .ok))
    }), connections: connections)
  let channel = NIOAsyncTestingChannel()
  let logger = Logger(label: "test")
  try await channel.connect(to: anyAddress)
  channel.remoteAddress = try address.map { try SocketAddress(ipAddress: $0, port: 50_000) }
  let accepted = try await channel.eventLoop.flatSubmit {
    watched.setup(channel: channel, logger: logger)
  }.get()
  channel.remoteAddress = nil
  let serving = Task { await watched.handle(value: accepted, logger: logger) }
  try await channel.writeInbound(
    ByteBuffer(string: "GET /health HTTP/1.1\r\nHost: vigil\r\nConnection: close\r\n\r\n"))
  await serving.value
  answered.finish()
  let from = await calls.reduce(into: [String?]()) { $0.append($1) }
  #expect(from == (address.map { [$0] } ?? []))
}
