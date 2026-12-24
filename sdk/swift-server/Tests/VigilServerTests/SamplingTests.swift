import Foundation
import Synchronization
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

/// A caller that could put its requests into the sample would have each count for 1/rate of them: many that succeed hide a
/// regression, and many that fail make one.
@Test(arguments: [
  "00000000000000000000000000000001", "ffffffffffffffffffffffffffffffff", callersTrace,
])
func aCallersTraceIDDecidesNothing(_ traceID: String) {
  let requests = 1_000
  for (rate, expected) in [(0.001, 1), (0.25, 250), (0.5, 500), (1, 1_000)] {
    // each of as many equal parts of [0, 1) once, in no order of their size
    let draws = Draws((0..<requests).map { Double($0 * 7 % requests) / Double(requests) })
    let recorder = makeRecorder(settings(rate: rate), draws: draws)
    for flag in ["00", "01"] {
      for _ in 0..<requests {
        recorder.request(traceparent: "00-\(traceID)-00f067aa0ba902b7-\(flag)")
      }
      let sent = recorder.sent().parts
      #expect(sent.count == expected, "at \(rate), flagged \(flag)")
      #expect(
        sent.allSatisfy { $0.traceID == traceID && $0.sampledAt == rate && $0.origin == shop })
    }
    #expect(draws.count == requests * 2, "one for each request")
  }
}

/// The system's generator may take its time, and every logger call and span's end waits for the lock. Here the recorder's
/// lock is taken once more for each number, for which one drawn under it would wait for ever: the alarm ends that.
@Test func aNumberIsDrawnBeforeTheLockIsTaken() async {
  await #expect(processExitsWith: .exitCode(3)) {
    alarm(10)
    let drawnBy = Mutex<Recorder?>(nil)
    let drawn = Mutex(0)
    let recorder = Recorder(
      service: shop,
      draw: {
        let recorder = drawnBy.withLock { $0 }
        recorder?.with { _, _ in }
        drawn.withLock { $0 += 1 }
        return 0
      })
    recorder.with { $0.take(settings(rate: 1), at: $1) }
    drawnBy.withLock { $0 = recorder }
    recorder.request(traceparent: "00-\(callersTrace)-00f067aa0ba902b7-00")
    recorder.request()
    recorder.log("asked")
    exit(Int32(drawn.withLock { $0 }))
  }
}

/// On Linux each number is asked of the kernel, while the server's caller waits: a line in a span goes by its trace's
/// sampling and has none drawn.
@Test func aRequestsLinesAreDrawnNoNumber() {
  let draws = Draws([0])
  let recorder = makeRecorder(settings(rate: 1), draws: draws)
  recorder.request {
    recorder.log("asked", in: $0)
    recorder.log("answered", in: $0)
  }
  #expect(draws.count == 1, "the root's alone")
  recorder.log("idle")
  #expect(draws.count == 2, "and one for a line in no span")
}

/// A trace that begins here is drawn for as one a caller names is.
@Test func aTraceThatBeginsHereIsSampledByItsDraw() {
  let recorder = makeRecorder(settings(rate: 0.5), draws: Draws([0.499, 0.5]))
  for name in ["first", "second", "third", "fourth"] {
    recorder.request(name)
  }
  #expect(recorder.sent().parts.flatMap(\.spans).map(\.name) == ["first", "third"])
}

/// One trace over several servers is whole or absent, each part of it at the rate of the first: what each would draw for
/// itself says the opposite.
@Test(arguments: [true, false])
func aServerFollowsTheEntryOfTheServerBeforeItInTheSampleAndOutOfIt(isSampled: Bool) {
  let origins = [
    API.OriginRates(service: shop, rates: [0.25]),
    API.OriginRates(service: "billing", rates: [0.75]),
  ]
  let first = makeRecorder(settings(rate: 0.25, origins: origins), draw: isSampled ? 0.249 : 0.25)
  let later = [0.75, 0.75].map {
    makeRecorder(settings(rate: $0, origins: origins), draw: isSampled ? 0.999 : 0)
  }
  let servers = [first] + later
  var headers = ["traceparent": "00-\(callersTrace)-00f067aa0ba902b7-\(isSampled ? "00" : "01")"]
  var spans: [VigilSpan] = []
  for server in servers {
    let tracer = VigilTracer(recorder: server)
    let span = tracer.startSpan("GET /cart", context: extracted(headers, by: tracer))
    spans.append(span)
    headers = injected(span.context, by: tracer)
    #expect(headers["traceparent"]?.hasSuffix(isSampled ? "-01" : "-00") == true)
    #expect(headers["tracestate"] == "vigil=s:shop-api;r:0.25")
  }
  for span in spans {
    span.end()
  }
  for server in servers {
    let parts = server.sent().parts
    #expect(parts.map(\.sampledAt) == (isSampled ? [0.25] : []))
    #expect(parts.map(\.origin) == (isSampled ? [shop] : []))
    #expect(parts.map(\.traceID) == (isSampled ? [callersTrace] : []))
  }
}

/// A caller of another vendor's may make two requests of one trace at once, and a service that keeps no `tracestate` may
/// call back: each drawn for by itself would leave a trace with a part missing.
@Test func requestsOfOneTraceAtTheSameTimeAreSampledAlike() {
  let draws = Draws([0.1, 0.9, 0.9, 0.9, 0.1])
  let recorder = makeRecorder(settings(rate: 0.5), draws: draws)
  let tracer = VigilTracer(recorder: recorder)
  func begin(_ name: String) -> VigilSpan {
    let headers = ["traceparent": "00-\(callersTrace)-00f067aa0ba902b7-00"]
    return tracer.startSpan(name, context: extracted(headers, by: tracer))
  }
  func sent() -> [String] { recorder.sent().parts.flatMap(\.spans).map(\.name) }
  let first = begin("first")
  let second = begin("second")
  first.end()
  // the first is over, and the trace runs on in the second
  let third = begin("third")
  second.end()
  third.end()
  #expect(sent() == ["first", "second", "third"])

  // none of it runs here any more
  let fourth = begin("fourth")
  let fifth = begin("fifth")
  fifth.end()
  fourth.end()
  #expect(sent().isEmpty)
  #expect(recorder.with { recording, _ in recording.running.count } == 0)
}

/// Only the end of a request ends it, and none of the spans inside it.
@Test func aRequestIsFollowedAfterASpanInsideItEnded() {
  let recorder = makeRecorder(settings(rate: 0.5), draws: Draws([0.1, 0.9]))
  let tracer = VigilTracer(recorder: recorder)
  let caller = "00-\(callersTrace)-00f067aa0ba902b7-00"
  recorder.request("first", traceparent: caller) { request in
    tracer.startSpan("SELECT cart", context: request).end()
    recorder.request("second", traceparent: caller)
  }
  #expect(
    recorder.sent().parts.map { Set($0.spans.map(\.name)) }
      == [["second"], ["first", "SELECT cart"]])
}

/// The server before it decided for all of the trace that it reaches, whatever another request of it was decided here.
@Test func anEntryIsFollowedBeforeARequestThatRuns() {
  let recorder = makeRecorder(
    settings(rate: 0.5, origins: [API.OriginRates(service: "android", rates: [0.25])]),
    draws: Draws([0.9, 0.1, 0.1]))
  recorder.request("first", traceparent: "00-\(callersTrace)-00f067aa0ba902b7-00") { _ in
    recorder.request(
      "carried", traceparent: "00-\(callersTrace)-00f067aa0ba902b7-01",
      tracestate: "vigil=s:android;r:0.25")
    let sent = recorder.sent().parts
    #expect(sent.map(\.sampledAt) == [0.25])
    #expect(sent.map(\.origin) == ["android"])
    // the first one's is followed still
    recorder.request("third", traceparent: "00-\(callersTrace)-00f067aa0ba902b7-00")
  }
  #expect(recorder.sent().isEmpty)
}

/// A client may name one trace for all it asks, and its requests never cease to overlap: all of them would go by the first
/// one's draw, and be nothing or, each at its weight, far more than there were.
@Test func overlappingRequestsOfOneTraceAreDrawnForAgainOnceATraceIsHeldNoLonger() {
  let clock = Clock()
  // of each ten the first is drawn into the sample and out of it in turn, and the nine after it the other way
  let draws = Draws((0..<40).map { ($0 / 10 % 2 == 0) == ($0 % 10 == 0) ? 0.2 : 0.8 })
  let recorder = makeRecorder(settings(rate: 0.5), clock: clock, draws: draws)
  // ten for each time that a trace is held, each begun before the one before it ends
  let sampled = overlapping(recorder, clock, count: 40, every: maxHeldTrace / 10).map {
    $0.sampledAt != nil
  }
  #expect(
    sampled == [0, 1, 2, 3].flatMap { Array(repeating: $0 % 2 == 0, count: 10) },
    "each ten by the draw of its first")
  #expect(recorder.with { recording, _ in recording.running.count } == 0)
}

/// With no settings it has no rate, and what follows it is in no estimate: a server is started anew at each deploy.
@Test func aRequestBegunBeforeTheSettingsDecidesForItsTraceNoLongerThanATraceIsHeld() {
  let clock = Clock()
  let recorder = makeRecorder(nil, clock: clock, draw: 0.2)
  let rates = overlapping(
    recorder, clock, count: 12, every: maxHeldTrace / 10,
    afterTheFirst: { recorder.with { $0.take(settings(rate: 0.5), at: $1) } }
  ).map(\.sampledAt)
  #expect(rates == Array(repeating: nil, count: 10) + [0.5, 0.5])
}

/// The samplings of `count` requests of one trace, `every` so long, each ended after the next has begun.
private func overlapping(
  _ recorder: Recorder, _ clock: Clock, count: Int, every: Duration,
  afterTheFirst: () -> Void = {}
) -> [Sampling] {
  let tracer = VigilTracer(recorder: recorder)
  let headers = ["traceparent": "00-\(callersTrace)-00f067aa0ba902b7-00"]
  var samplings: [Sampling] = []
  var running: VigilSpan?
  for n in 0..<count {
    let begun = tracer.startSpan("GET /cart", context: extracted(headers, by: tracer))
    running?.end()
    running = begun
    if let sampling = begun.context.localSpan?.sampling { samplings.append(sampling) }
    if n == 0 { afterTheFirst() }
    clock.advance(by: every)
  }
  running?.end()
  return samplings
}

/// A server that runs on after the last send keeps nothing of what it is asked then either.
@Test func aRequestEndedAfterTheLastSendKeepsNothingOfItsTrace() {
  let recorder = makeRecorder(settings(rate: 1))
  recorder.request { _ in _ = recorder.with { $0.close(at: $1) } }
  #expect(recorder.with { recording, _ in recording.running.count } == 0)
}

/// One that began here, and comes back without vigil's entry, is the same trace.
@Test func aTraceThatComesBackWithoutItsEntryIsSampledAsItWas() throws {
  let recorder = makeRecorder(settings(rate: 0.5), draws: Draws([0.1, 0.9]))
  let tracer = VigilTracer(recorder: recorder)
  let span = tracer.startSpan("GET /cart", context: .topLevel)
  let traceparent = try #require(injected(span.context, by: tracer)["traceparent"])
  recorder.request("GET /price", traceparent: traceparent)
  span.end()
  #expect(
    recorder.sent().parts.flatMap(\.spans).map(\.name) == ["GET /price", "GET /cart"])
}

/// Settings that come between two requests of one trace make no part of it sampled, where the other could not be.
@Test func aTraceBegunBeforeTheSettingsStaysOutsideTheSample() {
  let recorder = makeRecorder(nil, draw: 0)
  let caller = "00-\(callersTrace)-00f067aa0ba902b7-00"
  recorder.request("first", traceparent: caller) { _ in
    recorder.with { $0.take(settings(rate: 1), at: $1) }
    recorder.request("second", traceparent: caller)
  }
  #expect(recorder.sent().isEmpty)
  recorder.request("third", traceparent: caller)
  #expect(recorder.sent().parts.flatMap(\.spans).map(\.name) == ["third"])
}

/// Memory does not follow the spans a library never ends, and the next request of such a trace is drawn for.
@Test func aRequestNeverEndedKeepsNothingOfItsTrace() {
  let recorder = makeRecorder(settings(rate: 0.5), draws: Draws([0.9, 0.1]))
  let tracer = VigilTracer(recorder: recorder)
  let headers = ["traceparent": "00-\(callersTrace)-00f067aa0ba902b7-00"]
  _ = tracer.startSpan("lost", context: extracted(headers, by: tracer))
  #expect(recorder.with { recording, _ in recording.running.count } == 0)
  recorder.request("next", traceparent: headers["traceparent"])
  #expect(recorder.sent().parts.flatMap(\.spans).map(\.name) == ["next"])
}

/// The app's flag is followed at the app's rate, sampled or not, whatever the server's own rate would say.
@Test func anAppsTraceIsFollowedAtItsOwnRate() throws {
  let recorder = makeRecorder(
    settings(rate: 1, origins: [API.OriginRates(service: "android", rates: [0.1, 0.25])]))
  recorder.request(
    traceparent: "00-\(callersTrace)-00f067aa0ba902b7-01", tracestate: "vigil=s:android;r:0.25")
  let part = try #require(recorder.sent().parts.first)
  #expect(part.origin == "android")
  #expect(part.sampledAt == 0.25)
  #expect(part.traceID == callersTrace)
  #expect(part.spans.map(\.parent) == [.remote(API.ParentSpan(spanID: "00f067aa0ba902b7"))])

  let unsampled = "00-\(callersTrace)-00f067aa0ba902b7-00"
  recorder.request(traceparent: unsampled, tracestate: "vigil=s:android;r:0.25")
  #expect(recorder.sent().isEmpty)
  recorder.request(traceparent: unsampled, tracestate: "vigil=s:android;r:0.25", failed: true)
  let problem = try #require(recorder.sent().parts.first)
  #expect(problem.origin == "android")
  #expect(problem.sampledAt == nil)
}

/// Any caller can send headers: a forged rate would be a forged weight.
@Test func aCarriedRateNoAppHasIsDecidedByTheServer() throws {
  let recorder = makeRecorder(
    settings(rate: 0.75, origins: [API.OriginRates(service: "android", rates: [0.25])]), draw: 0.5)
  for forged in [
    "vigil=s:android;r:0.000001", "vigil=s:ios;r:0.25", "vigil=s:android;r:nan", "vigil=s:android",
    "vigil=",
  ] {
    // the flag of a trace not followed says nothing either way
    for flag in ["00", "01"] {
      recorder.request(
        traceparent: "00-\(callersTrace)-00f067aa0ba902b7-\(flag)", tracestate: forged)
      let part = try #require(recorder.sent().parts.first, "\(forged) \(flag)")
      #expect(part.origin == shop)
      #expect(part.sampledAt == 0.75)
      #expect(part.traceID == callersTrace, "its id is kept")
    }
  }
}

@Test func aFlagWithoutVigilsEntryIsDecidedByTheServer() throws {
  let flagged = "00-\(callersTrace)-00f067aa0ba902b7-01"
  let outside = makeRecorder(settings(rate: 0.5), draw: 0.5)
  outside.request(traceparent: flagged)
  outside.request(traceparent: flagged, tracestate: "rojo=00f067aa0ba902b7")
  #expect(outside.sent().isEmpty)
  let sampled = makeRecorder(settings(rate: 0.5), draw: 0.499)
  sampled.request(traceparent: "00-\(callersTrace)-00f067aa0ba902b7-00")
  let part = try #require(sampled.sent().parts.first)
  #expect(part.origin == shop)
  #expect(part.sampledAt == 0.5)
}

/// What a server calls is told the sampling decided, so a trace is sampled once however many servers it reaches.
@Test func aTraceGoesOnWithTheSamplingDecidedForIt() {
  let origins = [
    API.OriginRates(service: shop, rates: [0.75]),
    API.OriginRates(service: "billing", rates: [0.25]),
  ]
  let shopTracer = VigilTracer(
    recorder: makeRecorder(settings(rate: 0.75, origins: origins), draw: 0.5))
  let billing = makeRecorder(settings(rate: 0.25, origins: origins))
  let headers = [
    "traceparent": "00-\(callersTrace)-00f067aa0ba902b7-00", "tracestate": "rojo=1,congo=2",
  ]
  let span = shopTracer.startSpan("GET /cart", context: extracted(headers, by: shopTracer))
  let onward = injected(span.context, by: shopTracer)
  #expect(onward["traceparent"] == "00-\(callersTrace)-\(span.context.localSpan?.spanID ?? "")-01")
  #expect(onward["tracestate"] == "vigil=s:shop-api;r:0.75,rojo=1,congo=2")
  billing.request(traceparent: onward["traceparent"], tracestate: onward["tracestate"])
  #expect(billing.sent().parts.map(\.origin) == [shop])
  span.end()
}

/// A request made in a span inside the server's own, as a query's is, carries what the caller's other vendors wrote.
@Test func aCallersEntriesGoOnFromASpanInsideTheRequests() {
  let tracer = VigilTracer(recorder: makeRecorder(settings(rate: 1)))
  let headers = ["traceparent": "00-\(callersTrace)-00f067aa0ba902b7-00", "tracestate": "rojo=1"]
  let request = tracer.startSpan("GET /cart", context: extracted(headers, by: tracer))
  let query = tracer.startSpan("SELECT cart", context: request.context)
  #expect(injected(query.context, by: tracer)["tracestate"] == "vigil=s:shop-api;r:1,rojo=1")
  query.end()
  request.end()
}

/// A caller may send as much as its own server takes, and every request made for it would carry it all.
@Test func aCallersEntriesGoOnWithinTheRecommendationsBounds() throws {
  let tracer = VigilTracer(recorder: makeRecorder(settings(rate: 1)))
  func onward(_ tracestate: String) throws -> [String] {
    let headers = [
      "traceparent": "00-\(callersTrace)-00f067aa0ba902b7-00", "tracestate": tracestate,
    ]
    let request = extracted(headers, by: tracer)
    let span = tracer.startSpan("GET /cart", context: request)
    defer { span.end() }
    // one passed on in no span of this server's is held to the same
    let passed = injected(request, by: tracer)["tracestate"] ?? ""
    #expect(passed.utf8.count <= maxTracestateBytes)
    #expect(passed.split(separator: ",").count <= maxEntries)
    let header = try #require(injected(span.context, by: tracer)["tracestate"])
    #expect(header.utf8.count <= maxTracestateBytes)
    return header.split(separator: ",").map(String.init)
  }
  let own = "vigil=s:shop-api;r:1"
  let short = (0..<40).map { "k\($0)=1" }
  #expect(try onward(short.joined(separator: ",")) == [own] + short.prefix(maxEntries - 1))
  let long = (0..<40).map { "k\($0)=" + String(repeating: "x", count: 100) }
  let kept = try onward(long.joined(separator: ","))
  #expect(kept == [own] + long.prefix(4), "whole entries, the last written first")
  // one over 128 characters goes before any other, wherever it stands, and only where some must go
  let big = "big=" + String(repeating: "x", count: 60_000)
  #expect(try onward("a=1,\(big),k=1") == [own, "a=1", "k=1"])
  let large = (0..<3).map { "l\($0)=" + String(repeating: "x", count: 126) }
  #expect(
    try onward("a=1," + large.joined(separator: ",") + ",k=1") == [own, "a=1"] + large + ["k=1"])
  #expect(
    try onward((large + [long[0], "k=1"]).joined(separator: ",")) == [own] + large.prefix(2)
      + [long[0], "k=1"])
}

/// Where a caller's `tracestate` holds a run of marks, each beside an entry of vigil's that a rate held here is of.
enum MarkedPlace: String, CaseIterable, CustomTestStringConvertible {
  case serviceOfVigilsEntry, key, valueOfAnotherEntry

  var tracestate: String {
    switch self {
    case .serviceOfVigilsEntry: "vigil=s:\(marked("shop-api"));r:0.25"
    case .key: "\(marked("v"))=1,vigil=s:android;r:0.25"
    case .valueOfAnotherEntry: "rojo=\(marked("1")),vigil=s:android;r:0.25"
    }
  }

  var testDescription: String { rawValue }
}

/// A tracing middleware hands over the headers of any request, before any sign-in, and the sampling is decided by them
/// while every logger call and every span's end waits. A `tracestate` with a byte that the W3C recommendation allows in
/// none is as one that did not come.
@Test(arguments: MarkedPlace.allCases)
func aTracestateOfMarksTakesNoTimeAndIsNone(_ place: MarkedPlace) throws {
  let services = [shop, "android", "ios", "billing", "stock", "mail"]
  let recorder = makeRecorder(
    settings(rate: 1, origins: services.map { API.OriginRates(service: $0, rates: [0.25, 1]) }))
  let tracer = VigilTracer(recorder: recorder)
  let headers = [
    "traceparent": "00-\(callersTrace)-00f067aa0ba902b7-00", "tracestate": place.tracestate,
  ]
  var onward: [String?] = []
  let taken = processorTime {
    let request = extracted(headers, by: tracer)
    onward.append(injected(request, by: tracer)["tracestate"])
    let span = tracer.startSpan("GET /cart", context: request)
    onward.append(injected(span.context, by: tracer)["tracestate"])
    span.end()
  }
  // far over what reading its bytes once takes, and far under one comparison of it as a String
  #expect(taken < .milliseconds(50))
  #expect(onward == [nil, "vigil=s:shop-api;r:1"])
  let part = try #require(recorder.sent().parts.first)
  #expect(part.origin == shop)
  #expect(part.sampledAt == 1)
  #expect(part.traceID == callersTrace)
}

/// They are taken and asked while every logger call waits, as a caller's headers are, and the threshold at each such call.
@Test func anAnswersNamesOfMarksTakeNoTime() {
  let recorder = makeRecorder(nil, draw: 0)
  let answer = settings(
    // of a known word with its marks behind it a comparison ends at once
    rate: 1, threshold: API.ServerSeverity(rawValue: marked("i")),
    budgets: [API.ServerBudget(operation: marked("GET /cart"), milliseconds: 1)],
    origins: [API.OriginRates(service: marked("android"), rates: [0.25])])
  let taken = processorTime {
    recorder.with { $0.take(answer, at: $1) }
    recorder.request(
      traceparent: "00-\(callersTrace)-00f067aa0ba902b7-00", tracestate: "vigil=s:android;r:0.25")
    recorder.log("slow", .warn)
    recorder.log("no stock", .error)
  }
  // far over what a look at the names' bytes takes, and far under one hash or comparison of such a String
  #expect(taken < .milliseconds(50))
  let sent = recorder.sent()
  #expect(sent.parts.map(\.origin) == [shop])
  #expect(sent.loose.map(\.errorSite?.line) == [nil, 1], "a threshold of no known word is `error`")
}

/// What is kept of a caller's `tracestate`, and what is none of it.
@Test func aCallersTracestateIsReadByTheRecommendationsBytesAndWithinABound() {
  func read(_ tracestate: String) -> RemoteSpan {
    RemoteSpan(
      traceparent: TraceParent(traceID: callersTrace, spanID: "00f067aa0ba902b7", isSampled: true),
      tracestate: tracestate)
  }
  let android = VigilEntry(service: "android", rate: 0.25)
  // the recommendation has spaces and tabs around an entry, and empty entries
  let spaced = read("rojo=1 \t,, \t vigil=s:android;r:0.25\t,congo=2 3")
  #expect(spaced.entry == android)
  #expect(spaced.otherEntries == ["rojo=1", "congo=2 3"])
  for none in [
    "", " ,\t,", "rojo=1\t2,vigil=s:android;r:0.25", "rojo=1\n,vigil=s:android;r:0.25",
    "rojo=\u{7F},vigil=s:android;r:0.25", "rojo=é,vigil=s:android;r:0.25",
    "vigil=s:android;r:0.25," + String(repeating: "x", count: maxReadTracestateBytes),
  ] {
    let caller = read(none)
    #expect(caller.entry == nil, "\(none.prefix(60))")
    #expect(caller.otherEntries == [], "\(none.prefix(60))")
    #expect(caller.onward == nil, "\(none.prefix(60))")
  }
  // a service of no name vigil gives is no service's, and the entry behind it is read
  let longest = String(repeating: "a", count: maxNameLength)
  #expect(read("vigil=s:\(longest);r:1").entry?.service == longest)
  for service in ["", "Shop", "1shop", "shop api", longest + "a"] {
    #expect(read("vigil=s:\(service);r:0.25").entry == nil, "\(service)")
    #expect(read("vigil=s:\(service);r:0.25,vigil=s:android;r:0.25").entry == android)
  }
  // as many as are written on are kept, however many came
  let many = read(String(repeating: "k=1,", count: maxReadTracestateBytes / 4))
  #expect(many.otherEntries.count == maxEntries)
  #expect(many.onward?.utf8.count == maxEntries * 4 - 1)
}

/// A server that began no span of its own leaves `traceparent` as it came, and with it all of `tracestate`, by the W3C
/// recommendation: vigil's entry keeps its place, and one it cannot read goes on.
@Test func aRequestPassedOnInNoSpanKeepsItsTracestateAsItCame() {
  let tracer = VigilTracer(recorder: makeRecorder(settings(rate: 1)))
  func passedOn(_ tracestate: String) -> String? {
    let headers = [
      "traceparent": "00-\(callersTrace)-00f067aa0ba902b7-01", "tracestate": tracestate,
    ]
    let passed = injected(extracted(headers, by: tracer), by: tracer)
    #expect(passed["traceparent"] == headers["traceparent"])
    return passed["tracestate"]
  }
  for whole in ["rojo=1, vigil=s:android;r:0.25,congo=2", "congo=2,vigil=later"] {
    #expect(passedOn(whole) == whole)
  }
  #expect(passedOn("") == nil)
  let big = "vigil=" + String(repeating: "x", count: 600)
  #expect(passedOn("rojo=1, \(big),congo=2") == "rojo=1,congo=2")
}

/// With no settings no rate was set: nothing is claimed as sampled, and the headers name none.
@Test func aProcessWithNoSettingsSendsItsProblemsAlone() throws {
  let clock = Clock()
  let recorder = makeRecorder(nil, clock: clock, draw: 0)
  let tracer = VigilTracer(recorder: recorder)
  let entry = "vigil=s:android;r:1"
  recorder.request(traceparent: "00-\(callersTrace)-00f067aa0ba902b7-01", tracestate: entry) {
    let onward = injected($0, by: tracer)
    #expect(onward["traceparent"]?.hasSuffix("-00") == true)
    #expect(onward["tracestate"] == nil)
  }
  recorder.log("asked")
  #expect(recorder.sent().isEmpty)
  recorder.request(failed: true)
  let part = try #require(recorder.sent().parts.first)
  #expect(part.sampledAt == nil)
  #expect(part.origin == shop)

  // settings too old to go by are none: vigil may have dropped the rate they hold
  recorder.with { $0.take(settings(rate: 1), at: $1) }
  clock.advance(by: rateHeldFor)
  recorder.request()
  #expect(recorder.sent().parts.count == 1)
  clock.advance(by: .seconds(1))
  recorder.request()
  #expect(recorder.sent().isEmpty)
}

/// Only what the W3C recommendation has a receiver read.
@Test func aTraceparentOfAnotherShapeBeginsATrace() {
  let good = "00-\(callersTrace)-00f067aa0ba902b7-01"
  #expect(
    TraceParent(good)
      == TraceParent(traceID: callersTrace, spanID: "00f067aa0ba902b7", isSampled: true))
  #expect(TraceParent(good)?.header == good)
  #expect(TraceParent("cc-\(callersTrace)-00f067aa0ba902b7-01-later")?.isSampled == true)
  #expect(TraceParent("00-\(callersTrace)-00f067aa0ba902b7-03")?.isSampled == true)
  #expect(TraceParent("00-\(callersTrace)-00f067aa0ba902b7-02")?.isSampled == false)
  for bad in [
    "", "00", "\(good)-later", "ff-\(callersTrace)-00f067aa0ba902b7-01",
    "00-\(callersTrace.dropLast())-00f067aa0ba902b7-01", "00-\(callersTrace)0-00f067aa0ba902b7-01",
    "00-\(String(repeating: "0", count: 32))-00f067aa0ba902b7-01",
    "00-\(callersTrace)-0000000000000000-01", "00-\(callersTrace)-00F067AA0BA902B7-01",
    "00-\(callersTrace)-00f067aa0ba902b7-0x",
  ] {
    #expect(TraceParent(bad) == nil, "\(bad)")
  }
}

/// It is read before any sign-in, as a `tracestate` is, and is as long as the caller made it.
@Test func aLongTraceparentTakesNoTime() {
  let good = "cc-\(callersTrace)-00f067aa0ba902b7-01"
  var read: [TraceParent?] = []
  let taken = processorTime {
    read = [marked(""), "\(good)\(marked(""))", "\(good)-\(marked(""))"].map { TraceParent($0) }
  }
  // far over what the header's first bytes take, and far under one pass over the marks by Characters
  #expect(taken < .milliseconds(50))
  #expect(read.map { $0?.traceID } == [nil, nil, callersTrace])
}

/// sdk/testdata/sampling.json, which Python wrote apart from every SDK.
@Test func aRateIsWrittenAsTheAppsSDKsWriteIt() throws {
  struct Vectors: Decodable {
    struct RateText: Decodable {
      var rate: Double
      var text: String
    }
    var rateTexts: [RateText]
  }
  let file = URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "../../../testdata/sampling.json")
  let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
  #expect(!vectors.rateTexts.isEmpty)
  for vector in vectors.rateTexts {
    #expect(rateText(vector.rate) == vector.text)
    let entry = VigilEntry(service: "ios", rate: vector.rate)
    #expect(entry.text == "vigil=s:ios;r:\(vector.text)")
    let caller = RemoteSpan(
      traceparent: TraceParent(traceID: callersTrace, spanID: "00f067aa0ba902b7", isSampled: true),
      tracestate: "a=1, \(entry.text),b=2")
    #expect(caller.entry == entry)
    #expect(caller.otherEntries == ["a=1", "b=2"])
  }
}

@Test func anIdIsRandomHexOfItsLength() {
  // of 300 words one in 16 begins with a zero, which is no digit less
  let traceIDs = (0..<100).map { _ in randomID(words: 2) }
  let spanIDs = (0..<100).map { _ in randomID(words: 1) }
  #expect(Set(traceIDs + spanIDs).count == 200)
  for (traceID, spanID) in zip(traceIDs, spanIDs) {
    #expect(TraceParent("00-\(traceID)-\(spanID)-00") != nil, "\(traceID) \(spanID)")
  }
}
