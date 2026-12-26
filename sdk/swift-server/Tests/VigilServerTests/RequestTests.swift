import Foundation
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

/// What is sent of a span of `kind` that `attributes` were put on.
private func sent(
  _ name: String, ofKind kind: SpanKind = .server, _ attributes: SpanAttributes
) throws -> API.ServerOperation {
  let recorder = makeRecorder()
  let span = VigilTracer(recorder: recorder).startSpan(name, context: .topLevel, ofKind: kind)
  span.attributes = attributes
  span.end()
  return try #require(recorder.sent().operations.first)
}

/// As Hummingbird's `TracingMiddleware` and a database's library write them. A request's query may hold a token, its
/// caller's address is a person's, and a header or a statement may hold either: none of the values leaves the process.
@Test func noAttributeOfASpanIsSent() throws {
  let attributes: SpanAttributes = [
    "http.request.method": "GET", "url.path": "/orders/k3yword", "url.query": "coupon=k3yword",
    "client.address": "k3yword", "user_agent.original": "k3yword",
    "http.request.header.cookie": "k3yword", "db.query.text": "SELECT 'k3yword'",
    "db.connection_string": "k3yword", "k3yword": 1, "http.route": "/orders",
    "http.response.status_code": 500,
  ]
  for kind in [SpanKind.server, .consumer, .internal] {
    let recorder = makeRecorder()
    let span = VigilTracer(recorder: recorder).startSpan(
      "/orders", context: .topLevel, ofKind: kind)
    span.attributes = attributes
    span.addEvent(SpanEvent(name: "k3yword", attributes: attributes))
    span.setStatus(SpanStatus(code: .error, message: "k3yword"))
    span.end()
    let sent = recorder.sent()
    #expect(sent.operations.count == 1)
    let written = String(decoding: try JSONEncoder().encode(sent), as: UTF8.self)
    #expect(!written.contains("k3yword"), "\(kind): \(written)")
  }
}

/// Hummingbird names a request by its route's pattern alone.
@Test func aRequestIsNamedByItsMethodAndItsRoute() throws {
  #expect(try sent("/orders", ["http.request.method": "GET"]).name == "GET /orders")
  #expect(try sent("/orders", ["http.request.method": "POST"]).name == "POST /orders")
  #expect(try sent("/orders", ["http.method": "GET"]).name == "GET /orders", "the older name")
  #expect(try sent("", ["http.request.method": "GET"]).name == "GET unnamed")
  #expect(try sent("/orders", [:]).name == "/orders", "no method is known")
}

@Test func aNameThatSaysItsMethodStaysAsItIs() throws {
  for name in ["GET /orders", "GET", "HTTP GET route not found"] {
    #expect(try sent(name, ["http.request.method": "GET"]).name == name)
  }
  #expect(try sent("GETAWAY", ["http.request.method": "GET"]).name == "GET GETAWAY")
  #expect(try sent("GET /orders", ["http.request.method": "POST"]).name == "POST GET /orders")
}

/// Work inside a request, and a job's, are no requests of its own.
@Test func onlyARequestsSpanIsNamedByItsMethod() throws {
  for kind in [SpanKind.consumer, .internal] {
    #expect(try sent("/orders", ofKind: kind, ["http.request.method": "GET"]).name == "/orders")
  }
}

/// HTTP/2 takes any word for a method, and each name is counted apart. A route on the span does not show that the server
/// knows the word: Hummingbird writes a group's path, and `NotFound`, there before any method was matched.
@Test func aMethodACallerMadeUpMakesNoName() throws {
  for method in ["K3YWORD", "get", "_OTHER"] {
    for route in [nil, "NotFound", "/api"] {
      var attributes: SpanAttributes = ["http.request.method": .string(method)]
      attributes["http.route"] = route
      for (name, wanted) in [
        ("HTTP \(method) route not found", "HTTP route not found"),
        ("\(method) /api", "HTTP /api"), ("HTTP /api", "HTTP /api"), ("/api", "HTTP /api"),
        (method, "HTTP"), ("HTTP", "HTTP"),
      ] {
        let named = try sent(name, attributes).name
        #expect(named == wanted, "\(name) by \(method), its route \(route ?? "none")")
      }
    }
  }
  #expect(try sent("/files", ["http.request.method": "PROPFIND"]).name == "PROPFIND /files")
}

/// A method is the caller's word where the server's framework takes any, and so is the name where that says the path.
@Test func aMethodAndAPathOfMarksTakeNoTime() {
  let marks = marked("a")
  let cases: [(name: String, method: String, wanted: String)] = [
    ("/cart", marks, "HTTP /cart"), ("HTTP \(marks) /cart", marks, "HTTP /cart"),
    ("/\(marks)", "GET", "GET /a"), (marked("GET"), "GET", "GET GET"),
    ("/\(marks)", "PURGE", "HTTP /a"),
  ]
  var sent: [String] = []
  let taken = processorTime {
    for (name, method, _) in cases {
      let attributes: SpanAttributes = ["http.request.method": .string(method)]
      sent.append(operationName(name, ofKind: .server, attributes))
    }
  }
  // far over what a look at each byte takes, and far under one comparison of two such Strings
  #expect(taken < .milliseconds(50))
  for ((_, _, wanted), sent) in zip(cases, sent) {
    // by scalars, as a mark behind the name makes its last letter another Character
    #expect(sent.unicodeScalars.starts(with: wanted.unicodeScalars))
    #expect(sent.utf8.count <= maxNameBytes)
  }
}

@Test func aNamesLimitHoldsWithItsMethod() throws {
  let route = "/" + String(repeating: "é", count: maxNameBytes)
  let name = try sent(route, ["http.request.method": "DELETE"]).name
  #expect(name.hasPrefix("DELETE /éé"))
  #expect(name.utf8.count == maxNameBytes)
}

/// By the answer's status, whatever else the span says: a 4xx is a rule that said no, and a 5xx a failure of ours.
@Test(
  arguments: [
    (200, .ok, nil), (304, .ok, nil), (399, .ok, nil), (400, .refused, "http_400"),
    (404, .refused, "http_404"), (499, .refused, "http_499"), (500, .failed, "http_500"),
    (503, .failed, "http_503"),
  ] as [(Int64, API.Outcome, String?)])
func aRequestEndsAsItsAnswersStatusSays(_ status: Int64, _ outcome: API.Outcome, _ word: String?)
  throws
{
  for value in [SpanAttribute.int64(status), .int32(Int32(status))] {
    for key in ["http.response.status_code", "http.status_code"] {
      let request = try sent("/orders", [key: value])
      #expect(request.kind == .request)
      #expect(request.outcome == outcome)
      #expect(request.word == word)
      #expect(request.detail == nil)
    }
  }
}

private struct NoStock: Error, CustomStringConvertible {
  var description: String { "3 of 7 left" }
}

/// What a span of `kind` is sent as, whose work ended by `end`.
private func ended(_ kind: SpanKind, _ end: (VigilSpan) throws -> Void) throws
  -> API.ServerOperation
{
  let recorder = makeRecorder()
  // what it throws is the span's to keep
  try? VigilTracer(recorder: recorder).withSpan("/orders", context: .topLevel, ofKind: kind) {
    try end($0)
  }
  return try #require(recorder.sent().operations.first)
}

/// The type of an error says what it was, and its words may hold what a user wrote: only the first is sent.
@Test func aRequestWithNoStatusFailsByItsError() throws {
  let thrown = try ended(.server) { _ in throw NoStock() }
  #expect(thrown.outcome == .failed)
  #expect(thrown.word == "unnamed")
  #expect(thrown.detail == "NoStock")
  // a 5xx has its error's type too, and a 4xx, whose word says it, none
  let answered = try ended(.server) {
    $0.attributes["http.response.status_code"] = 500
    throw NoStock()
  }
  #expect([answered.word, answered.detail] == ["http_500", "NoStock"])
  let refused = try ended(.server) {
    $0.attributes["http.response.status_code"] = 404
    throw NoStock()
  }
  #expect([refused.word, refused.detail] == ["http_404", nil])
  #expect(try ended(.server) { _ in }.outcome == .ok)
}

@Test func anyOtherSpanIsWorkThatEndsByItsStatusAndItsError() throws {
  for kind in [SpanKind.internal, .consumer] {
    let ok = try ended(kind) { _ in }
    #expect(ok.kind == .work)
    #expect(ok.name == "/orders")
    #expect(ok.outcome == .ok)
    #expect([ok.word, ok.detail] == [nil, nil])
    let thrown = try ended(kind) { _ in throw NoStock() }
    #expect(thrown.outcome == .failed)
    #expect([thrown.word, thrown.detail] == ["unnamed", "NoStock"])
    let said = try ended(kind) { $0.setStatus(SpanStatus(code: .error, message: "3 of 7 left")) }
    #expect(said.outcome == .failed)
    #expect([said.word, said.detail] == ["unnamed", nil])
    let handled = try ended(kind) {
      $0.recordError(NoStock())
      $0.setStatus(SpanStatus(code: .ok))
    }
    #expect(handled.outcome == .ok, "an error the server handled")
    #expect([handled.word, handled.detail] == [nil, nil])
  }
}

/// A call to somewhere else is part of what it is made in, which its lines and its own calls onward are of.
@Test func aSpanOfACallElsewhereHasNoRow() throws {
  for kind in [SpanKind.client, .producer] {
    let recorder = makeRecorder()
    let tracer = VigilTracer(recorder: recorder)
    let request = tracer.startSpan("/orders", context: .topLevel, ofKind: .server)
    let call = tracer.startSpan("POST", context: request.context, ofKind: kind)
    recorder.log("no answer", .error, in: call.context)
    #expect(injected(call.context, by: tracer) == injected(request.context, by: tracer))
    call.end()
    request.end()
    let sent = recorder.sent()
    #expect(sent.operations.map(\.kind) == [.request])
    #expect(sent.errors.map(\.spanID) == sent.operations.map(\.spanID))
  }
}
