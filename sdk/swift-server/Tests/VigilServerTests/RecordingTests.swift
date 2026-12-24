import Foundation
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

/// A rate that `makeRecorder` draws no number under: what is sent of a trace is sent as a problem.
private let unsampled = settings(rate: 0.000_001)

/// Held until its root here ends, then whole for a problem anywhere in it.
@Test func aTraceIsHeldUntilItsRootEndsAndSentWholeForAProblem() throws {
  let recorder = makeRecorder(unsampled)
  let tracer = VigilTracer(recorder: recorder)
  recorder.request { request in
    recorder.log("asked", in: request)
    let query = tracer.startSpan("SELECT cart", context: request)
    recorder.log("no stock", .error, line: 7, in: query.context)
    query.end()
    #expect(recorder.sent().isEmpty, "its root runs on")
  }
  let part = try #require(recorder.sent().parts.first)
  #expect(part.sampledAt == nil)
  #expect(part.spans.map(\.name) == ["GET /cart", "SELECT cart"])
  #expect(part.spans[0].parent == nil)
  #expect(part.spans[1].parent == .local(API.ParentSpan(spanID: part.spans[0].spanID)))
  #expect(part.lines.map(\.line.message) == ["asked", "no stock"])
  #expect(part.lines.map(\.errorSite?.line) == [nil, 7])
  #expect(part.lines.map(\.spanID) == part.spans.map(\.spanID))

  recorder.request { recorder.log("asked", .warn, in: $0) }
  #expect(recorder.sent().isEmpty, "no problem, and outside the sample")
}

/// The service's settings say what a problem is.
@Test func aBudgetAndAThresholdMakeAProblem() throws {
  let clock = Clock()
  let recorder = makeRecorder(
    settings(
      rate: 0.000_001, threshold: .warn,
      budgets: [API.ServerBudget(operation: "GET /cart", milliseconds: 200)]), clock: clock)
  // the machine's own time between the calls is in a duration, so neither stands at the budget itself, which
  // aBudgetPastWhatMicrosecondsHoldIsPassedByNone tells to the microsecond
  recorder.request { _ in clock.advance(by: .milliseconds(100)) }
  #expect(recorder.sent().isEmpty, "within its budget")
  recorder.request { _ in clock.advance(by: .milliseconds(300)) }
  recorder.request("GET /slow") { _ in clock.advance(by: .seconds(9)) }
  let slow = recorder.sent().parts.flatMap(\.spans)
  #expect(slow.map(\.name) == ["GET /cart"])
  #expect(slow.map(\.isPastBudget) == [true])
  #expect(slow.map(\.outcome) == [.ok])
  recorder.request { recorder.log("slow", .warn, in: $0) }
  #expect(recorder.sent().parts.flatMap(\.lines).map(\.errorSite?.line) == [1])
}

/// A vigil newer than this SDK may name a severity between those it knows: a logged error is a problem all the same.
@Test func aThresholdThisSDKDoesNotKnowIsAnErrors() {
  let recorder = makeRecorder(
    settings(rate: 0.000_001, threshold: API.ServerSeverity(rawValue: "notable")))
  recorder.request { recorder.log("slow", .warn, in: $0) }
  #expect(recorder.sent().isEmpty)
  recorder.request { recorder.log("no stock", .error, in: $0) }
  #expect(recorder.sent().parts.count == 1)
}

/// A server cut off from vigil judges by no budget and no threshold vigil may have changed since, and samples no line.
@Test func settingsTooOldToGoByMakeNoProblemAndSampleNoLine() {
  let clock = Clock()
  let recorder = makeRecorder(
    settings(
      rate: 0.000_001, threshold: .warn,
      budgets: [API.ServerBudget(operation: "GET /cart", milliseconds: 1)]), clock: clock, draw: 0)
  let acts: [(what: String, act: () -> Void)] = [
    ("a line in no span", { recorder.log("asked") }),
    ("a line at the threshold", { recorder.request { recorder.log("slow", .warn, in: $0) } }),
    ("a span past its budget", { recorder.request { _ in clock.advance(by: .milliseconds(100)) } }),
  ]
  for (what, act) in acts {
    act()
    #expect(recorder.sent().count == 1, "\(what), by settings just answered")
  }
  clock.advance(by: rateHeldFor)
  for (what, act) in acts {
    act()
    #expect(recorder.sent().isEmpty, "\(what), by settings too old")
  }
}

/// In microseconds the longest budgets are past an Int64: none is passed by a span that took a moment.
@Test func aBudgetPastWhatMicrosecondsHoldIsPassedByNone() {
  let most = Int64.max / 1_000
  for (budget, microseconds, isPast) in [
    (most, most * 1_000, false), (most, most * 1_000 + 1, true), (most + 1, .max, false),
    (.max, 1, false), (.max, .max, false),
  ] as [(Int64, Int64, Bool)] {
    let held = HeldSettings(
      settings(budgets: [API.ServerBudget(operation: "GET /cart", milliseconds: budget)]),
      answeredAt: .now)
    #expect(
      held.isPastBudget("GET /cart", microseconds: microseconds) == isPast,
      "\(microseconds) µs of \(budget) ms")
  }
}

/// A cap on the sampled would bias `failure_rate`, whose population they are.
@Test func aSampledTraceIsSentWholePastTheProblemCap() {
  let recorder = makeRecorder(settings(rate: 1))
  for _ in 0..<(problemTracesPerMinute * 3) {
    recorder.request(failed: true) { recorder.log("no stock", .error, in: $0) }
  }
  let sent = recorder.sent()
  #expect(sent.parts.count == problemTracesPerMinute * 3)
  #expect(Set(sent.parts.map(\.sampledAt)) == [1])
  #expect(Set(sent.parts.map(\.lines.count)) == [1])
  #expect(sent.counted.isEmpty)
}

@Test func aServerSendsAFewProblemTracesAMinuteAndCountsTheRest() throws {
  let clock = Clock()
  let recorder = makeRecorder(unsampled, clock: clock)
  func fail(_ times: Int) {
    for n in 0..<times {
      recorder.request(failed: true) { recorder.log("no stock \(n)", .error, in: $0) }
    }
  }
  fail(problemTracesPerMinute + 3)
  #expect(recorder.sent().parts.count == problemTracesPerMinute)

  // another site's, and another operation's, are under caps of their own, and one goes whole for either
  recorder.request("GET /cart", failed: true) { recorder.log("no price", .error, line: 2, in: $0) }
  recorder.request("GET /orders", failed: true)
  #expect(recorder.sent().parts.count == 2)

  clock.advance(by: .seconds(59))
  recorder.with { $0.tick(at: $1) }
  #expect(recorder.sent().isEmpty, "the minute is not over")
  clock.advance(by: .seconds(1))
  recorder.with { $0.tick(at: $1) }
  let site = API.ServerSite(fileID: "Shop/Cart.swift", function: "pay()", line: 1)
  #expect(
    recorder.sent().counted == [
      API.CountedProblems(
        of: .operation(API.CountedOperation(name: "GET /cart", origin: shop)), count: 3),
      API.CountedProblems(
        of: .loggedError(
          API.CountedError(
            site: site, severity: .error, message: "no stock \(problemTracesPerMinute)")),
        count: 3),
    ])
  fail(1)
  #expect(recorder.sent().parts.count == 1, "a minute begun anew")
}

/// A framework that names a span by its path has as many operations as a caller makes up. Each past the bound would be sent
/// whole, and then be a record of the queue, which pushes real ones out.
@Test func theOperationsPastAMinutesBoundAreCountedAsOne() {
  let clock = Clock()
  let recorder = makeRecorder(unsampled, clock: clock)
  recorder.request("GET /cart", failed: true)
  for n in 1..<(maxProblemSubjects + 200) {
    recorder.request("GET /\(n)", failed: true)
  }
  #expect(recorder.sent().parts.count == maxProblemSubjects + problemTracesPerMinute)
  // one met before them is told apart still, and so is a site, as they have room of their own
  for _ in 0..<problemTracesPerMinute {
    recorder.request("GET /cart", failed: true)
  }
  for _ in 0..<(problemTracesPerMinute + 2) {
    recorder.log("no stock", .error)
  }
  let known = recorder.sent()
  #expect(known.parts.count == problemTracesPerMinute - 1)
  #expect(known.loose.count == problemTracesPerMinute)
  clock.advance(by: .seconds(60))
  recorder.with { $0.tick(at: $1) }
  let sent = recorder.sent()
  #expect(
    sent.counted == [
      API.CountedProblems(
        of: .operation(API.CountedOperation(name: "GET /cart", origin: shop)), count: 1),
      API.CountedProblems(
        of: .operation(API.CountedOperation(name: "(other)", origin: shop)),
        count: 200 - problemTracesPerMinute),
      API.CountedProblems(
        of: .loggedError(
          API.CountedError(
            site: API.ServerSite(fileID: "Shop/Cart.swift", function: "pay()", line: 1),
            severity: .error, message: "no stock")), count: 2),
    ])
  #expect(sent.own.isEmpty)
  recorder.request("GET /1", failed: true)
  #expect(recorder.sent().parts.count == 1, "a minute begun anew")
}

/// The operations past the bound are counted for the service whose traces they are, as any is.
@Test func theOperationsPastAMinutesBoundAreOneOfEachOrigin() {
  let recorder = makeRecorder(
    settings(rate: 0.000_001, origins: [API.OriginRates(service: "android", rates: [0.25])]))
  for n in 0..<maxProblemSubjects {
    recorder.request("GET /\(n)", failed: true)
  }
  for n in 0..<(problemTracesPerMinute + 2) {
    recorder.request("GET /own/\(n)", failed: true)
    recorder.request(
      "GET /app/\(n)", traceparent: "00-\(callersTrace)-00f067aa0ba902b7-00",
      tracestate: "vigil=s:android;r:0.25", failed: true)
  }
  _ = recorder.sent()
  recorder.with { $0.finish(at: $1) }
  let expected = [shop, "android"].map {
    API.CountedProblems(
      of: .operation(API.CountedOperation(name: "(other)", origin: $0)), count: 2)
  }
  #expect(recorder.sent().counted == expected)
}

/// vigil makes a title of it, and the counts of a minute are beside the limit of what is held.
@Test func aCountsMessageIsCut() {
  let recorder = makeRecorder(unsampled)
  let long = String(repeating: "x", count: maxMessageBytes)
  for _ in 0...problemTracesPerMinute {
    recorder.log(long, .error)
  }
  _ = recorder.sent()
  recorder.with { $0.finish(at: $1) }
  let error = API.CountedError(
    site: API.ServerSite(fileID: "Shop/Cart.swift", function: "pay()", line: 1), severity: .error,
    message: String(repeating: "x", count: maxValueBytes))
  #expect(recorder.sent().counted == [API.CountedProblems(of: .loggedError(error), count: 1)])
}

/// No count of the API names a site that is none, so what is not counted is said.
@Test func theErrorsOfTheSitesPastAMinutesBoundAreDroppedAndSaid() {
  let recorder = makeRecorder(unsampled)
  for line in 0..<(maxProblemSubjects + 200) {
    recorder.log("no stock", .error, line: line)
  }
  // the lines before each error go with it, so they fill more than one batch
  var whole = 0
  while case let sent = recorder.sent(), !sent.isEmpty {
    whole += sent.loose.count
    #expect(sent.own.isEmpty)
  }
  #expect(whole == maxProblemSubjects + problemTracesPerMinute)
  recorder.request("GET /cart", failed: true)
  #expect(recorder.sent().parts.count == 1, "the operations have room of their own")
  recorder.with { $0.finish(at: $1) }
  let last = recorder.sent()
  #expect(last.counted.isEmpty)
  #expect(
    last.own == [
      "vigil.problem status=dropped reason=too_many_sites dropped_payloads=\(200 - problemTracesPerMinute)"
    ])
}

/// A failure is counted for the service whose trace it is, the app here, whichever server ran the operation.
@Test func aCountOfAnAppsFailuresNamesTheApp() {
  let recorder = makeRecorder(
    settings(rate: 1, origins: [API.OriginRates(service: "android", rates: [0.25])]))
  for _ in 0..<(problemTracesPerMinute + 2) {
    recorder.request(
      traceparent: "00-\(callersTrace)-00f067aa0ba902b7-00", tracestate: "vigil=s:android;r:0.25",
      failed: true)
  }
  recorder.with { $0.finish(at: $1) }
  #expect(
    recorder.sent().counted == [
      API.CountedProblems(
        of: .operation(API.CountedOperation(name: "GET /cart", origin: "android")), count: 2)
    ])
}

@Test func aCountOfFatalErrorsIsOfFatalErrors() {
  let recorder = makeRecorder(unsampled)
  for _ in 0..<(problemTracesPerMinute + 2) {
    recorder.request { recorder.log("gone", .fatal, in: $0) }
  }
  recorder.with { $0.finish(at: $1) }
  let site = API.ServerSite(fileID: "Shop/Cart.swift", function: "pay()", line: 1)
  #expect(
    recorder.sent().counted == [
      API.CountedProblems(
        of: .loggedError(API.CountedError(site: site, severity: .fatal, message: "gone")), count: 2)
    ])
}

/// By a request of its own too, however long after the minute.
@Test func anErrorInNoSpanIsUnderTheCapOfItsSite() {
  let clock = Clock()
  let recorder = makeRecorder(unsampled, clock: clock)
  for _ in 0..<(problemTracesPerMinute + 2) {
    recorder.log("no stock", .error)
  }
  recorder.log("no price", .error, line: 2)
  #expect(recorder.sent().loose.map(\.errorSite?.line) == [1, 1, 1, 1, 1, 2])
  clock.advance(by: .seconds(600))
  recorder.log("no stock", .error)
  let sent = recorder.sent()
  #expect(sent.counted.map(\.count) == [2])
  #expect(sent.loose.count == 1)
}

/// As a sampled trace is: a cap on the sampled would bias what is estimated from them.
@Test func aSampledErrorInNoSpanIsSentPastTheCap() {
  let recorder = makeRecorder(settings(rate: 1), draw: 0)
  for _ in 0..<(problemTracesPerMinute + 2) {
    recorder.log("no stock", .error)
  }
  let sent = recorder.sent()
  #expect(sent.loose.map(\.sampledAt) == Array(repeating: 1, count: problemTracesPerMinute + 2))
  recorder.with { $0.finish(at: $1) }
  #expect(recorder.sent().counted.isEmpty)
}

/// With the lines of the process before it, whatever they were written in, and none that is stored of itself.
@Test func anErrorInNoSpanTakesTheLinesBeforeIt() throws {
  let recorder = makeRecorder(
    settings(rate: 0.000_001, origins: [API.OriginRates(service: "android", rates: [1])]))
  let first = 5
  for n in 0..<(contextLines + first) {
    recorder.log("line \(n)")
  }
  recorder.request(
    traceparent: "00-\(callersTrace)-00f067aa0ba902b7-01", tracestate: "vigil=s:android;r:1"
  ) { recorder.log("of a sampled trace", in: $0) }
  recorder.request { recorder.log("of a trace", in: $0) }
  _ = recorder.sent()
  recorder.log("no stock", .error)
  let error = try #require(recorder.sent().loose.first)
  #expect(error.sampledAt == nil)
  #expect(
    error.before.map(\.line.message)
      == ((first + 2)..<(first + contextLines)).map { "line \($0)" } + ["of a trace"])
  #expect(error.before.last?.span?.traceID.count == 32)
  #expect(error.before.first?.span == nil)

  // each line under a batch's limit, and all of them far past it: the oldest are left out
  for n in 0..<contextLines {
    recorder.log("\(n) " + String(repeating: "x", count: maxMessageBytes - 10))
  }
  recorder.log("no price", .error, line: 2)
  let crowded = try #require(recorder.sent().loose.first)
  #expect((10..<contextLines).contains(crowded.before.count))
  #expect(crowded.before.last?.line.message.hasPrefix("\(contextLines - 1) ") == true)
}

@Test func aLineInNoSpanIsSampledByItself() {
  let sampled = makeRecorder(draw: 0.499)
  sampled.log("asked")
  #expect(sampled.sent().loose.map(\.sampledAt) == [0.5])
  sampled.log("no stock", .error)
  #expect(sampled.sent().loose.map(\.before.count) == [0], "the line before is stored of itself")
  let outside = makeRecorder(draw: 0.5)
  outside.log("asked")
  #expect(outside.sent().isEmpty)
}

/// A request that runs on for an hour, or logs without end, holds no more than its bound; what comes after keeps the
/// trace and its sampling.
@Test func aTraceHeldPastItsBoundGoesInParts() {
  let clock = Clock()
  let recorder = makeRecorder(settings(rate: 1), clock: clock)
  recorder.request { request in
    recorder.log("first", in: request)
    clock.advance(by: maxHeldTrace - .seconds(1))
    recorder.with { $0.tick(at: $1) }
    #expect(recorder.sent().isEmpty)
    clock.advance(by: .seconds(1))
    recorder.with { $0.tick(at: $1) }
    #expect(recorder.sent().parts.map(\.lines.count) == [1], "too long")
    for n in 0..<maxHeldRecords {
      recorder.log("\(n)", in: request)
    }
    #expect(recorder.sent().parts.map(\.lines.count) == [maxHeldRecords], "too many")
    let long = String(repeating: "x", count: maxMessageBytes)
    for _ in 0..<(maxHeldBytes / maxMessageBytes) {
      recorder.log(long, in: request)
    }
    #expect(recorder.sent().parts.count == 1, "too large")
    recorder.log("last", in: request)
  }
  let rest = recorder.sent().parts
  #expect(rest.map(\.lines.count) == [1])
  #expect(rest.map(\.spans.count) == [1])
  #expect(rest.map(\.sampledAt) == [1])

  let outside = makeRecorder(unsampled, clock: clock)
  outside.request { request in
    outside.log("asked", in: request)
    clock.advance(by: maxHeldTrace)
    outside.with { $0.tick(at: $1) }
    #expect(outside.sent().isEmpty, "left out on what it holds")
    outside.log("no stock", .error, in: request)
  }
  #expect(outside.sent().parts.map(\.lines.count) == [1], "a later part with a problem is sent")
}

/// The held traces and the queue are under one limit, so memory does not follow how many requests are open.
@Test(arguments: [0.000_001, 1]) func manyTracesHeldAtOnceStayWithinTheLimit(rate: Double) {
  let recorder = makeRecorder(settings(rate: rate))
  let tracer = VigilTracer(recorder: recorder)
  // each byte is six as it is sent, by which a trace is measured, and the test reads a sixth of what it holds
  let long = String(repeating: "\u{1}", count: (64 << 10) / 6)
  var most = 0
  var running: [VigilSpan] = []
  for _ in 0..<200 {
    let span = tracer.startSpan("GET /cart", context: .topLevel)
    running.append(span)
    // one line less than a trace's own bound
    for _ in 1..<(maxHeldBytes / (64 << 10)) {
      recorder.log(long, in: span.context)
      most = max(most, recorder.with { recording, _ in recording.bytes })
    }
  }
  #expect(most <= maxRecorderBytes, "at rate \(rate)")
  #expect(most > maxRecorderBytes * 9 / 10, "at rate \(rate)")
  for span in running {
    span.end()
  }
  recorder.with { $0.finish(at: $1) }
  #expect(recorder.with { recording, _ in recording.bytes } <= maxRecorderBytes)
}

/// The trace held longest goes as one past its time does, sent or left on what it holds, and the others are held on.
@Test func theOldestTraceMakesRoomForTheOthers() {
  /// What is sent of three requests, the first the largest, and what they had at their most.
  func run(limit: Int) -> (sent: [[String]], most: Int) {
    let recorder = makeRecorder(unsampled, limit: limit)
    let tracer = VigilTracer(recorder: recorder)
    let requests = (1...3).map { tracer.startSpan("\($0)", context: .topLevel) }
    for (request, line) in [(0, "a"), (1, "b"), (0, "c"), (0, "d"), (0, "e"), (2, "f")] {
      recorder.log(line, in: requests[request].context)
    }
    let most = recorder.with { recording, _ in recording.bytes }
    recorder.log("g", in: requests[1].context)
    var sent: [[String]] = []
    for request in requests {
      recorder.log("no stock", .error, in: request.context)
      request.end()
      sent += recorder.sent().parts.map { $0.lines.map(\.line.message) }
    }
    return (sent, most)
  }
  let whole = run(limit: maxRecorderBytes)
  let last = [["b", "g", "no stock"], ["f", "no stock"]]
  #expect(whole.sent == [["a", "c", "d", "e", "no stock"]] + last)
  #expect(run(limit: whole.most).sent == [["no stock"]] + last)
}

/// A vigil that does not answer leaves the queue full, and a request's lines go with its problem all the same.
@Test func aFullQueueReleasesNoHeldTrace() {
  let one = API.ServerRecord.line(
    API.LooseLine(line: logged("0").line, errorSite: nil, sampledAt: 1, before: [])
  ).wireBytes
  let recorder = makeRecorder(settings(rate: 1), draw: 0, limit: one * 40)
  for _ in 0..<50 {
    recorder.log("0")
  }
  recorder.request { request in
    for n in 0..<5 {
      recorder.log("\(n)", in: request)
      recorder.log("0")
    }
  }
  let sent = recorder.sent()
  #expect(sent.parts.map { $0.lines.map(\.line.message) } == [["0", "1", "2", "3", "4"]])
  #expect(sent.loose.count > 20)
}

/// What waits to be sent stays while the open requests are the larger part, and gives way to none of them.
@Test func manyOpenRequestsDropNothingThatWaits() {
  // the room of the failed request and of a few open ones
  let recorder = makeRecorder(unsampled, limit: 20_000)
  let tracer = VigilTracer(recorder: recorder)
  recorder.request("GET /failed", failed: true)
  let open = (0..<100).map { _ in tracer.startSpan("GET /cart", context: .topLevel) }
  for span in open {
    recorder.log("asked", in: span.context)
    #expect(recorder.with { recording, _ in recording.bytes } <= 20_000)
  }
  let sent = recorder.sent()
  #expect(sent.parts.flatMap(\.spans).map(\.name) == ["GET /failed"])
  #expect(sent.own.isEmpty, "nothing says that the queue was full")
  for span in open {
    span.end()
  }
}

/// A trace is counted as it is held, and what the queue holds of it is that count.
@Test func aReleasedTraceTakesInTheQueueWhatItTookHeld() throws {
  let recorder = makeRecorder(settings(rate: 1))
  var held = 0
  recorder.request("GET /\u{1}é\"") { request in
    recorder.log("no \u{2} stock\n", .error, in: request)
    VigilTracer(recorder: recorder).startSpan("SELECT cart", context: request).end()
    held = recorder.with { recording, _ in recording.bytes }
  }
  let bytes = recorder.with { recording, _ in recording.bytes }
  let part = try #require(recorder.sent().parts.first)
  #expect(bytes == API.ServerRecord.trace(part).wireBytes)
  #expect(held == bytes - (part.spans.first?.wireBytes ?? 0))
}

/// Two requests of one trace are two roots here, each held until its own end.
@Test func twoRequestsOfOneTraceAreHeldApart() {
  let recorder = makeRecorder(settings(rate: 1))
  let caller = "00-\(callersTrace)-00f067aa0ba902b7-01"
  recorder.request("first", traceparent: caller) { request in
    recorder.log("of the first", in: request)
    recorder.request("second", traceparent: caller)
    let ended = recorder.sent().parts.map { $0.spans.map(\.name) }
    #expect(ended == [["second"]])
  }
  #expect(recorder.sent().parts.map(\.lines.count) == [1])
}

@Test func aStopSendsWhatIsHeldAndCounted() {
  let recorder = makeRecorder(unsampled)
  let tracer = VigilTracer(recorder: recorder)
  for _ in 0..<(problemTracesPerMinute + 1) {
    recorder.request(failed: true)
  }
  let running = tracer.startSpan("GET /cart", context: .topLevel)
  recorder.log("no stock", .error, in: running.context)
  _ = recorder.sent()
  recorder.with { $0.finish(at: $1) }
  let sent = recorder.sent()
  #expect(sent.parts.map(\.spans.count) == [0])
  #expect(sent.parts.map(\.lines.count) == [1])
  #expect(sent.counted.map(\.count) == [1])
  running.end()
}
