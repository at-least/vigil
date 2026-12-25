import Foundation
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

private let spanKinds: [SpanKind] = [.server, .client, .producer, .consumer, .internal]

/// What is sent of a span of `kind` that `attributes` were put on.
private func sent(
  _ attributes: SpanAttributes, ofKind kind: SpanKind = .server
) throws -> [String: String] {
  let recorder = makeRecorder(settings(rate: 1))
  let span = VigilTracer(recorder: recorder).startSpan(
    "/orders", context: .topLevel, ofKind: kind)
  span.attributes = attributes
  span.end()
  let kept = try #require(recorder.sent().parts.first?.spans.first)
  return Dictionary(uniqueKeysWithValues: kept.attributes.map { ($0.key, $0.value) })
}

/// As Hummingbird's `TracingMiddleware` writes them.
@Test func aRequestIsSentWithoutItsQueryAndItsCallersAddress() throws {
  let kept = try sent([
    "http.request.method": "GET", "url.path": "/orders", "url.query": "coupon=k3yword",
    "user_agent.original": "shop-app/3", "http.request.body.size": 12,
    "net.sock.family": "inet6", "net.sock.peer.addr": "2001:db8::7", "net.sock.peer.port": 51_234,
    "http.route": "/orders", "http.response.status_code": 200, "http.response.body.size": 3,
  ])
  #expect(
    kept == [
      "http.request.method": "GET", "url.path": "/orders", "user_agent.original": "shop-app/3",
      "http.request.body.size": "12", "net.sock.family": "inet6", "http.route": "/orders",
      "http.response.status_code": "200", "http.response.body.size": "3",
    ])
}

/// The names of the conventions, present and older.
@Test(arguments: [
  "client.address", "client.port", "client.prefix", "client.mac.address",
  "client.socket.address", "client.socket.port",
  "source.address", "source.port", "source.prefix", "source.mac.address", "source.domain",
  "http.client_ip",
  // a header's name in both spellings, and as an instrumentation that lowers no case writes it
  "http.request.header.x-forwarded-for", "http.request.header.x_forwarded_for",
  "http.request.header.X-Forwarded-For", "rpc.request.header.x-forwarded-for",
  "rpc.request.metadata.x-forwarded-for", "rpc.grpc.request.metadata.x-forwarded-for",
  "rpc.connect_rpc.request.metadata.x-forwarded-for",
])
func aCallersAddressIsNotSentUnderAnyOfItsNames(_ name: String) throws {
  for kind in spanKinds {
    #expect(
      try sent([name: "192.0.2.4", "server.address": "shop"], ofKind: kind)
        == ["server.address": "shop"], "\(kind)")
  }
}

@Test(arguments: [
  "forwarded", "x-forwarded-for", "x-real-ip", "x-original-forwarded-for",
  "x-envoy-external-address", "x-cluster-client-ip", "wl-proxy-client-ip", "true-client-ip",
  "cf-connecting-ip",
  "cf-connecting-ipv6", "cf-pseudo-ipv4", "cloudfront-viewer-address", "fastly-client-ip",
  "incap-client-ip", "x-sucuri-clientip", "ali-cdn-real-ip", "eo-connecting-ip", "client-ip",
  "x-original-for",
  "x-azure-clientip", "x-azure-socketip", "x-appengine-user-ip", "do-connecting-ip",
  "fly-client-ip", "x-nf-client-connection-ip", "x-vercel-forwarded-for",
  "x-client-ip", "proxy-client-ip", "forwarded-for", "x-forwarded", "x-forwarded-client-ip",
  "x-real-port", "x-remote-ip", "x-remote-addr", "x-originating-ip",
])
func aHeaderAProxyWritesTheCallerInIsNotSent(_ header: String) throws {
  for kind in spanKinds {
    #expect(
      try sent(["http.request.header.\(header)": "192.0.2.4"], ofKind: kind).isEmpty, "\(kind)")
  }
}

/// The other end of a call the server makes is the server it called, and of a message it takes the broker; of any other
/// span it is the caller.
@Test(arguments: [
  "network.peer.address", "network.peer.port", "network.peer.prefix", "network.peer.mac.address",
  "net.peer.ip", "net.peer.name", "net.peer.port",
  "net.sock.peer.addr", "net.sock.peer.name", "net.sock.peer.port",
])
func theAddressOfAServerCalledIsSentAndACallersIsNot(_ name: String) throws {
  for kind in [SpanKind.client, .producer, .consumer] {
    #expect(try sent([name: "10.0.0.5"], ofKind: kind) == [name: "10.0.0.5"], "\(kind)")
  }
  for kind in [SpanKind.server, .internal] {
    #expect(try sent([name: "192.0.2.4"], ofKind: kind).isEmpty, "\(kind)")
  }
}

/// As AsyncHTTPClient writes a call's span: a presigned URL's signature stands in its query.
@Test func aCallIsSentWithoutItsQuery() throws {
  for kind in [SpanKind.client, .producer, .consumer, .internal] {
    #expect(
      try sent(
        [
          "server.address": "files.example", "url.path": "/a", "url.query": "sig=k3yword",
          "url.full": "https://files.example/a?sig=k3yword",
        ], ofKind: kind) == [
          "server.address": "files.example", "url.path": "/a",
          "url.full": "https://files.example/a",
        ])
  }
}

@Test(arguments: [
  "url.full", "url.original", "url.path", "http.url", "http.target",
  "http.request.header.referer", "http.request.header.hx-current-url",
  "http.request.header.hx_current_url", "http.request.header.x-original-url",
  "http.request.header.x-original-uri", "http.request.header.x-forwarded-uri",
  "http.request.header.x-envoy-original-path", "http.request.header.x-rewrite-url",
  "http.request.header.x-waws-unencoded-url", "http.request.header.x-forwarded-path",
  "http.request.header.x-original-path",
  "http.response.header.location", "http.response.header.content-location",
  "http.response.header.content_location",
  "http.response.header.hx-push-url", "http.response.header.hx-redirect",
  "http.response.header.hx-replace-url",
  "rpc.request.header.referer", "rpc.response.header.location", "rpc.response.metadata.location",
  "rpc.grpc.response.metadata.location", "rpc.connect_rpc.response.metadata.location",
])
func aURLIsCutAfterItsPath(_ name: String) throws {
  let page = "https://shop.example/orders"
  #expect(try sent([name: "\(page)?coupon=k3yword#top"]) == [name: page])
  #expect(try sent([name: "https://ann:k3yword@shop.example/orders"]) == [name: page])
  #expect(try sent([name: "/orders"]) == [name: "/orders"])
  let url = try #require(URL(string: "\(page)?coupon=k3yword"))
  #expect(try sent([name: .stringConvertible(url)]) == [name: page])
  // a header sent twice
  let both = SpanAttribute.stringArray(["\(page)/1?coupon=k3yword", "\(page)/2"])
  #expect(try sent([name: both]) == [name: #"["\#(page)/1", "\#(page)/2"]"#])
  let urls = try ["\(page)/1?coupon=k3yword", "\(page)/2"].map { try #require(URL(string: $0)) }
  #expect(
    try sent([name: .stringConvertibleArray(urls)]) == [name: #"["\#(page)/1", "\#(page)/2"]"#])
}

/// The part of a URL after its path is no more than what a caller or a sign-in writes there, and the part before the host
/// is a password's. `throughPath` is asked itself, as each case is of one text.
@Test func aURLsFragmentAndItsPasswordAreCut() {
  for (url, wanted) in [
    ("https://app.example/cb#access_token=k3yword", "https://app.example/cb"),
    ("https://app.example/cb#a?b", "https://app.example/cb"),
    ("https://app.example#k3yword", "https://app.example"),
    // a mark that combines with the scalar before it
    ("/orders?\u{301}coupon=k3yword", "/orders"), ("/cb#\u{301}k3yword", "/cb"),
    ("https://ann:k3yword@app.example/a", "https://app.example/a"),
    ("https://ann@app.example:8443", "https://app.example:8443"),
    ("https://ann:k3y@word@app.example/a?b", "https://app.example/a"),
    ("https://ann:k3yword@\u{301}app.example/a", "https://\u{301}app.example/a"),
    ("//ann:k3yword@app.example/a", "//app.example/a"),
    // an @ that is the path's
    ("https://app.example/@ann/a", "https://app.example/@ann/a"), ("/@ann:b/a", "/@ann:b/a"),
    ("/go/https://b@c", "/go/https://b@c"), ("a//b@c", "a//b@c"), ("", ""),
  ] {
    let sent = throughPath(url)
    #expect(sent.unicodeScalars.elementsEqual(wanted.unicodeScalars), "\(url): \(sent)")
  }
}

/// It may hold a password, and has no one form that a password could be cut out of.
@Test(arguments: ["db.connection_string", "db.url", "messaging.url"])
func aConnectionStringIsNotSent(_ name: String) throws {
  for kind in spanKinds {
    for string in [
      "Server=db;User=ann;Password=k3yword", "mysql://ann:k3yword@db.example:3306",
      // a list of brokers
      "failover:(tcp://ann:k3yword@a.example:61616,tcp://ann:k3yword@b.example:61616)",
    ] {
      #expect(
        try sent([name: .string(string), "server.address": "db"], ofKind: kind) == [
          "server.address": "db"
        ],
        "\(kind): \(string)")
    }
  }
}

private let requestHeaderPrefixes = [
  "http.request.header.", "rpc.request.header.", "rpc.request.metadata.",
  "rpc.grpc.request.metadata.", "rpc.connect_rpc.request.metadata.",
]
private let answerHeaderPrefixes = [
  "http.response.header.", "rpc.response.header.", "rpc.response.metadata.",
  "rpc.grpc.response.metadata.", "rpc.connect_rpc.response.metadata.",
]

/// Each may hold what signs its user in. A framework looks for a header it is told to record in the request and in the
/// answer alike, and writes one that came twice as an array.
@Test(
  arguments: requestHeaderPrefixes + answerHeaderPrefixes,
  [
    "authorization", "cookie", "set-cookie", "set_cookie", "Authorization", "Cookie", "Set-Cookie",
  ])
func aHeaderThatSignsAUserInIsNotSent(_ prefix: String, _ header: String) throws {
  for kind in spanKinds {
    for value in [SpanAttribute.string("k3yword"), .stringArray(["k3yword", "k3yword-2"])] {
      #expect(
        try sent([prefix + header: value, prefix + "x-shop": "east"], ofKind: kind)
          == [prefix + "x-shop": "east"], "\(kind): \(value)")
    }
  }
}

/// Each holds a URL among other things, which repeats the request's query.
@Test(
  arguments: answerHeaderPrefixes,
  [
    ("hx-location", #"{"path":"/orders","values":{"coupon":"k3yword"}}"#),
    ("hx-location", #"{"path":"https://ann:k3yword@shop.example/a"}"#),
    ("hx_location", "/orders?coupon=k3yword"),
    ("link", #"</orders?coupon=k3yword&page=2>; rel="next""#),
    ("refresh", "5; url=/orders?coupon=k3yword"),
  ])
func anAnswersHeaderWithAURLInsideIsNotSent(
  _ prefix: String, _ header: (name: String, value: String)
) throws {
  for kind in spanKinds {
    #expect(
      try sent([prefix + header.name: .string(header.value)], ofKind: kind).isEmpty, "\(kind)")
  }
}

@Test func aFragmentIsNotSent() throws {
  for kind in spanKinds {
    #expect(
      try sent(["url.fragment": "access_token=k3yword", "url.path": "/cb"], ofKind: kind)
        == ["url.path": "/cb"], "\(kind)")
  }
}

@Test func aQuestionMarkInWhatIsNoURLIsSent() throws {
  #expect(
    try sent(["http.request.header.x-note": "why?", "note": "a?b"]) == [
      "http.request.header.x-note": "why?", "note": "a?b",
    ])
}

/// The names left out sort before those kept.
@Test func whatIsLeftOutTakesNoPlaceOfWhatIsSent() throws {
  let names = (0..<maxAttributes).map { "x\(100 + $0)" }
  var attributes: SpanAttributes = ["client.address": "192.0.2.4", "client.port": 51_234]
  for name in names {
    attributes[name] = "kept"
  }
  #expect(try sent(attributes).keys.sorted() == names)
}

/// The name a span of `kind` is sent under.
private func sentName(
  _ name: String, ofKind kind: SpanKind = .server, _ attributes: SpanAttributes
) throws -> String {
  let recorder = makeRecorder(settings(rate: 1))
  let span = VigilTracer(recorder: recorder).startSpan(name, context: .topLevel, ofKind: kind)
  span.attributes = attributes
  span.end()
  return try #require(recorder.sent().parts.first?.spans.first).name
}

/// Hummingbird names a request by its route's pattern alone.
@Test func aRequestIsNamedByItsMethodAndItsRoute() throws {
  #expect(try sentName("/orders", ["http.request.method": "GET"]) == "GET /orders")
  #expect(try sentName("/orders", ["http.request.method": "POST"]) == "POST /orders")
  #expect(try sentName("/orders", ["http.method": "GET"]) == "GET /orders", "the older name")
  #expect(try sentName("", ["http.request.method": "GET"]) == "GET unnamed")
  #expect(try sentName("/orders", [:]) == "/orders", "no method is known")
}

@Test func aNameThatSaysItsMethodStaysAsItIs() throws {
  for name in ["GET /orders", "GET", "HTTP GET route not found"] {
    #expect(try sentName(name, ["http.request.method": "GET"]) == name)
  }
  #expect(try sentName("GETAWAY", ["http.request.method": "GET"]) == "GET GETAWAY")
  #expect(try sentName("GET /orders", ["http.request.method": "POST"]) == "POST GET /orders")
}

/// A call the server makes, and work inside a request, are no requests of its own.
@Test func onlyARequestsSpanIsNamedByItsMethod() throws {
  for kind in [SpanKind.client, .producer, .consumer, .internal] {
    #expect(try sentName("/orders", ofKind: kind, ["http.request.method": "GET"]) == "/orders")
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
        let sent = try sentName(name, attributes)
        #expect(sent == wanted, "\(name) by \(method), its route \(route ?? "none")")
      }
    }
  }
  #expect(try sentName("/files", ["http.request.method": "PROPFIND"]) == "PROPFIND /files")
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
  let name = try sentName(route, ["http.request.method": "DELETE"])
  #expect(name.hasPrefix("DELETE /éé"))
  #expect(name.utf8.count == maxNameBytes)
}

/// A budget is vigil's setting by the name an operation is stored under, and a count goes under it too.
@Test func aRequestsBudgetAndItsCountGoByTheNameItIsSentUnder() throws {
  let clock = Clock()
  let recorder = makeRecorder(
    settings(
      rate: 0.000_001,
      budgets: [
        API.ServerBudget(operation: "POST /orders", milliseconds: 200),
        // no request is counted under its route alone
        API.ServerBudget(operation: "/orders", milliseconds: 1),
      ]), clock: clock)
  func request(_ method: String) {
    let span = VigilTracer(recorder: recorder).startSpan(
      "HTTP \(method) route not found", context: .topLevel, ofKind: .server)
    span.attributes["http.request.method"] = method
    // as Hummingbird does once the route has run
    span.operationName = "/orders"
    clock.advance(by: .milliseconds(300))
    span.end()
  }
  request("GET")
  #expect(recorder.sent().isEmpty, "GET /orders has no budget")
  for _ in 0..<(problemTracesPerMinute + 2) {
    request("POST")
  }
  let spans = recorder.sent().parts.flatMap(\.spans)
  #expect(spans.map(\.name) == Array(repeating: "POST /orders", count: problemTracesPerMinute))
  #expect(Set(spans.map(\.isPastBudget)) == [true])
  recorder.with { $0.finish(at: $1) }
  #expect(
    recorder.sent().counted == [
      API.CountedProblems(
        of: .operation(API.CountedOperation(name: "POST /orders", origin: shop)), count: 2)
    ])
}

/// A key that is longer than every name that is looked for is none of them. One hash of a String of marks takes the square of
/// their number, so to look for it would hold the request that made the span.
@Test func anAttributesKeyLongerThanAnyNameLookedForIsNotLookedFor() {
  let key = marked("K")
  var attributes = SpanAttributes()
  attributes[key] = "v"
  let ofAHash = processorTime { _ = key.hashValue }
  var sent: [(key: String, value: String)] = []
  let ofTheSend = processorTime { sent = attributes.sentPairs(ofKind: .server) }
  #expect(sent.map(\.value) == ["v"])
  #expect(ofTheSend * 4 < ofAHash, "\(ofTheSend) for the send, and \(ofAHash) for one hash")
}
