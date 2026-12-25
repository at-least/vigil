import Blobs
import Domain
import Foundation
import HTTPTypes
import HummingbirdCore
import NIOCore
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
  giveWay(count, of: seen, at: start).map(\.number)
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

@Test func whatIsYoungOrWasSilentForAMomentGivesWayToNone() {
  let almost = stillFor - .milliseconds(1)
  let all = [
    seen(1, .silent(since: start - almost)),
    seen(2, answering(spansAgo: 0, lately: 0, takenAgo: .zero)),
  ]
  #expect(numbers(9, of: all).isEmpty)
}

@Test func aConnectionWhoseRequestIsReadOrAnsweredIsNotOfThoseThatMayGiveWay() {
  var answers = AnswersUnderWay(openedAt: start)
  #expect(answers.state == .silent(since: start))
  answers.requestCame()
  #expect(answers.state == nil)
  let began = start + .seconds(1)
  answers.answerBegan(at: began)
  // taken at once
  answers.look(left: 0, at: began)
  #expect(answers.state == .silent(since: began))
  answers.requestCame()
  #expect(answers.state == nil)
}

@Test func whatIsTakenOfAnAnswerIsItsPace() {
  var answers = AnswersUnderWay(openedAt: start)
  answers.requestCame()
  let began = start + .seconds(60)
  answers.answerBegan(at: began)
  answers.look(left: 1_000, at: began)
  answers.look(left: 1_000, at: began + .seconds(1))
  #expect(answers.state == .answering(takenAt: began, pace: Pace(began: began)))
  answers.look(left: 300, at: began + .seconds(2))
  var pace = Pace(began: began)
  pace.count(700, at: began + .seconds(2))
  #expect(answers.state == .answering(takenAt: began + .seconds(2), pace: pace))
  answers.look(left: 0, at: began + .seconds(3))
  #expect(answers.state == .silent(since: began + .seconds(3)))
}

/// More than the buffers of a connection hold, on this machine and on the mini.
private let largeAnswer = ByteBuffer(repeating: 7, count: 16 << 20)
private let askForALargeOne = "GET /large HTTP/1.1\r\nHost: vigil\r\nConnection: close\r\n\r\n"
/// The most connections of the tests' own server.
private let most = 100

/// Runs `body` with the port of a server of at most `most` connections, that answers as vigil does, but for a route of a large
/// answer, and with the key of a project's app.
private func withListener(_ body: @escaping @Sendable (Int, String) async throws -> Void)
  async throws
{
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let service = Service(store: try await Store(path: path), blobs: Blobs(root: folder))
    let clock = { @Sendable () -> Timestamp in Timestamp(rawValue: 1_765_400_000_000_000) }
    let (_, key) = try await service.createProject(slug: "shop", now: clock())
    let routes = Routes(service: service, version: "test", reportsStored: {}, clock: clock)
    let (ports, bound) = AsyncStream.makeStream(of: Int.self)
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        try await listen(
          host: "127.0.0.1", port: 0, most: most, clock: clock,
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
    await service.close()
  }
}

/// As many more calls than there may be connections, of an answer that is not taken, or slowly: a batch is stored and
/// `/health` answered within a few seconds.
@Test(arguments: [0, 200])
func aCallFindsAPlaceWhileAnswersAreNotTaken(bytesASecond: Int) async throws {
  try await withListener { port, key in
    try await whileAnswersAreUntaken(
      toPort: port, ask: askForALargeOne, count: most + 50, bytesASecond: bytesASecond
    ) {
      let began = ContinuousClock.now
      let batch = aBatch(of: "")
      let stored = try status(
        ofHead:
          "POST \(sendRecordsPath) HTTP/1.1\r\nHost: vigil\r\nAuthorization: Bearer \(key)\r\n"
          + "Content-Length: \(batch.utf8.count)\r\n\r\n\(batch)", toPort: port)
      #expect(stored == 200)
      let health = try status(ofHead: "GET /health HTTP/1.1\r\nHost: vigil\r\n\r\n", toPort: port)
      #expect(health == 200)
      let took = ContinuousClock.now - began
      #expect(took < .seconds(10))
    }
  }
}

/// Below the bound a caller that takes little is given all the time it takes.
@Test func aSlowCallerGetsItsWholeAnswerWhilePlacesAreFree() async throws {
  try await withListener { port, _ in
    let taken = try await bytesAnswered(
      to: askForALargeOne, onPort: port, bytesASecond: 200, slowly: paceSpan * 2 + .seconds(1))
    #expect(taken > largeAnswer.readableBytes, "\(taken)")
  }
}
