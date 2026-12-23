import Logging
import Tracing

// What of a request is sent, and the name it is counted under. The attributes' names are OpenTelemetry's: those of its
// semantic conventions v1.46.0 and each older one of the versions before, from the specification's v0.4.0 on, which
// instrumentations still write, Hummingbird's among them.

/// What is sent of an attribute the table below names; one it does not name is sent as it is.
private enum Sending {
  case leftOut
  /// The address or port of the other end of the span's connection: the caller, but on a span of a call this server makes.
  case leftOutUnlessCalled
  /// A URL or its path, which may carry the query, a fragment, and a user with a password.
  case upToPath
}

/// What Hummingbird's `LogRequestsMiddleware` writes a request's whole URI under, its query with it, into the metadata of
/// a line for each request.
let loggedURIKey = "hb.request.path"

private let attributeSendings: [String: Sending] = {
  var table: [String: Sending] = [
    "url.query": .leftOut, "url.fragment": .leftOut,
    "url.full": .upToPath, "url.original": .upToPath, "url.path": .upToPath,
    "http.url": .upToPath, "http.target": .upToPath, loggedURIKey: .upToPath,
    // the caller's, whatever span they stand on; an address is a part of one or its host's name too
    "client.address": .leftOut, "client.port": .leftOut, "client.prefix": .leftOut,
    "client.mac.address": .leftOut, "client.socket.address": .leftOut,
    "client.socket.port": .leftOut, "source.address": .leftOut, "source.port": .leftOut,
    "source.prefix": .leftOut, "source.mac.address": .leftOut, "source.domain": .leftOut,
    "http.client_ip": .leftOut,
    "network.peer.address": .leftOutUnlessCalled, "network.peer.port": .leftOutUnlessCalled,
    "network.peer.prefix": .leftOutUnlessCalled, "network.peer.mac.address": .leftOutUnlessCalled,
    "net.peer.ip": .leftOutUnlessCalled, "net.peer.name": .leftOutUnlessCalled,
    "net.peer.port": .leftOutUnlessCalled, "net.sock.peer.addr": .leftOutUnlessCalled,
    "net.sock.peer.name": .leftOutUnlessCalled, "net.sock.peer.port": .leftOutUnlessCalled,
  ]
  // what an attribute that records a header begins with, a request's and an answer's: HTTP's, an RPC's and its older ones
  let requests = [
    "http.request.header.", "rpc.request.header.", "rpc.request.metadata.",
    "rpc.grpc.request.metadata.", "rpc.connect_rpc.request.metadata.",
  ]
  let answers = [
    "http.response.header.", "rpc.response.header.", "rpc.response.metadata.",
    "rpc.grpc.response.metadata.", "rpc.connect_rpc.response.metadata.",
  ]
  for (prefixes, headers, sending) in [
    (requests, callerHeaders, Sending.leftOut), (requests, requestURLHeaders, .upToPath),
    (answers, answerURLHeaders, .upToPath),
  ] {
    for prefix in prefixes {
      for header in headers {
        table[prefix + header] = sending
        // the older conventions, and Hummingbird by them, write a header's `-` as `_`
        table[prefix + header.replacing("-", with: "_")] = sending
      }
    }
  }
  return table
}()

/// The request headers whose whole meaning is the caller's address, each by who writes it and says so in its documents.
private let callerHeaders = [
  "forwarded",  // RFC 7239
  "x-forwarded-for",  // each proxy
  "x-real-ip",  // nginx's ingress, Traefik, Vercel
  "x-original-forwarded-for",  // nginx's ingress
  "x-envoy-external-address",  // Envoy
  "wl-proxy-client-ip",  // WebLogic's plug-in
  "true-client-ip",  // Akamai, Cloudflare
  "cf-connecting-ip", "cf-connecting-ipv6", "cf-pseudo-ipv4",  // Cloudflare
  "cloudfront-viewer-address",  // CloudFront
  "fastly-client-ip",  // Fastly
  "x-azure-clientip", "x-azure-socketip",  // Azure Front Door
  "x-appengine-user-ip",  // App Engine
  "do-connecting-ip",  // DigitalOcean
  "fly-client-ip",  // Fly.io
  "x-nf-client-connection-ip",  // Netlify
  "x-vercel-forwarded-for",  // Vercel
]

/// The request headers whose value is one URL or its path: this request's, or that of the page it came from.
private let requestURLHeaders = [
  "referer",  // RFC 9110
  "hx-current-url",  // htmx
  "x-original-url", "x-original-uri",  // nginx and its ingress
  "x-forwarded-uri",  // Traefik, Caddy
  "x-envoy-original-path",  // Envoy
]

/// The same of an answer, RFC 9110's: a redirect repeats the query it was asked with.
private let answerURLHeaders = ["location", "content-location"]

extension SpanAttributes {
  /// What is sent of a span's attributes, whoever put them there: all but a request's query string and its caller's
  /// address and port, which are its user's data. A URL goes up to its path, without the user and password it names.
  func sentPairs(ofKind kind: SpanKind) -> [(key: String, value: String)] {
    // a consumer's other end is the broker, as the conventions have a messaging span's
    let isOfACallMade = kind == .client || kind == .producer || kind == .consumer
    return pairs.compactMap { key, value in
      // the conventions' names have no capital, so next to no key is copied
      let hasCapital = key.utf8.contains { UInt8(ascii: "A")...UInt8(ascii: "Z") ~= $0 }
      switch attributeSendings[hasCapital ? key.lowercased() : key] {
      case .leftOut: return nil
      case .leftOutUnlessCalled: return isOfACallMade ? (key, words(of: value)) : nil
      case .upToPath: return (key, words(of: upToPath(value)))
      case nil: return (key, words(of: value))
      }
    }
  }

  private var pairs: [(key: String, value: SpanAttribute)] {
    var pairs: [(key: String, value: SpanAttribute)] = []
    forEach { pairs.append(($0, $1)) }
    return pairs
  }
}

/// What is sent of a line's metadata under `key`: the server's own words as they are, whatever the key, but for the URI
/// that Hummingbird logs, which the table has as it has a span's.
func sentValue(ofMetadata value: Logger.Metadata.Value, under key: String) -> String {
  guard key == loggedURIKey, attributeSendings[key] == .upToPath else { return value.description }
  return upToPath(value.description)
}

/// A header sent more than once is an array.
private func upToPath(_ url: SpanAttribute) -> SpanAttribute {
  switch url {
  case .stringArray(let urls): .stringArray(urls.map(upToPath))
  case .stringConvertibleArray(let urls): .stringArray(urls.map { upToPath("\($0)") })
  default: .string(upToPath(words(of: url)))
  }
}

/// `url`, or a path, up to its query or its fragment, where a token of a sign-in may stand, and without the user and the
/// password before its host. It is read by Unicode scalars, as a mark that combines with a `?` makes another Character.
func upToPath(_ url: String) -> String {
  let kept = url.unicodeScalars.prefix { $0 != "?" && $0 != "#" }
  // the authority stands after a scheme and `://`, or after a leading `//` where the URL names no scheme
  let scheme = kept.prefix { $0 != ":" && $0 != "/" }
  let marks = scheme.isEmpty ? "//" : "://"
  let afterScheme = kept[scheme.endIndex...]
  guard afterScheme.starts(with: marks.unicodeScalars) else { return String(kept) }
  let authority = afterScheme.dropFirst(marks.unicodeScalars.count).prefix { $0 != "/" }
  guard let at = authority.lastIndex(of: "@") else { return String(kept) }
  return String(kept[..<authority.startIndex]) + String(kept[kept.index(after: at)...])
}

/// The methods a request's name may begin with: those IANA registers for HTTP, but `PRI`, which no request has. Any other
/// may be a caller's own word, of which each would make a name.
private let registeredMethods: Set<String> = [
  "ACL", "BASELINE-CONTROL", "BIND", "CHECKIN", "CHECKOUT", "CONNECT", "COPY", "DELETE", "GET",
  "HEAD", "LABEL", "LINK", "LOCK", "MERGE", "MKACTIVITY", "MKCALENDAR", "MKCOL", "MKREDIRECTREF",
  "MKWORKSPACE", "MOVE", "OPTIONS", "ORDERPATCH", "PATCH", "POST", "PROPFIND", "PROPPATCH", "PUT",
  "QUERY", "REBIND", "REPORT", "SEARCH", "TRACE", "UNBIND", "UNCHECKOUT", "UNLINK", "UNLOCK",
  "UPDATE", "UPDATEREDIRECTREF", "VERSION-CONTROL",
]

/// The name a span is counted, budgeted and stored under, within `maxNameBytes`. A request's says its method first, as
/// frameworks name one by its route's pattern alone and `GET /orders` and `POST /orders` are two operations; one that
/// says it already (`GET /orders`, Hummingbird's `HTTP GET route not found`) stays as it is.
func operationName(
  _ given: String, ofKind kind: SpanKind, _ attributes: SpanAttributes
) -> String {
  let name = given.isEmpty ? "unnamed" : given
  guard kind == .server, let method = method(attributes) else {
    return cutBytes(name, to: maxNameBytes)
  }
  func says(_ words: String) -> Bool { name == words || name.hasPrefix(words + " ") }
  if registeredMethods.contains(method) {
    let saysIt = says(method) || says("HTTP \(method)")
    return cutBytes(saysIt ? name : "\(method) \(name)", to: maxNameBytes)
  }
  // `HTTP` in the method's place, as the conventions have it
  let said = ["HTTP \(method)", method, "HTTP"].first(where: says) ?? ""
  let rest = name.dropFirst(said.count).drop { $0 == " " }
  return cutBytes(rest.isEmpty ? "HTTP" : "HTTP \(rest)", to: maxNameBytes)
}

/// The present name, else the older one.
private func method(_ attributes: SpanAttributes) -> String? {
  let value = attributes.get("http.request.method") ?? attributes.get("http.method")
  return value.map(words(of:)).flatMap { $0.isEmpty ? nil : $0 }
}
