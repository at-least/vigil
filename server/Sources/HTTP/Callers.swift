import Domain
import Foundation
import Hummingbird
import MarkRuns
import VigilWire

// What of a request a caller writes as text, each read here alone: every run of combining marks cut before anything
// compares or hashes the text (`maxMarksInARow`).

extension Request {
  /// The query's parameters in the order given. A URL is ASCII, as NIO's parser refuses any other, so its path and a
  /// parameter's name, which stands as it was written, hold no mark; a value, whose `%CC%81` is one once decoded, is cut.
  var parameters: [(name: String, value: String)] {
    uri.queryParameters.map { (String($0.key), withoutLongMarkRuns(String($0.value))) }
  }

  /// The first value the query gives a name.
  func parameter(_ name: String) -> String? {
    parameters.first { $0.name == name }?.value
  }
}

/// How the bytes of a body came to be what `decodableJSON` is given: what a gzip stream among them is told is by this.
enum BodyCoding {
  /// A batch's as it was sent, with no Content-Encoding of gzip.
  case batchAsSent
  /// A batch's, inflated once.
  case batchInflated
  /// Another route's: none but a batch's is inflated.
  case takesNoGzip

  /// What to do about a body that is gzip here.
  fileprivate var wordsOfGzip: String {
    switch self {
    case .batchAsSent:
      "the body is gzip and no Content-Encoding says so: send it with Content-Encoding: gzip, or send the JSON plain"
    case .batchInflated:
      "the body is gzip within its gzip: compress the JSON once, or send it plain"
    case .takesNoGzip:
      "the body is gzip, which this route does not take: send the JSON plain"
    }
  }
}

/// The two bytes every gzip stream begins with (RFC 1952), and no JSON.
let startOfGzip: [UInt8] = [0x1F, 0x8B]

/// A body of JSON as its decoder is given it. A gzip stream is told first: one with no flags has a NUL for its fourth byte,
/// as JSON in UTF-16 may.
func decodableJSON(_ body: Data, _ coding: BodyCoding) throws(APIError) -> Data {
  guard !body.starts(with: startOfGzip) else {
    throw APIError(status: .badRequest, code: .invalid, detail: coding.wordsOfGzip)
  }
  guard isUTF8(json: body) else {
    throw APIError(
      status: .badRequest, code: .invalid,
      detail:
        "the body begins with a byte order mark of UTF-16 or UTF-32, or has a NUL among its first four bytes, which no "
        + "JSON in UTF-8 does: send the same JSON in UTF-8")
  }
  return withoutLongMarkRuns(inJSON: body)
}

/// The JSON of a tool's call or of an MCP request, which vigil's own code decodes: a method's body OneRPC reads, and asks the
/// same of. It is asked once, before anything decodes it, whether a decoder may have it, as Foundation's ends the process at
/// some numbers and at JSON nested deep, with no error to catch.
struct CallersJSON {
  private let bytes: Data

  /// `wanted`: what a refusal asks for in place of what was sent.
  init(_ sent: Data, wanted: String) throws(APIError) {
    bytes = try decodableJSON(sent, .takesNoGzip)
    if let why = OneRPCWire.whyCostly(json: bytes) {
      throw APIError(
        status: .badRequest, code: .invalid,
        detail:
          "\(why), so it is not read: send \(wanted), nested no deeper than that takes, each number in plain digits, "
          + "each \\u in a text with its four hex digits, and no NUL byte")
    }
  }

  func decoded<Value: Decodable>(as _: Value.Type) throws -> Value {
    try JSONDecoder().decode(Value.self, from: bytes)
  }
}

/// Whether a header's value is `word`, which is ASCII, in letters of either case. By its length first: a header holds up to
/// 80 KiB before any key is read.
func isWord(_ word: String, _ value: String) -> Bool {
  value.utf8.count == word.utf8.count && value.lowercased() == word
}

/// What follows `Bearer ` in the request's Authorization header, by its bytes, as it is read before any key is known.
func bearer(_ request: Request) -> String? {
  let scheme = "Bearer "
  guard let header = request.headers[.authorization], header.utf8.starts(with: scheme.utf8) else {
    return nil
  }
  let secret = String(decoding: header.utf8.dropFirst(scheme.utf8.count), as: UTF8.self)
    .trimmingCharacters(in: .whitespaces)
  return secret.isEmpty ? nil : secret
}
