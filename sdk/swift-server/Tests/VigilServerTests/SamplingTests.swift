import Foundation
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

/// By the trace id's first 8 bytes alone, the same on every server that holds the same rate, and none sampled at a rate
/// its fraction is not under.
@Test func aTraceIsSampledAlikeOnEveryServer() {
  let cases: [(traceID: String, fraction: Double)] = [
    ("00000000000000008000000000000000", 0),
    ("40000000000000000000000000000001", 0.25),
    (halfTrace, 0.5),
    ("c0000000000000000000000000000001", 0.75),
    ("ff000000000000000000000000000000", 0.99609375),
    // of the 64 bits a Double holds 53, and a rate of 1 samples this one too
    ("ffffffffffffffffffffffffffffffff", 1.0.nextDown),
  ]
  for (traceID, expected) in cases {
    #expect(fraction(ofTrace: traceID) == expected)
    for rate in [0.25, 0.5, 0.50001, 1] {
      let held = HeldSettings(settings(rate: rate), answeredAt: .now)
      let sampled = ["shop-api", "billing"].map {
        sampling(traceID: traceID, carried: nil, isFlagged: false, service: $0, settings: held)
      }
      #expect(
        sampled == [
          Sampling(origin: "shop-api", rate: rate, isSampled: expected < rate),
          Sampling(origin: "billing", rate: rate, isSampled: expected < rate),
        ], "\(traceID) at \(rate)")
    }
  }
}

/// The app's flag is followed at the app's rate, sampled or not, whatever the server's own rate would say.
@Test func anAppsTraceIsFollowedAtItsOwnRate() throws {
  let recorder = makeRecorder(
    settings(rate: 1, origins: [API.OriginRates(service: "android", rates: [0.1, 0.25])]))
  recorder.request(
    traceparent: "00-\(halfTrace)-00f067aa0ba902b7-01", tracestate: "vigil=s:android;r:0.25")
  let part = try #require(recorder.sent().parts.first)
  #expect(part.origin == "android")
  #expect(part.sampledAt == 0.25)
  #expect(part.traceID == halfTrace)
  #expect(part.spans.map(\.parent) == [.remote(API.ParentSpan(spanID: "00f067aa0ba902b7"))])

  let unsampled = "00-\(halfTrace)-00f067aa0ba902b7-00"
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
    settings(rate: 0.75, origins: [API.OriginRates(service: "android", rates: [0.25])]))
  for forged in [
    "vigil=s:android;r:0.000001", "vigil=s:ios;r:0.25", "vigil=s:android;r:nan", "vigil=s:android",
    "vigil=",
  ] {
    // the flag of a trace not followed says nothing either way
    for flag in ["00", "01"] {
      recorder.request(
        traceparent: "00-\(halfTrace)-00f067aa0ba902b7-\(flag)", tracestate: forged)
      let part = try #require(recorder.sent().parts.first, "\(forged) \(flag)")
      #expect(part.origin == shop)
      #expect(part.sampledAt == 0.75)
      #expect(part.traceID == halfTrace, "its id is kept")
    }
  }
}

@Test func aFlagWithoutVigilsEntryIsDecidedByTheServer() throws {
  let recorder = makeRecorder(settings(rate: 0.5))
  let flagged = "00-\(halfTrace)-00f067aa0ba902b7-01"
  recorder.request(traceparent: flagged)
  recorder.request(traceparent: flagged, tracestate: "rojo=00f067aa0ba902b7")
  #expect(recorder.sent().isEmpty, "at half the traces, one at a half is outside the sample")
  recorder.request(traceparent: "00-40000000000000000000000000000001-00f067aa0ba902b7-00")
  let part = try #require(recorder.sent().parts.first)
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
    recorder: makeRecorder(settings(rate: 0.75, origins: origins)))
  let billing = makeRecorder(settings(rate: 0.25, origins: origins))
  let headers = [
    "traceparent": "00-\(halfTrace)-00f067aa0ba902b7-00", "tracestate": "rojo=1,congo=2",
  ]
  let span = shopTracer.startSpan("GET /cart", context: extracted(headers, by: shopTracer))
  let onward = injected(span.context, by: shopTracer)
  #expect(onward["traceparent"] == "00-\(halfTrace)-\(span.context.localSpan?.spanID ?? "")-01")
  #expect(onward["tracestate"] == "vigil=s:shop-api;r:0.75,rojo=1,congo=2")
  billing.request(traceparent: onward["traceparent"], tracestate: onward["tracestate"])
  #expect(billing.sent().parts.map(\.origin) == [shop])
  span.end()
}

/// A request made in a span inside the server's own, as a query's is, carries what the caller's other vendors wrote.
@Test func aCallersEntriesGoOnFromASpanInsideTheRequests() {
  let tracer = VigilTracer(recorder: makeRecorder(settings(rate: 1)))
  let headers = ["traceparent": "00-\(halfTrace)-00f067aa0ba902b7-00", "tracestate": "rojo=1"]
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
    let headers = ["traceparent": "00-\(halfTrace)-00f067aa0ba902b7-00", "tracestate": tracestate]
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

/// A server that began no span of its own leaves `traceparent` as it came, and with it all of `tracestate`, by the W3C
/// recommendation: vigil's entry keeps its place, and one it cannot read goes on.
@Test func aRequestPassedOnInNoSpanKeepsItsTracestateAsItCame() {
  let tracer = VigilTracer(recorder: makeRecorder(settings(rate: 1)))
  func passedOn(_ tracestate: String) -> String? {
    let headers = ["traceparent": "00-\(halfTrace)-00f067aa0ba902b7-01", "tracestate": tracestate]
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
  recorder.request(traceparent: "00-\(halfTrace)-00f067aa0ba902b7-01", tracestate: entry) {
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
  let good = "00-\(halfTrace)-00f067aa0ba902b7-01"
  #expect(
    TraceParent(good)
      == TraceParent(traceID: halfTrace, spanID: "00f067aa0ba902b7", isSampled: true))
  #expect(TraceParent(good)?.header == good)
  #expect(TraceParent("cc-\(halfTrace)-00f067aa0ba902b7-01-later")?.isSampled == true)
  #expect(TraceParent("00-\(halfTrace)-00f067aa0ba902b7-03")?.isSampled == true)
  #expect(TraceParent("00-\(halfTrace)-00f067aa0ba902b7-02")?.isSampled == false)
  for bad in [
    "", "00", "\(good)-later", "ff-\(halfTrace)-00f067aa0ba902b7-01",
    "00-\(halfTrace.dropLast())-00f067aa0ba902b7-01", "00-\(halfTrace)0-00f067aa0ba902b7-01",
    "00-\(String(repeating: "0", count: 32))-00f067aa0ba902b7-01",
    "00-\(halfTrace)-0000000000000000-01", "00-\(halfTrace)-00F067AA0BA902B7-01",
    "00-\(halfTrace)-00f067aa0ba902b7-0x",
  ] {
    #expect(TraceParent(bad) == nil, "\(bad)")
  }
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
    #expect(VigilEntry.split("a=1, \(entry.text),b=2").vigil == entry)
    #expect(VigilEntry.split("a=1, \(entry.text),b=2").others == ["a=1", "b=2"])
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
