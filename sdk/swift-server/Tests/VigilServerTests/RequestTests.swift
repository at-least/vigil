import Foundation
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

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
  "source.address", "source.port", "source.prefix", "source.mac.address",
  "network.peer.address", "network.peer.port", "network.peer.prefix", "network.peer.mac.address",
  "net.peer.ip", "net.peer.name", "net.peer.port", "net.sock.peer.name", "http.client_ip",
  // a header's name in both spellings, and as an instrumentation that lowers no case writes it
  "http.request.header.x-forwarded-for", "http.request.header.x_forwarded_for",
  "http.request.header.X-Forwarded-For", "rpc.request.header.x-forwarded-for",
  "rpc.request.metadata.x-forwarded-for", "rpc.grpc.request.metadata.x-forwarded-for",
  "rpc.connect_rpc.request.metadata.x-forwarded-for",
])
func aCallersAddressIsNotSentUnderAnyOfItsNames(_ name: String) throws {
  #expect(try sent([name: "192.0.2.4", "server.address": "shop"]) == ["server.address": "shop"])
}

@Test(arguments: [
  "forwarded", "forwarded-for", "x-forwarded", "x-forwarded-for", "x-original-forwarded-for",
  "x-vercel-forwarded-for", "x-forwarded-client-ip", "client-ip", "x-client-ip",
  "x-cluster-client-ip", "true-client-ip", "fastly-client-ip", "fly-client-ip", "proxy-client-ip",
  "wl-proxy-client-ip", "x-real-ip", "x-real-port", "x-remote-ip", "x-remote-addr",
  "x-originating-ip", "cf-connecting-ip", "cf-connecting-ipv6", "cf-pseudo-ipv4",
  "do-connecting-ip", "x-nf-client-connection-ip", "x-appengine-user-ip", "x-azure-clientip",
  "x-azure-socketip", "x-envoy-external-address", "cloudfront-viewer-address",
])
func aHeaderAProxyWritesTheCallerInIsNotSent(_ header: String) throws {
  #expect(try sent(["http.request.header.\(header)": "192.0.2.4"]).isEmpty)
}

/// The other end of a call the server makes is the server it called; the caller a proxy named is one there too.
@Test func theAddressOfAServerCalledIsSent() throws {
  for kind in [SpanKind.client, .producer] {
    #expect(
      try sent(
        [
          "network.peer.address": "10.0.0.5", "net.peer.name": "db", "client.address": "192.0.2.4",
          "http.request.header.x-forwarded-for": "192.0.2.4",
        ], ofKind: kind) == ["network.peer.address": "10.0.0.5", "net.peer.name": "db"])
  }
  for kind in [SpanKind.internal, .consumer] {
    #expect(try sent(["network.peer.address": "192.0.2.4"], ofKind: kind).isEmpty)
  }
}

@Test(arguments: [
  "url.full", "url.original", "url.path", "http.url", "http.target",
  "http.request.header.referer", "http.request.header.x-original-url",
  "http.request.header.x-original-uri", "http.request.header.x-original-path",
  "http.request.header.x-rewrite-url", "http.request.header.x-forwarded-uri",
  "http.request.header.x-forwarded-path", "http.request.header.x-envoy-original-path",
  "http.request.header.hx-current-url", "http.request.header.hx_current_url",
  "http.response.header.location", "http.response.header.content-location",
  "http.response.header.hx-redirect", "http.response.header.hx-push-url",
  "http.response.header.hx-replace-url", "rpc.request.header.referer",
  "rpc.response.header.location", "rpc.response.metadata.location",
  "rpc.grpc.response.metadata.location", "rpc.connect_rpc.response.metadata.location",
])
func aURLIsSentUpToItsQuery(_ name: String) throws {
  let page = "https://shop.example/orders"
  #expect(try sent([name: "\(page)?coupon=k3yword#top"]) == [name: page])
  #expect(try sent([name: "/orders"]) == [name: "/orders"])
  let url = try #require(URL(string: "\(page)?coupon=k3yword"))
  #expect(try sent([name: .stringConvertible(url)]) == [name: page])
  // a header sent twice
  let both = SpanAttribute.stringArray(["\(page)/1?coupon=k3yword", "\(page)/2"])
  #expect(try sent([name: both]) == [name: #"["\#(page)/1", "\#(page)/2"]"#])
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
