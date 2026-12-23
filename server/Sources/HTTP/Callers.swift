import Domain
import Foundation
import Hummingbird
import MarkRuns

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

/// A body of JSON, inflated, as its decoder is given it.
func decodableJSON(_ body: Data) throws(APIError) -> Data {
  guard isUTF8(json: body) else {
    throw APIError(
      status: .badRequest, code: .invalid,
      detail:
        "the body begins with a byte order mark of UTF-16 or UTF-32, or has a NUL among its first four bytes, which no "
        + "JSON in UTF-8 does: send the same JSON in UTF-8")
  }
  return withoutLongMarkRuns(inJSON: body)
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
