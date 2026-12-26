import Foundation
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

/// The trace goes on under the caller's id, and to vigil the server's own span is of the caller's.
@Test func aRequestIsOfItsCallersTrace() throws {
  let recorder = makeRecorder()
  let tracer = VigilTracer(recorder: recorder)
  var onward: [String: String] = [:]
  recorder.request(
    traceparent: "00-\(callersTrace)-00f067aa0ba902b7-00",
    tracestate: "rojo=1,vigil=s:android;r:0.25,congo=2"
  ) { request in
    let work = tracer.startSpan("cart.price", context: request)
    onward = injected(work.context, by: tracer)
    work.end()
  }
  let sent = recorder.sent().operations
  #expect(sent.map(\.name) == ["cart.price", "GET /cart"])
  #expect(sent.map(\.traceID) == [callersTrace, callersTrace])
  #expect(sent.map(\.parentSpanID) == [sent.last?.spanID, "00f067aa0ba902b7"])
  // the flag of a trace that is recorded, whatever the caller's said, and the other vendors' entries as they came
  #expect(onward["traceparent"] == "00-\(callersTrace)-\(sent[0].spanID)-01")
  #expect(onward["tracestate"] == "rojo=1,congo=2")
}

@Test func aRequestOfNoTraceBeginsOne() throws {
  let recorder = makeRecorder()
  let tracer = VigilTracer(recorder: recorder)
  var onward: [String: String] = [:]
  recorder.request(traceparent: "nonsense", tracestate: "rojo=1") {
    onward = injected($0, by: tracer)
  }
  let sent = try #require(recorder.sent().operations.first)
  #expect(sent.parentSpanID == nil)
  #expect(onward == ["traceparent": "00-\(sent.traceID)-\(sent.spanID)-01"])
}

/// A caller may send as much as its own server takes, and every request made for it would carry it all.
@Test func aCallersEntriesGoOnWithinTheRecommendationsBounds() throws {
  let tracer = VigilTracer(recorder: makeRecorder())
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
  let short = (0..<40).map { "k\($0)=1" }
  #expect(try onward(short.joined(separator: ",")) == Array(short.prefix(maxEntries)))
  let long = (0..<40).map { "k\($0)=" + String(repeating: "x", count: 100) }
  let kept = try onward(long.joined(separator: ","))
  #expect(kept == Array(long.prefix(4)), "whole entries, the last written first")
  // one over 128 characters goes before any other, wherever it stands, and only where some must go
  let big = "big=" + String(repeating: "x", count: 60_000)
  #expect(try onward("a=1,\(big),k=1") == ["a=1", "k=1"])
  let large = (0..<4).map { "l\($0)=" + String(repeating: "x", count: 126) }
  #expect(
    try onward("a=1," + large.joined(separator: ",") + ",k=1") == ["a=1"] + large.prefix(3) + [
      "k=1"
    ])
  #expect(
    try onward((large.prefix(3) + [long[0], "k=1"]).joined(separator: ",")) == large.prefix(3) + [
      long[0], "k=1",
    ])
}

/// Where a caller's `tracestate` holds a run of marks, each beside an entry that is a vendor's.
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

/// A tracing middleware hands over the headers of any request, before any sign-in. A `tracestate` with a byte that the W3C
/// recommendation allows in none is as one that did not come.
@Test(arguments: MarkedPlace.allCases)
func aTracestateOfMarksTakesNoTimeAndIsNone(_ place: MarkedPlace) {
  let recorder = makeRecorder()
  let tracer = VigilTracer(recorder: recorder)
  let headers = [
    "traceparent": "00-\(callersTrace)-00f067aa0ba902b7-00", "tracestate": place.tracestate,
  ]
  var onward: [String?] = []
  let taken = processorTime {
    let request = extracted(headers, by: tracer)
    onward.append(injected(request, by: tracer)["tracestate"])
    let span = tracer.startSpan("GET /cart", context: request, ofKind: .server)
    onward.append(injected(span.context, by: tracer)["tracestate"])
    span.end()
  }
  // far over what reading its bytes once takes, and far under one comparison of it as a String
  #expect(taken < .milliseconds(50))
  #expect(onward == [nil, nil])
  #expect(recorder.sent().operations.map(\.traceID) == [callersTrace])
}

/// What is kept of a caller's `tracestate`: the other vendors' entries as they came, and none of vigil's, which said how a
/// trace is sampled.
@Test func aCallersTracestateIsReadByTheRecommendationsBytesAndWithinABound() {
  func kept(_ tracestate: String) -> String? {
    RemoteSpan(
      traceparent: TraceParent(traceID: callersTrace, spanID: "00f067aa0ba902b7"),
      tracestate: tracestate
    ).tracestate
  }
  // the recommendation has spaces and tabs around an entry, and empty entries
  #expect(kept("rojo=1 \t,, \t congo=2 3") == "rojo=1 \t,, \t congo=2 3", "whole, as it came")
  #expect(kept("rojo=1 \t,, \t vigil=s:android;r:0.25\t,congo=2 3") == "rojo=1,congo=2 3")
  #expect(kept("vigilant=1,vigil=later,vigil@shop=2") == "vigilant=1,vigil@shop=2")
  for none in [
    "", " ,\t,", "vigil=s:android;r:0.25", "rojo=1\t2", "rojo=1\n,congo=2", "rojo=\u{7F}", "rojo=é",
    "rojo=1," + String(repeating: "x", count: maxReadTracestateBytes),
  ] {
    #expect(kept(none) == nil, "\(none.prefix(60))")
  }
  // as many as are written on are kept, however many came
  let many = kept(String(repeating: "k=1,", count: maxReadTracestateBytes / 4))
  #expect(many?.utf8.count == maxEntries * 4 - 1)
}

/// A server that began no span of its own passes the request on under the caller's, with no entry of vigil's either.
@Test func aRequestPassedOnInNoSpanKeepsItsCallersSpan() {
  let tracer = VigilTracer(recorder: makeRecorder())
  let headers = [
    "traceparent": "00-\(callersTrace)-00f067aa0ba902b7-01",
    "tracestate": "congo=2, rojo=1",
  ]
  #expect(injected(extracted(headers, by: tracer), by: tracer) == headers)
  var withVigils = headers
  withVigils["tracestate"] = "congo=2,vigil=s:android;r:0.25,rojo=1"
  let passed = injected(extracted(withVigils, by: tracer), by: tracer)
  #expect(passed["tracestate"] == "congo=2,rojo=1")
}

/// Only what the W3C recommendation has a receiver read.
@Test func aTraceparentOfAnotherShapeBeginsATrace() {
  let good = "00-\(callersTrace)-00f067aa0ba902b7-01"
  #expect(
    TraceParent(good) == TraceParent(traceID: callersTrace, spanID: "00f067aa0ba902b7"))
  #expect(TraceParent(good)?.header == good)
  for taken in [
    "cc-\(callersTrace)-00f067aa0ba902b7-01-later", "00-\(callersTrace)-00f067aa0ba902b7-00",
  ] {
    #expect(
      TraceParent(taken)?.header == good,
      "\(taken): vigil takes every trace, whatever its caller's flag says")
  }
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

@Test func anIdIsRandomHexOfItsLength() {
  // of 300 words one in 16 begins with a zero, which is no digit less
  let traceIDs = (0..<100).map { _ in randomID(words: 2) }
  let spanIDs = (0..<100).map { _ in randomID(words: 1) }
  #expect(Set(traceIDs + spanIDs).count == 200)
  for (traceID, spanID) in zip(traceIDs, spanIDs) {
    #expect(TraceParent("00-\(traceID)-\(spanID)-00") != nil, "\(traceID) \(spanID)")
  }
}
