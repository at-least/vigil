public import Foundation

/// Whether a terminal, an editor or a browser acts on `scalar` rather than shows it, by its Unicode category: a
/// control but tab and line feed, a format character (a bidirectional override, a zero-width one), a line or a
/// paragraph separator.
public func isActingCharacter(_ scalar: Unicode.Scalar) -> Bool {
  if scalar == "\n" || scalar == "\t" { return false }
  switch scalar.properties.generalCategory {
  case .control, .format, .lineSeparator, .paragraphSeparator: return true
  default: return false
  }
}

/// `text` with a question mark for each character acted on rather than shown: what every surface shows of a text a
/// client or an agent wrote (the brief, a tool's answer), so the text is no longer than it was
/// and reorders, hides or erases nothing beside it.
public func withoutActingCharacters(_ text: String) -> String {
  guard text.unicodeScalars.contains(where: isActingCharacter) else { return text }
  return String(
    String.UnicodeScalarView(text.unicodeScalars.map { isActingCharacter($0) ? "?" : $0 }))
}

/// `text` with `replacement` for each `mark`, a quote or a backtick by which whoever reads the text parts it. It is looked for
/// by scalars: a combining mark after it, or a letter that joins what follows it before one, makes another Character of it, which
/// a String's own `replacing` passes over, and leaves its byte.
public func replacingEach(
  _ mark: Unicode.Scalar, in text: String, with replacement: String
) -> String {
  text.unicodeScalars.split(separator: mark, omittingEmptySubsequences: false).map(String.init)
    .joined(separator: replacement)
}

/// `json` with a question mark for each acting character of its strings, written raw or as an escape (`\u001b`,
/// `\r`), which a reader that decodes the JSON would print as the character: what every answer and
/// every line of the journal goes through. Outside its strings JSON holds none.
public func shownJSON(_ json: Data) -> Data {
  let bytes = Array(json)
  var shown: [UInt8] = []
  shown.reserveCapacity(bytes.count)
  var index = 0
  while index < bytes.count {
    guard bytes[index] == UInt8(ascii: "\\"), index + 1 < bytes.count else {
      shown.append(bytes[index])
      index += 1
      continue
    }
    // an escape is read whole, so the `u` after an escaped backslash starts none
    let escape = bytes[index + 1]
    var length = 2
    var isActing = [UInt8(ascii: "b"), UInt8(ascii: "f"), UInt8(ascii: "r")].contains(escape)
    if escape == UInt8(ascii: "u"), index + 5 < bytes.count,
      let unit = UInt32(String(decoding: bytes[index + 2...index + 5], as: UTF8.self), radix: 16)
    {
      length = 6
      // a surrogate's half is no scalar; the encoder writes a character past U+FFFF raw, which the last pass reads
      isActing = Unicode.Scalar(unit).map(isActingCharacter) ?? false
    }
    if isActing {
      shown.append(UInt8(ascii: "?"))
    } else {
      shown += bytes[index..<index + length]
    }
    index += length
  }
  return Data(withoutActingCharacters(String(decoding: shown, as: UTF8.self)).utf8)
}

/// The first `bytes` UTF-8 bytes at most of `text`, whole scalars.
public func beginning(of text: String, atMost bytes: Int) -> String {
  guard text.utf8.count > bytes else { return text }
  var kept = String.UnicodeScalarView()
  var count = 0
  for scalar in text.unicodeScalars {
    count += scalar.utf8.count
    guard count <= bytes else { break }
    kept.append(scalar)
  }
  return String(kept)
}

/// `text` in at most `most` UTF-8 bytes: of a longer one its beginning, whole scalars, and after it how many bytes were left
/// out, `+N_bytes`, as an answer says it of what it quotes.
public func bounded(_ text: String, to most: Int) -> String {
  let bytes = text.utf8.count
  guard bytes > most else { return text }
  // no note is longer than the one of all its bytes
  let kept = beginning(of: text, atMost: most - "+\(bytes)_bytes".utf8.count)
  return kept + "+\(bytes - kept.utf8.count)_bytes"
}

/// The most characters of a project's, a token's or a server's service's name.
public let maxNameLength = 64

/// What a name begins with, and what follows.
let nameFirst = "abcdefghijklmnopqrstuvwxyz"
let nameRest = "abcdefghijklmnopqrstuvwxyz0123456789-"

/// Whether `text` can name a project, a token or a server's service: one of `nameFirst`, then those of `nameRest`,
/// `maxNameLength` at most. A name stands bare in a URL's query, in `setup-<slug>`, in a shell command the brief prints
/// and in the journal, so it holds nothing any of those reads as more than a name.
public func isName(_ text: String) -> Bool {
  guard let first = text.utf8.first, nameFirst.utf8.contains(first),
    text.utf8.count <= maxNameLength
  else { return false }
  return text.utf8.allSatisfy(nameRest.utf8.contains)
}
