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
  /// A URL or its path, which may carry a query, a fragment, and a user with a password.
  case throughPath
}

// lookup: an attribute's by its name
private let attributeSendings: [String: Sending] = {
  // lookup: the same, as it is made
  var table: [String: Sending] = [
    "url.query": .leftOut, "url.fragment": .leftOut,
    "url.full": .throughPath, "url.original": .throughPath, "url.path": .throughPath,
    "http.url": .throughPath, "http.target": .throughPath,
    // how a database or a broker is connected to, a password with it, and often no one URL that could be cut
    "db.connection_string": .leftOut, "db.url": .leftOut, "messaging.url": .leftOut,
    // the caller's, whatever span they stand on: a part of an address (`prefix`) and its host's name (`domain`, `name`)
    // count as the address, here and below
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
    // a framework looks for each header it is told to record in both
    (requests, signInHeaders, Sending.leftOut), (answers, signInHeaders, .leftOut),
    (requests, callerHeaders, .leftOut), (requests, requestURLHeaders, .throughPath),
    (answers, answerURLHeaders, .throughPath), (answers, answerHeadersWithAURLInside, .leftOut),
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

/// The bytes of the longest name in it. A longer key is none of them, and is not hashed to find that out, as one hash of a
/// String with a run of combining marks takes the square of its length.
private let longestAttributeName = attributeSendings.keys.reduce(0) { max($0, $1.utf8.count) }

/// The headers that may hold what signs a server's user in. The SDK never sends them, whatever a server records: the table
/// above leaves them out of a span, and `loggedHeaders` out of a line's `hb.request.headers`.
private let signInHeaders = ["authorization", "cookie", "set-cookie"]

/// The bytes of the longest of them. A longer name is none of them, and is neither lowercased nor compared to find that
/// out, as one comparison of a String with a run of combining marks takes the square of its length.
private let maxSignInHeaderBytes = signInHeaders.map(\.utf8.count).max() ?? 0

/// The request headers whose whole meaning is the caller's address or port, each by who writes it.
private let callerHeaders = [
  "forwarded",  // RFC 7239
  "x-forwarded-for",  // each proxy
  "x-real-ip",  // nginx's ingress, Traefik, Vercel
  "x-original-forwarded-for",  // nginx's ingress
  "x-envoy-external-address",  // Envoy
  "x-cluster-client-ip",  // Zeus's Traffic Manager (now Ivanti's), Rackspace
  "wl-proxy-client-ip",  // WebLogic's plug-in
  "true-client-ip",  // Akamai, Cloudflare
  "cf-connecting-ip", "cf-connecting-ipv6", "cf-pseudo-ipv4",  // Cloudflare
  "cloudfront-viewer-address",  // CloudFront
  "fastly-client-ip",  // Fastly
  "incap-client-ip",  // Imperva
  "x-sucuri-clientip",  // Sucuri
  "ali-cdn-real-ip",  // Alibaba Cloud
  "eo-connecting-ip",  // Tencent's EdgeOne
  "client-ip",  // Azure App Service
  "x-original-for",  // ASP.NET Core's forwarded-headers middleware
  "x-azure-clientip", "x-azure-socketip",  // Azure Front Door
  "x-appengine-user-ip",  // App Engine
  "do-connecting-ip",  // DigitalOcean
  "fly-client-ip",  // Fly.io
  "x-nf-client-connection-ip",  // Netlify
  "x-vercel-forwarded-for",  // Vercel
  // no document of a writer's was found of these: proxies are set up to write them, and each name says what it holds, but
  // for `x-forwarded`, a variant of `forwarded`
  "x-client-ip", "proxy-client-ip", "forwarded-for", "x-forwarded", "x-forwarded-client-ip",
  "x-real-port", "x-remote-ip", "x-remote-addr", "x-originating-ip",
]

/// The request headers whose value is one URL or its path: this request's, or that of the page it came from.
private let requestURLHeaders = [
  "referer",  // RFC 9110
  "hx-current-url",  // htmx
  "x-original-url", "x-original-uri",  // nginx and its ingress
  "x-forwarded-uri",  // Traefik, Caddy
  "x-envoy-original-path",  // Envoy
  "x-rewrite-url",  // Helicon's ISAPI_Rewrite
  "x-waws-unencoded-url",  // Azure App Service
  // no document of a writer's was found of these, and each name says what it holds
  "x-forwarded-path", "x-original-path",
]

/// The same of an answer: a redirect, or the URL a page is told to show, repeats the query it was asked with.
private let answerURLHeaders = [
  "location", "content-location",  // RFC 9110
  "hx-push-url", "hx-redirect", "hx-replace-url",  // htmx
]

/// An answer's headers that hold such a URL among other things, so that no cut finds its query and its password.
private let answerHeadersWithAURLInside = [
  "link",  // RFC 8288: `</orders?page=2>; rel="next"`
  "refresh",  // HTML: `5; url=/orders?page=2`
  "hx-location",  // htmx: a path, or a JSON object with `path`, `values` and `headers`
]

extension SpanAttributes {
  /// What is sent of a span's attributes, whoever put them there: all but a request's query string and its caller's
  /// address and port, which are its user's data, the headers that may hold what signs a user in, the connection string
  /// of a database or a broker, for its password, and an answer's headers that hold a URL among other things. A URL under
  /// one of the table's names is cut after its path and loses the user and password it names; under any other name it is
  /// sent as it is.
  func sentPairs(ofKind kind: SpanKind) -> [(key: String, value: String)] {
    // a consumer's other end is the broker, as the conventions have a messaging span's
    let isOfACallMade = kind == .client || kind == .producer || kind == .consumer
    return pairs.compactMap { key, value in
      guard key.utf8.count <= longestAttributeName else { return (key, words(of: value)) }
      // the conventions' names have no capital, so next to no key is copied
      let hasCapital = key.utf8.contains { UInt8(ascii: "A")...UInt8(ascii: "Z") ~= $0 }
      switch attributeSendings[hasCapital ? key.lowercased() : key] {
      case .leftOut: return nil
      case .leftOutUnlessCalled: return isOfACallMade ? (key, words(of: value)) : nil
      case .throughPath: return (key, words(of: throughPath(value)))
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

/// A header sent more than once is an array.
private func throughPath(_ url: SpanAttribute) -> SpanAttribute {
  switch url {
  case .stringArray(let urls): .stringArray(urls.map(throughPath))
  case .stringConvertibleArray(let urls): .stringArray(urls.map { throughPath("\($0)") })
  default: .string(throughPath(words(of: url)))
  }
}

/// `url`, or a path, cut after its path, so without its query and its fragment, where a token of a sign-in may stand, and
/// without the user and the password before its host. It is read by Unicode scalars, as a mark that combines with a `?`
/// makes another Character.
func throughPath(_ url: String) -> String {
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

/// What is sent of the headers a server logs of a request, by their names in any case: all but `signInHeaders`. Nil of a
/// value that is no dictionary, as Hummingbird's is one and swift-log's own another: it has no names to go by.
func loggedHeaders(_ value: Logger.Metadata.Value) -> String? {
  let headers: [(name: String, value: String)]
  // lookup: Hummingbird's dictionary, written in the order of its names below
  switch value {
  case .dictionary(let given): headers = given.map { ($0.key, elementWords(of: $0.value)) }
  case .stringConvertible(let given as [String: String]):
    headers = given.map { ($0.key, String(reflecting: $0.value)) }
  default: return nil
  }
  return dictionaryWords(
    headers.filter {
      $0.name.utf8.count > maxSignInHeaderBytes || !signInHeaders.contains($0.name.lowercased())
    })
}

/// A value of a line's metadata, in swift-log's own words for it (its `description`), but for the order of a
/// dictionary's pairs, which is another in each process there: here it is that of their names.
func words(of value: Logger.Metadata.Value) -> String {
  switch value {
  case .dictionary(let pairs): dictionaryWords(pairs.map { ($0.key, elementWords(of: $0.value)) })
  case .array(let values): "[\(values.map(elementWords).joined(separator: ", "))]"
  case .string, .stringConvertible: value.description
  }
}

/// The words of a value inside another: a text's are quoted there.
private func elementWords(of value: Logger.Metadata.Value) -> String {
  switch value {
  case .string, .stringConvertible: String(reflecting: value.description)
  case .array, .dictionary: words(of: value)
  }
}

/// As Swift writes a dictionary of the pairs, whose names differ, in the order of the names' UTF-8 bytes: as Strings, two
/// names with a run of combining marks take the square of its length to compare. Each value is given as it is to stand.
private func dictionaryWords(_ pairs: [(name: String, value: String)]) -> String {
  guard !pairs.isEmpty else { return "[:]" }
  let written = pairs.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }.map {
    "\(String(reflecting: $0.name)): \($0.value)"
  }
  return "[\(written.joined(separator: ", "))]"
}

/// The methods a request's name may begin with: those IANA registers for HTTP, but `PRI`, which no request has. Any other
/// may be a caller's own word, of which each would make a name.
// lookup: a method is asked for by itself, and the longest is one length whatever the order
private let registeredMethods: Set<String> = [
  "ACL", "BASELINE-CONTROL", "BIND", "CHECKIN", "CHECKOUT", "CONNECT", "COPY", "DELETE", "GET",
  "HEAD", "LABEL", "LINK", "LOCK", "MERGE", "MKACTIVITY", "MKCALENDAR", "MKCOL", "MKREDIRECTREF",
  "MKWORKSPACE", "MOVE", "OPTIONS", "ORDERPATCH", "PATCH", "POST", "PROPFIND", "PROPPATCH", "PUT",
  "QUERY", "REBIND", "REPORT", "SEARCH", "TRACE", "UNBIND", "UNCHECKOUT", "UNLINK", "UNLOCK",
  "UPDATE", "UPDATEREDIRECTREF", "VERSION-CONTROL",
]

/// The bytes of the longest of them.
private let maxRegisteredMethodBytes = registeredMethods.map(\.utf8.count).max() ?? 0

/// The name a span is counted, budgeted and stored under, within `maxNameBytes`. A request's says its method first, as
/// frameworks name one by its route's pattern alone and `GET /orders` and `POST /orders` are two operations; one that
/// says it already (`GET /orders`, Hummingbird's `HTTP GET route not found`) stays as it is. The method, and with a
/// framework that names a request by its path the name, are the caller's, of any length, so both are compared by their
/// bytes: as Strings, or as Characters, a run of marks in one takes the square of its length.
func operationName(
  _ given: String, ofKind kind: SpanKind, _ attributes: SpanAttributes
) -> String {
  let name = given.isEmpty ? "unnamed" : given
  guard kind == .server, let method = method(attributes) else {
    return cutBytes(name, to: maxNameBytes)
  }
  func says(_ words: String) -> Bool {
    guard name.utf8.starts(with: words.utf8) else { return false }
    let next = name.utf8.dropFirst(words.utf8.count).first
    return next == nil || next == UInt8(ascii: " ")
  }
  // asked of a method no longer than one registered: a Set hashes the String
  if method.utf8.count <= maxRegisteredMethodBytes, registeredMethods.contains(method) {
    let saysIt = says(method) || says("HTTP \(method)")
    return cutBytes(saysIt ? name : "\(method) \(name)", to: maxNameBytes)
  }
  // `HTTP` in the method's place, as the conventions have it
  let said = ["HTTP \(method)", method, "HTTP"].first(where: says) ?? ""
  let rest = Substring(
    name.utf8.dropFirst(said.utf8.count).drop { $0 == UInt8(ascii: " ") })
  return cutBytes(rest.isEmpty ? "HTTP" : "HTTP \(rest)", to: maxNameBytes)
}

/// The present name, else the older one.
private func method(_ attributes: SpanAttributes) -> String? {
  let value = attributes.get("http.request.method") ?? attributes.get("http.method")
  return value.map(words(of:)).flatMap { $0.isEmpty ? nil : $0 }
}
