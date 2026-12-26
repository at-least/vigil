import Foundation
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

/// An error is one line of a server that runs many requests at once: what led to it is what its own request logged.
@Test func anErrorHasTheLastTwentyLinesOfItsRequestWhileOthersRunBesideIt() throws {
  let recorder = makeRecorder()
  let tracer = VigilTracer(recorder: recorder)
  let failing = tracer.startSpan("POST /orders", context: .topLevel, ofKind: .server)
  let other = tracer.startSpan("GET /cart", context: .topLevel, ofKind: .server)
  // work inside the request is of it
  let work = tracer.startSpan("stock.reserve", context: failing.context)
  for n in 0..<30 {
    recorder.log("failing \(n)", in: n % 2 == 0 ? failing.context : work.context)
    recorder.log("other \(n)", in: other.context)
    recorder.log("of none \(n)")
  }
  recorder.log("no stock", .error, line: 7, in: work.context)
  let error = try #require(recorder.sent().errors.first)
  #expect(error.message == "no stock")
  #expect(error.site.line == 7)
  #expect(error.traceID == failing.context.localSpan?.traceID)
  #expect(error.spanID == work.context.localSpan?.spanID)
  #expect(error.before.map(\.message) == (10..<30).map { "failing \($0)" })

  // the error itself is a line before the next one
  recorder.log("rolled back", .warn, in: failing.context)
  let next = try #require(recorder.sent().errors.first)
  #expect(next.before.map(\.message) == (11..<30).map { "failing \($0)" } + ["no stock"])
  #expect(next.before.last?.severity == .error)
  for span in [work, other, failing] {
    span.end()
  }
}

@Test func anErrorOfNoRequestHasTheProcessesLastLines() throws {
  let recorder = makeRecorder()
  recorder.request { recorder.log("in a request", in: $0) }
  for n in 0..<19 {
    recorder.log("of none \(n)")
  }
  recorder.log("no database", .fatal)
  let error = try #require(recorder.sent().errors.first)
  #expect(
    error.before.map(\.message) == ["in a request"] + (0..<19).map { "of none \($0)" })
  #expect([error.traceID, error.spanID, error.requestID] == [nil, nil, nil])
}

/// What is no error leaves the process with one alone.
@Test func aLineThatIsNoErrorIsNotSentByItself() {
  let recorder = makeRecorder()
  recorder.request { recorder.log("asked", in: $0) }
  recorder.log("of none")
  let sent = recorder.sentAtTheMinutesEnd()
  #expect(sent.operations.map(\.name) == ["GET /cart"])
  #expect(sent.count == 1)
}

/// The lines of a request are let go as the last of its work has ended, whatever work of it is left running by then.
@Test func aRequestsLinesAreHeldAsLongAsAnyOfItsWorkRuns() throws {
  let recorder = makeRecorder()
  let tracer = VigilTracer(recorder: recorder)
  func held() -> Int { recorder.with { recording, _ in recording.held.count } }
  var left: VigilSpan?
  recorder.request { request in
    recorder.log("asked", in: request)
    left = tracer.startSpan("mail.send", context: request)
  }
  #expect(held() == 1)
  recorder.log("no mail server", .error, in: left?.context)
  #expect(try #require(recorder.sent().errors.first).before.map(\.message) == ["asked"])
  left?.end()
  left = nil
  #expect(held() == 0)
  #expect(recorder.with { recording, _ in recording.held.bytes } == 0)
}

/// A minute sends the first five of a site whole, and says of the rest how many more came.
@Test func theSixthErrorOfASiteInAMinuteIsCounted() {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  func log(_ count: Int, _ severity: API.ErrorSeverity, line: Int) {
    for n in 0..<count {
      recorder.log("no stock of \(n)", severity, line: line)
    }
  }
  log(5, .error, line: 1)
  log(8, .error, line: 2)
  log(5, .warn, line: 2)
  let first = recorder.sent()
  #expect(first.errors.count == 15)
  #expect(first.furtherErrors.isEmpty, "the minute runs")
  clock.advance(by: .seconds(60))
  recorder.with { $0.beginMinute(at: $1) }
  let more = recorder.sent().furtherErrors
  #expect(more.map(\.site.line) == [2])
  #expect(more.map(\.severity) == [.error])
  #expect(more.map(\.count) == [3])
  #expect(more.map(\.message) == ["no stock of 5"], "the first of those that did not go whole")

  // a minute of its own, also where the next error comes before the sender's round does
  log(6, .error, line: 1)
  clock.advance(by: .seconds(60))
  log(1, .error, line: 1)
  let next = recorder.sent()
  #expect(next.errors.count == 6)
  #expect(next.furtherErrors.map(\.count) == [1])
}

/// The time of a count is the last one's, whose hour it is counted in.
@Test func aCountOfErrorsHasTheLastOnesTime() throws {
  let recorder = makeRecorder()
  let began = Date(timeIntervalSince1970: 1_765_400_000)
  for n in 0..<9 {
    var line = logged("no stock", .error)
    line.line.at = began + Double(n)
    recorder.log(line)
  }
  #expect(try #require(recorder.sentAtTheMinutesEnd().furtherErrors.first).at == began + 8)
}

/// Past the bound the lines of the request that has held them longest go, all of them.
@Test func theHeldLinesOfRequestsAreBounded() {
  let one = logged("0").line.wireBytes
  var held = HeldLines(limit: one * 10)
  for request in 0..<4 {
    for n in 0..<3 {
      held.add(logged("\(n)").line, bytes: one, to: request)
    }
  }
  #expect(held.count == 3)
  #expect(held.lines(of: 0).lines.isEmpty)
  #expect(held.lines(of: 1).lines.count == 3)
  // one that lost its lines begins anew, as the last
  held.add(logged("again").line, bytes: one, to: 0)
  #expect(held.lines(of: 0).lines.map(\.message) == ["again"])
  held.add(logged("3").line, bytes: one, to: 2)
  #expect(held.lines(of: 1).lines.isEmpty)
  #expect(held.lines(of: 2).lines.count == 4)
  for request in 0..<4 {
    held.forget(request)
  }
  #expect(held.count == 0)
  #expect(held.bytes == 0)
}

/// An error's lines before it are far under ingest's limit on a body, however long each is.
@Test func theLinesBeforeAnErrorAreBoundedInBytesToo() throws {
  let recorder = makeRecorder()
  let long = String(repeating: "x", count: maxMessageBytes)
  for _ in 0..<maxLinesBefore {
    recorder.log(long)
  }
  recorder.log("no stock", .error)
  let before = try #require(recorder.sent().errors.first).before
  #expect(before.count == maxBytesBefore / logged(long).line.wireBytes)
}

/// The most memory this process has had, in bytes.
private func mostMemory() -> Int {
  var usage = rusage()
  #if canImport(Darwin)
    unsafe getrusage(RUSAGE_SELF, &usage)
    return usage.ru_maxrss
  #else
    unsafe getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
    return usage.ru_maxrss * 1_024
  #endif
}

/// Requests that never end, each with lines, errors without end, and a vigil that never answers the batch it was sent:
/// what the process holds is what its two bounds allow, however much comes.
@Test func memoryDoesNotFollowWhatAServerRecords() async {
  await #expect(processExitsWith: .success) {
    let (queueLimit, heldLineLimit) = (4 << 20, 4 << 20)
    let recorder = makeRecorder(queueLimit: queueLimit, heldLineLimit: heldLineLimit)
    let tracer = VigilTracer(recorder: recorder)
    let text = String(repeating: "x", count: 4_000)
    recorder.log("first", .error)
    // taken and never answered
    #expect(
      recorder.with { recording, _ in
        recording.takeBatch(.round(signOfLifeIsDue: false), at: Date())
      }?.records.count == 1)
    var running: [VigilSpan] = []
    let before = mostMemory()
    var given = 0
    for n in 0..<4_000 {
      let request = tracer.startSpan("GET /cart", context: .topLevel, ofKind: .server)
      running.append(request)
      for part in 0..<8 {
        recorder.log("\(part) \(text)", in: request.context)
      }
      // each of a site of its own, so that none is counted
      recorder.log(text, .error, line: n, in: request.context)
      given += 17 * text.utf8.count
    }
    recorder.with { recording, _ in
      #expect(recording.queue.bytes <= queueLimit)
      #expect(recording.queue.bytes > queueLimit * 9 / 10)
      #expect(recording.held.bytes <= heldLineLimit)
      #expect(recording.held.bytes > heldLineLimit * 9 / 10)
    }
    let grown = mostMemory() - before
    // what the bounds hold, the requests themselves, the sites of the minute's errors, and what an allocator keeps
    #expect(grown < (queueLimit + heldLineLimit) * 6, "\(grown) bytes for \(given) recorded")
    #expect(given > (queueLimit + heldLineLimit) * 30)
    withExtendedLifetime(running) {}
  }
}

/// vigil takes the process for stopped by it: in a batch with others to come, it would hide that those were lost.
@Test func aStopGoesWithTheBatchThatTookAllThatWaited() throws {
  let recorder = makeRecorder()
  let long = String(repeating: "x", count: maxMessageBytes)
  for number in 0..<100 {
    recorder.request { recorder.log(long, .error, line: number, in: $0) }
  }
  var batches: [(errors: Int, stops: Int, tookAll: Bool)] = []
  while batches.last?.tookAll != true {
    let batch = try #require(
      recorder.with { recording, _ in recording.takeBatch(.stop(isAskedFor: true), at: Date()) })
    recorder.with { recording, _ in recording.finishBatch() }
    batches.append((batch.records.errors.count, batch.records.stops.count, batch.tookAll))
    if batches.count == 1 { #expect(batch.records.errors.count < 100) }
  }
  #expect(batches.map(\.stops) == [0, 1])
  #expect(batches.map(\.errors).reduce(0, +) == 100)
}

/// `Vigil.run` has returned, or a server has no vigil at all: nobody sends it, so nothing is kept.
@Test func aRecorderThatIsClosedHoldsNothing() {
  let recorder = makeRecorder()
  let running = VigilTracer(recorder: recorder).startSpan(
    "GET /cart", context: .topLevel, ofKind: .server)
  recorder.log("asked", in: running.context)
  recorder.request()
  let unsent = recorder.with { recording, _ in recording.close() }.unsent
  #expect(unsent.operations.map(\.name) == ["GET /cart"])
  recorder.log("late", .error)
  recorder.log("late", in: running.context)
  running.end()
  recorder.request("late")
  #expect(recorder.sentAtTheMinutesEnd().isEmpty)
  #expect(recorder.with { recording, _ in recording.held.bytes + recording.queue.bytes } == 0)
}
