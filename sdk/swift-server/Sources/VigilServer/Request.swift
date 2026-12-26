import Logging
import Tracing

// What of a request is sent: the name that it is counted under, and what a line of the server's own framework says of it. Of
// the attributes that a framework or a library puts on a span none is sent, so none of a request's query, its caller's
// address, its headers or a database's connection string.

/// The headers that may hold what signs a server's user in. The SDK never sends them, whatever a server has logged:
/// `loggedHeaders` leaves them out of a line's `hb.request.headers`.
private let signInHeaders = ["authorization", "cookie", "set-cookie"]

/// The bytes of the longest of them. A longer name is none of them, and is neither lowercased nor compared to find that
/// out, as one comparison of a String with a run of combining marks takes the square of its length.
private let maxSignInHeaderBytes = signInHeaders.map(\.utf8.count).max() ?? 0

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
func loggedHeaders(_ value: Logger.Metadata.Value) -> CutText? {
  let headers: [(name: String, value: CutText)]
  // lookup: Hummingbird's dictionary, written in the order of its names below
  switch value {
  case .dictionary(let given): headers = given.map { ($0.key, elementWords(of: $0.value)) }
  case .stringConvertible(let given as [String: String]):
    headers = given.map { ($0.key, quoted($0.value)) }
  default: return nil
  }
  return dictionaryWords(
    headers.filter {
      $0.name.utf8.count > maxSignInHeaderBytes || !signInHeaders.contains($0.name.lowercased())
    })
}

/// A value of a line's metadata, in swift-log's own words for it (its `description`), but for the order of a
/// dictionary's pairs, which is another in each process there: here it is that of their names. Each text inside it is masked
/// before it is quoted, as a line's end before a number is the letter `n` by then.
func words(of value: Logger.Metadata.Value) -> CutText {
  switch value {
  case .dictionary(let pairs): dictionaryWords(pairs.map { ($0.key, elementWords(of: $0.value)) })
  case .array(let values): inBrackets(values.map(elementWords))
  case .string, .stringConvertible: CutText(text: value.description)
  }
}

/// The words of a value inside another: a text's are quoted there.
private func elementWords(of value: Logger.Metadata.Value) -> CutText {
  switch value {
  case .string, .stringConvertible: quoted(value.description)
  case .array, .dictionary: words(of: value)
  }
}

/// No more of the text than an attribute's value may have, masked, and then in quotes.
private func quoted(_ text: String) -> CutText {
  let sent = masked(text, first: maxValueBytes)
  return CutText(text: String(reflecting: sent.text), leftOut: sent.leftOut)
}

private func inBrackets(_ words: [CutText]) -> CutText {
  CutText(
    text: "[\(words.map(\.text).joined(separator: ", "))]",
    leftOut: words.reduce(0) { $0 + $1.leftOut })
}

/// As Swift writes a dictionary of the pairs, whose names differ, in the order of the names' UTF-8 bytes: as Strings, two
/// names with a run of combining marks take the square of its length to compare. Each value is given as it is to stand.
private func dictionaryWords(_ pairs: [(name: String, value: CutText)]) -> CutText {
  guard !pairs.isEmpty else { return CutText(text: "[:]") }
  return inBrackets(
    pairs.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }.map {
      let name = quoted($0.name)
      return CutText(
        text: "\(name.text): \($0.value.text)", leftOut: name.leftOut + $0.value.leftOut)
    })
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

/// The name a span is counted and stored under, within `maxNameBytes`. A request's says its method first, as
/// frameworks name one by its route's pattern alone and `GET /orders` and `POST /orders` are two operations; one that
/// says it already (`GET /orders`, Hummingbird's `HTTP GET route not found`) stays as it is. The method, and with a
/// framework that names a request by its path the name, are the caller's, of any length, so both are compared by their
/// bytes: as Strings, or as Characters, a run of marks in one takes the square of its length.
func operationName(
  _ given: String, ofKind kind: SpanKind, _ attributes: SpanAttributes
) -> String {
  let name = given.isEmpty ? unnamedWord : given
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

/// The present name's of OpenTelemetry's conventions, else the older one's, which Hummingbird wrote before.
private func method(_ attributes: SpanAttributes) -> String? {
  let method: String? =
    switch attributes.get("http.request.method") ?? attributes.get("http.method") {
    case .string(let method): method
    case .stringConvertible(let method): "\(method)"
    default: nil
    }
  return method.flatMap { $0.isEmpty ? nil : $0 }
}
