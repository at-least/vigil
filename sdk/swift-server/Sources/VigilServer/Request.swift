import Tracing

// What of a request is sent. The attributes' names are OpenTelemetry's semantic
// conventions': the registry's of December 2026 and the older ones of its `net.*` and `http.*`, which instrumentations
// still write, Hummingbird's among them.

/// The attributes that hold the query string alone.
private let queryAttributes: Set<String> = ["url.query"]

/// The attributes that hold the caller's address or port, whole or a part of it, whatever span they stand on.
private let callerAttributes: Set<String> = [
  "client.address", "client.port", "client.prefix", "client.mac.address",
  "source.address", "source.port", "source.prefix", "source.mac.address",
  "http.client_ip",
]

/// The attributes that hold the address or port of the other end of the span's connection: the caller, but on a span of a
/// call this server makes, where it is the server called.
private let peerAttributes: Set<String> = [
  "network.peer.address", "network.peer.port", "network.peer.prefix", "network.peer.mac.address",
  "net.peer.ip", "net.peer.name", "net.peer.port",
  "net.sock.peer.addr", "net.sock.peer.name", "net.sock.peer.port",
]

/// The request headers whose whole meaning is the caller's address or port: the standard one, and those that proxies and
/// content networks write it in.
private let callerHeaders: Set<String> = [
  "forwarded", "forwarded-for", "x-forwarded", "x-forwarded-for", "x-original-forwarded-for",
  "x-vercel-forwarded-for", "x-forwarded-client-ip", "client-ip", "x-client-ip",
  "x-cluster-client-ip", "true-client-ip", "fastly-client-ip", "fly-client-ip", "proxy-client-ip",
  "wl-proxy-client-ip", "x-real-ip", "x-real-port", "x-remote-ip", "x-remote-addr",
  "x-originating-ip", "cf-connecting-ip", "cf-connecting-ipv6", "cf-pseudo-ipv4",
  "do-connecting-ip", "x-nf-client-connection-ip", "x-appengine-user-ip", "x-azure-clientip",
  "x-azure-socketip", "x-envoy-external-address", "cloudfront-viewer-address",
]

/// The attributes that hold a URL or its path, which may carry the query.
private let urlAttributes: Set<String> = [
  "url.full", "url.original", "url.path", "http.url", "http.target",
]

/// The headers, of a request and of an answer, whose value is one URL or its path: a redirect repeats the query it was
/// asked with, and the page a request came from is another request's URL.
private let urlHeaders: Set<String> = [
  "referer", "x-original-url", "x-original-uri", "x-original-path", "x-rewrite-url",
  "x-forwarded-uri", "x-forwarded-path", "x-envoy-original-path", "hx-current-url",
  "location", "content-location", "hx-redirect", "hx-push-url", "hx-replace-url",
]

/// What the attributes that record a request's header begin with, HTTP's and those of an RPC, whose older names are three.
private let requestHeaderPrefixes = [
  "http.request.header.", "rpc.request.header.", "rpc.request.metadata.",
  "rpc.grpc.request.metadata.", "rpc.connect_rpc.request.metadata.",
]

/// The same of an answer's header.
private let responseHeaderPrefixes = [
  "http.response.header.", "rpc.response.header.", "rpc.response.metadata.",
  "rpc.grpc.response.metadata.", "rpc.connect_rpc.response.metadata.",
]

extension SpanAttributes {
  /// What is sent of a span's attributes, whoever put them there: all but a request's query string and its caller's
  /// address and port, which are its user's data. A URL goes up to its query.
  func sentPairs(ofKind kind: SpanKind) -> [(key: String, value: String)] {
    let isOfACallMade = kind == .client || kind == .producer
    return pairs.compactMap { key, value in
      let name = key.lowercased()
      let requestHeader = header(name, after: requestHeaderPrefixes)
      let isLeftOut =
        queryAttributes.contains(name) || callerAttributes.contains(name)
        || (!isOfACallMade && peerAttributes.contains(name))
        || requestHeader.map(callerHeaders.contains) ?? false
      if isLeftOut { return nil }
      let anyHeader = requestHeader ?? header(name, after: responseHeaderPrefixes)
      let isURL = urlAttributes.contains(name) || anyHeader.map(urlHeaders.contains) ?? false
      return (key, words(of: isURL ? withoutQuery(value) : value))
    }
  }

  private var pairs: [(key: String, value: SpanAttribute)] {
    var pairs: [(key: String, value: SpanAttribute)] = []
    forEach { pairs.append(($0, $1)) }
    return pairs
  }
}

/// The header an attribute records, nil for an attribute of none. The older conventions, and Hummingbird by them, write a
/// header's `-` as `_`.
private func header(_ name: String, after prefixes: [String]) -> String? {
  prefixes.first { name.hasPrefix($0) }.map {
    String(name.dropFirst($0.count).replacing("_", with: "-"))
  }
}

/// A header sent more than once is an array.
private func withoutQuery(_ url: SpanAttribute) -> SpanAttribute {
  switch url {
  case .stringArray(let urls): .stringArray(urls.map(upToQuery))
  case .stringConvertibleArray(let urls): .stringArray(urls.map { upToQuery("\($0)") })
  default: .string(upToQuery(words(of: url)))
  }
}

/// What follows the query, a fragment, goes with it.
private func upToQuery(_ url: String) -> String {
  String(url.prefix { $0 != "?" })
}
