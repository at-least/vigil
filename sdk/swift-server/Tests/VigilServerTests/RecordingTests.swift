import Foundation
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

/// A trace of a rate no trace is under: what is sent of it is sent as a problem.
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

/// A failure is counted for the service whose trace it is, the app here, whichever server ran the operation.
@Test func aCountOfAnAppsFailuresNamesTheApp() {
  let recorder = makeRecorder(
    settings(rate: 1, origins: [API.OriginRates(service: "android", rates: [0.25])]))
  for _ in 0..<(problemTracesPerMinute + 2) {
    recorder.request(
      traceparent: "00-\(halfTrace)-00f067aa0ba902b7-00", tracestate: "vigil=s:android;r:0.25",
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
  let recorder = makeRecorder(unsampled)
  let first = 5
  for n in 0..<(contextLines + first) {
    recorder.log("line \(n)")
  }
  let sampled = "00-00000000000000000000000000000001-00f067aa0ba902b7-01"
  recorder.request(traceparent: sampled) { recorder.log("of a sampled trace", in: $0) }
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

/// Two requests of one trace are two roots here, each held until its own end.
@Test func twoRequestsOfOneTraceAreHeldApart() {
  let recorder = makeRecorder(settings(rate: 1))
  let caller = "00-00000000000000000000000000000001-00f067aa0ba902b7-01"
  recorder.request("first", traceparent: caller) { request in
    recorder.log("of the first", in: request)
    recorder.request("second", traceparent: caller)
    #expect(recorder.sent().parts.map { $0.spans.map(\.name) } == [["second"]])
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
