import AsyncHTTPClient
import Foundation
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

/// A server's calls, on a clock that the test alone moves.
private struct Calls {
  let clock = Clock()
  let recorder: Recorder
  let tracer: VigilTracer
  let vigil: Vigil

  init() {
    recorder = makeRecorder(clock: clock)
    tracer = VigilTracer(recorder: recorder)
    vigil = Vigil(recorder: recorder)
  }

  func pass(_ milliseconds: Int64) { clock.advance(by: .milliseconds(milliseconds)) }

  /// A call of AsyncHTTPClient's to `host`, begun: its library writes the host on the span after its start.
  func call(_ host: String) -> VigilSpan {
    let span = tracer.startSpan(
      "GET", context: ServiceContext.current ?? .topLevel, ofKind: .client)
    span.attributes["server.address"] = host
    return span
  }
}

/// The three parts of an operation's time in whole milliseconds, and its calls.
private func split(_ operation: API.ServerOperation) -> String {
  let calls = operation.calls.map {
    "\($0.to.rawValue) \($0.name) \($0.count)x \($0.microseconds / 1_000)"
  }
  let times = [
    operation.durationMicroseconds, operation.databaseMicroseconds, operation.outsideMicroseconds,
  ].map { "\($0 / 1_000)" }
  return (times + calls + (operation.callsLeftOut == 0 ? [] : ["+\(operation.callsLeftOut)"]))
    .joined(separator: ", ")
}

@Test func anOperationsTimeIsSplitIntoTheDatabaseOthersAndTheRest() async throws {
  let calls = Calls()
  await calls.tracer.withSpan("GET /orders", ofKind: .server) { _ in
    calls.pass(5)
    let answer = await calls.vigil.database("orders.byAccount") {
      calls.pass(20)
      return 7
    }
    #expect(answer == 7)
    let mail = calls.call("mail.example")
    calls.pass(30)
    mail.end()
    await calls.vigil.database("orders.byAccount") { calls.pass(10) }
    calls.pass(1)
  }
  let sent = calls.recorder.sent().operations
  #expect(sent.count == 1, "a call makes no row")
  #expect(
    split(try #require(sent.first))
      == "66, 30, 30, database orders.byAccount 2x 30, outside mail.example 1x 30")
}

/// A library may name its span by the URL it asks, in which a password, a query or an id may stand: with no host beside it the call is
/// counted under no name of its own, and any other name goes masked.
@Test(arguments: [
  ("https://bob:k3yword@pay.example/v1/cards/4711?token=abc", "unnamed"),
  ("GET /accounts/4711", "unnamed"), ("cards?token=abc", "unnamed"), ("", "unnamed"),
  ("mail.send", "mail.send"), ("mail to ann@example.com", "mail to [mail]"),
  (String(repeating: "é", count: 5_000), String(repeating: "é", count: maxNameBytes / 2)),
])
func aCallWithNoHostNeverSendsAURL(_ name: String, _ wanted: String) throws {
  let calls = Calls()
  calls.tracer.withSpan("GET /orders", ofKind: .server) { _ in
    calls.tracer.withSpan(name, ofKind: .client) { _ in calls.pass(1) }
    // still running as the request ends
    _ = calls.tracer.startSpan(name, ofKind: .client)
  }
  let sent = try #require(calls.recorder.sent().operations.first)
  #expect(sent.calls.map(\.name) == [wanted])
}

/// Side by side, two calls take no longer than the longer: each part is a time in which something ran, and not a sum.
@Test func callsSideBySideAreNotAddedUp() async throws {
  let calls = Calls()
  await calls.tracer.withSpan("GET /orders", ofKind: .server) { _ in
    let (first, second) = (calls.call("a.example"), calls.call("b.example"))
    calls.pass(10)
    // of the time in which both kinds run, the database has all
    await calls.vigil.database("orders.byAccount") {
      calls.pass(5)
      first.end()
      calls.pass(5)
    }
    calls.pass(3)
    second.end()
    calls.pass(2)
  }
  #expect(
    split(try #require(calls.recorder.sent().operations.first))
      == "25, 10, 13, outside b.example 1x 23, outside a.example 1x 15, database orders.byAccount 1x 10"
  )
}

/// Each operation around a call has its time, and one beside them none.
@Test func aCallIsOfEveryOperationItIsMadeIn() async throws {
  let calls = Calls()
  await calls.tracer.withSpan("GET /orders", ofKind: .server) { _ in
    await calls.tracer.withSpan("orders.list") { _ in
      await calls.tracer.withSpan("orders.page") { _ in
        await calls.vigil.database("orders.byAccount") { calls.pass(20) }
      }
      calls.pass(1)
    }
    calls.tracer.withSpan("orders.count") { _ in calls.pass(2) }
    // a statement inside another's call, as a transaction's: the time once, and each by its own name
    await calls.vigil.database("transaction") {
      calls.pass(1)
      await calls.vigil.database("orders.add") { calls.pass(3) }
    }
  }
  let sent = calls.recorder.sent().operations.map { "\($0.name): \(split($0))" }
  #expect(
    sent == [
      "orders.page: 20, 20, 0, database orders.byAccount 1x 20",
      "orders.list: 21, 20, 0, database orders.byAccount 1x 20",
      "orders.count: 2, 0, 0",
      "GET /orders: 27, 24, 0, database orders.byAccount 1x 20, database transaction 1x 4, database orders.add 1x 3",
    ])
}

/// Work that the answer does not wait for goes on: the request has of its call what ran until the answer.
@Test func aCallThatOutlivesItsOperationCountsUpToItsEnd() async throws {
  let calls = Calls()
  let request = calls.tracer.startSpan("GET /orders", context: .topLevel, ofKind: .server)
  let (mail, job) = ServiceContext.$current.withValue(request.context) {
    // the job goes on after the request it began in
    (calls.call("mail.example"), calls.tracer.startSpan("mail.job", context: request.context))
  }
  calls.pass(10)
  request.end()
  calls.pass(50)
  mail.end()
  await ServiceContext.$current.withValue(job.context) {
    await calls.vigil.database("mail.sent") { calls.pass(4) }
  }
  job.end()
  let sent = calls.recorder.sent().operations.map { "\($0.name): \(split($0))" }
  #expect(
    sent == [
      "GET /orders: 10, 0, 10, outside mail.example 1x 10",
      "mail.job: 64, 4, 0, database mail.sent 1x 4",
    ])
}

/// A library that forgets to end its span would else have the operation wait on for a call that is over.
@Test func aCallsSpanThatNobodyEndsIsOverWithTheLastThatHeldIt() throws {
  let calls = Calls()
  calls.tracer.withSpan("GET /orders", ofKind: .server) { _ in
    var lost: VigilSpan? = calls.call("mail.example")
    calls.pass(10)
    #expect(lost?.isRecording == true)
    lost = nil
    calls.pass(5)
  }
  #expect(
    split(try #require(calls.recorder.sent().operations.first))
      == "15, 0, 10, outside mail.example 1x 10")
}

@Test func theThreeNamesThatTookMostAreSentAndTheOthersCounted() async throws {
  let calls = Calls()
  await calls.tracer.withSpan("GET /orders", ofKind: .server) { _ in
    for (name, time) in [("a", 1), ("b", 9), ("c", 2), ("d", 5), ("a", 7)] as [(String, Int64)] {
      await calls.vigil.database(name) { calls.pass(time) }
    }
  }
  #expect(
    split(try #require(calls.recorder.sent().operations.first))
      == "24, 24, 0, database b 1x 9, database a 2x 8, database d 1x 5, +1")
}

/// A name with an id in it would else take as much memory as the operation makes calls.
@Test func theNamesOfAnOperationsCallsAreBounded() async throws {
  let calls = Calls()
  await calls.tracer.withSpan("job", ofKind: .internal) { _ in
    for n in 0..<(maxCallNamesPerOperation + 50) {
      await calls.vigil.database("order \(n)") { calls.pass(1) }
    }
    await calls.vigil.database(String(repeating: "é", count: 5_000)) {}
    await calls.vigil.database("") {}
  }
  let job = try #require(calls.recorder.sent().operations.first)
  #expect(
    job.calls.first
      == API.CallsMade(to: .database, name: "(other)", count: 52, microseconds: 50_000))
  #expect(job.callsLeftOut == maxCallNamesPerOperation + 1 - maxCallsNamed)
}

/// What the body throws is the server's, and its time is counted.
@Test func aStatementThatFailsIsThrownOnAndCounted() async throws {
  struct NoDatabase: Error {}
  let calls = Calls()
  await calls.tracer.withSpan("GET /orders", ofKind: .server) { _ in
    _ = await #expect(throws: NoDatabase.self) {
      try await calls.vigil.database("orders.byAccount") {
        calls.pass(20)
        throw NoDatabase()
      }
    }
    calls.pass(5)
  }
  #expect(
    split(try #require(calls.recorder.sent().operations.first))
      == "25, 20, 0, database orders.byAccount 1x 20")
  // of no operation: nothing to count it in
  await calls.vigil.database("orders.byAccount") {}
  #expect(calls.recorder.sent().isEmpty)
}

/// A request may ask many services and statements at once, from as many tasks.
@Test func callsOfManyTasksAreAllCounted() async throws {
  let calls = Calls()
  await calls.tracer.withSpan("GET /orders", ofKind: .server) { _ in
    await withTaskGroup(of: Void.self) { group in
      for _ in 0..<50 {
        group.addTask {
          for _ in 0..<20 {
            await calls.vigil.database("orders.byAccount") { await Task.yield() }
            calls.call("mail.example").end()
          }
        }
      }
    }
  }
  let request = try #require(calls.recorder.sent().operations.first)
  #expect(request.calls.map(\.count) == [1_000, 1_000])
}

/// AsyncHTTPClient by the process's tracer, as a server has it: its call has no row, is counted by the host it asked, and
/// carries the trace of the request it is made in.
@Test func aCallOfAsyncHTTPClientIsCountedByItsHost() async throws {
  let listener = try Listener([.whole("200 OK")])
  defer { listener.stop() }
  let recorder = Recorder(say: { _ in })
  let tracer = VigilTracer(recorder: recorder)
  var configuration = HTTPClient.Configuration()
  configuration.tracing.tracer = tracer
  let client = HTTPClient(
    eventLoopGroup: HTTPClient.defaultEventLoopGroup, configuration: configuration)
  // any request of the client's: this one is at hand
  let transport = HTTPTransport(client: client, base: try listener.url, key: aKey)
  let batch = API.SendServerBatch.Input(
    batchID: UUID().uuidString.lowercased(), sentAt: Date(),
    process: API.ServerProcessRun(
      service: shop, version: "0c9e01", environment: .debug,
      instance: UUID().uuidString.lowercased(), host: "web-1", startedAt: Date()), records: [])
  await tracer.withSpan("GET /orders", ofKind: .server) { _ in
    _ = await #expect(throws: (any Error).self) { try await transport.sendServerBatch(batch) }
  }
  try await client.shutdown()
  let sent = recorder.sent().operations
  #expect(sent.map(\.name) == ["GET /orders"])
  let request = try #require(sent.first)
  #expect(request.calls.map(\.name) == ["127.0.0.1"])
  #expect(request.calls.map(\.to) == [.outside])
  #expect(request.outsideMicroseconds > 0)
  let carried = "traceparent: 00-\(request.traceID)-\(request.spanID)-01"
  #expect(try #require(listener.requests.first).lowercased().contains(carried))
}
