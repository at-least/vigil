public import Foundation

/// The most combining marks kept in a row, the number of Unicode's Stream-Safe Text Format (UAX #15, section 13) and far
/// past what any language writes: that format parts a longer run with a joiner, and here what is past it goes. Why, and
/// where a caller's text is cut, server/SPEC.md 5.1 says.
public let maxMarksInARow = 30

/// `text` with each run of combining marks cut to `maxMarksInARow`, a letter never: the same String where no run is
/// longer. Marks are counted as the text holds them once decomposed canonically, so a letter written with its accent in
/// one scalar begins the run that follows it with that accent.
public func withoutLongMarkRuns(_ text: String) -> String {
  guard let bytes = kept(of: text.utf8Span.span, readingEscapes: false) else { return text }
  return String(decoding: bytes, as: UTF8.self)
}

/// `withoutLongMarkRuns` of the text these bytes are in UTF-8. A byte that is no UTF-8 stays and ends a run, as the
/// character it is read as does.
public func withoutLongMarkRuns(inText bytes: Data) -> Data {
  kept(of: bytes.span, readingEscapes: false).map { Data($0) } ?? bytes
}

/// `withoutLongMarkRuns` of the strings of this JSON, where a mark stands as itself or as the escape `\u` writes, and one
/// run may hold both. What is no JSON stays for the decoder to refuse.
public func withoutLongMarkRuns(inJSON bytes: Data) -> Data {
  kept(of: bytes.span, readingEscapes: true).map { Data($0) } ?? bytes
}

/// `withoutLongMarkRuns(inText:)` in place, what stays moved over what goes: a symbol file of hundreds of megabytes is not
/// held twice.
public func cutLongMarkRuns(inText bytes: inout [UInt8]) {
  var scan = MarkRunScan(readingEscapes: false)
  guard var cut = scan.nextCut(in: bytes.span) else { return }
  var end = cut.lowerBound
  while true {
    let next = scan.nextCut(in: bytes.span)
    // the scan reads on past the last cut alone, and what is moved ends before it
    for from in cut.upperBound..<(next?.lowerBound ?? bytes.count) {
      bytes[end] = bytes[from]
      end += 1
    }
    guard let next else { break }
    cut = next
  }
  bytes.removeSubrange(end...)
}

/// The bytes less what is past the 30th mark of each run; nil where no run is longer.
private func kept(of bytes: Span<UInt8>, readingEscapes: Bool) -> [UInt8]? {
  var scan = MarkRunScan(readingEscapes: readingEscapes)
  guard let first = scan.nextCut(in: bytes) else { return nil }
  var kept: [UInt8] = []
  kept.reserveCapacity(bytes.count)
  var from = 0
  var cut: Range<Int>? = first
  while let gone = cut {
    for index in from..<gone.lowerBound { kept.append(bytes[index]) }
    from = gone.upperBound
    cut = scan.nextCut(in: bytes)
  }
  for index in from..<bytes.count { kept.append(bytes[index]) }
  return kept
}

/// Whether JSON's decoder reads these bytes as UTF-8, the one encoding JSON is sent in (RFC 8259, section 8.1) and the one
/// `withoutLongMarkRuns(inJSON:)` reads. Foundation's decoder takes UTF-16 and UTF-32 too, which it knows by a NUL among
/// the first four bytes or by a byte order mark, and neither begins JSON in UTF-8.
public func isUTF8(json bytes: some Collection<UInt8>) -> Bool {
  !bytes.prefix(4).contains(0) && (bytes.first ?? 0) < 0xFE
}

/// One pass over a text's bytes, which stops at each run past `maxMarksInARow`.
private struct MarkRunScan {
  let readingEscapes: Bool
  private var at = 0

  init(readingEscapes: Bool) {
    self.readingEscapes = readingEscapes
  }

  /// The bytes past the 30th mark of the next run that has more; nil where none has. A run is counted as it came, so of 31
  /// marks the last goes, and of 29 and one that decomposes to two that one goes, with every mark after it.
  mutating func nextCut(in bytes: Span<UInt8>) -> Range<Int>? {
    var cutFrom: Int?
    var marksInRun = 0
    var letter = Letter.endingAt(0)
    // where the last escape ended, and what it wrote: the letter of a run that begins there
    var lastEscape: (end: Int, scalar: Unicode.Scalar)?
    while at < bytes.count {
      let start = at
      let marks: Int
      if readingEscapes, bytes[at] == UInt8(ascii: "\\") {
        let escape = escape(at: at, in: bytes)
        at += escape.length
        marks = escape.scalar.map(marksDecomposed) ?? 0
        if marks == 0, let scalar = escape.scalar { lastEscape = (at, scalar) }
      } else if bytes[at] < leadByteOfTheFirstMark {
        at += 1
        marks = 0
      } else if let (scalar, length) = scalar(at: at, in: bytes) {
        at += length
        marks = marksDecomposed(scalar)
      } else {
        at += 1
        marks = 0
      }
      guard marks > 0 else {
        if let from = cutFrom {
          // the letter is read again, as it may begin the next run
          at = start
          return from..<start
        }
        marksInRun = 0
        continue
      }
      if marksInRun == 0 {
        letter =
          lastEscape.flatMap { $0.end == start ? .escaped($0.scalar) : nil } ?? .endingAt(start)
      }
      if marksInRun + marks > maxMarksInARow - maxMarksOfALetter,
        let known = letter.trailingMarks(in: bytes)
      {
        marksInRun += known
        letter = .counted
      }
      marksInRun += marks
      if marksInRun > maxMarksInARow, cutFrom == nil { cutFrom = start }
    }
    return cutFrom.map { $0..<bytes.count }
  }
}

/// UTF-8 of U+0300, the first combining mark, begins with this byte, and no text below it holds a mark.
private let leadByteOfTheFirstMark: UInt8 = 0xCC

/// The most marks a letter ends with once decomposed: U+1F82, a Greek alpha with a breathing, an accent and an iota
/// beneath. So a run's letter is decomposed only where the run comes near `maxMarksInARow`.
let maxMarksOfALetter = 3

/// What stands before a run.
private enum Letter {
  /// The scalar whose bytes end here, if one's do.
  case endingAt(Int)
  case escaped(Unicode.Scalar)
  /// Its marks are in the run's count.
  case counted

  /// The marks it ends with once decomposed; nil where they were counted.
  func trailingMarks(in bytes: Span<UInt8>) -> Int? {
    switch self {
    case .counted: return nil
    case .escaped(let letter): return marksEnding(letter)
    case .endingAt(let end):
      for length in 1...4 where length <= end {
        if let (letter, read) = scalar(at: end - length, in: bytes), read == length {
          return marksEnding(letter)
        }
      }
      return 0
    }
  }
}

/// How many marks a scalar is once decomposed, 0 for one that holds a letter. All but these four are one: U+0344 is two
/// marks in one, and the three Tibetan vowel signs have the class of a letter and decompose to two marks each.
func marksDecomposed(_ scalar: Unicode.Scalar) -> Int {
  switch scalar.value {
  case 0x0344, 0x0F73, 0x0F75, 0x0F81: 2
  default: scalar.properties.canonicalCombiningClass == .notReordered ? 0 : 1
  }
}

/// How many marks a letter ends with once decomposed.
func marksEnding(_ letter: Unicode.Scalar) -> Int {
  guard !letter.isASCII else { return 0 }
  let decomposed = String(letter).decomposedStringWithCanonicalMapping.unicodeScalars
  return decomposed.reversed().prefix {
    $0.properties.canonicalCombiningClass != .notReordered
  }.count
}

/// The scalar whose UTF-8 begins at `at`, with its length in bytes; nil where no scalar's does.
private func scalar(at: Int, in bytes: Span<UInt8>) -> (Unicode.Scalar, length: Int)? {
  let lead = bytes[at]
  let length: Int
  var value: UInt32
  let least: UInt32
  switch lead {
  case 0..<0x80: return (Unicode.Scalar(lead), 1)
  case 0xC2..<0xE0: (length, value, least) = (2, UInt32(lead & 0x1F), 0x80)
  case 0xE0..<0xF0: (length, value, least) = (3, UInt32(lead & 0x0F), 0x800)
  case 0xF0..<0xF5: (length, value, least) = (4, UInt32(lead & 0x07), 0x10000)
  default: return nil
  }
  guard at + length <= bytes.count else { return nil }
  for next in at + 1..<at + length {
    guard bytes[next] & 0xC0 == 0x80 else { return nil }
    value = value << 6 | UInt32(bytes[next] & 0x3F)
  }
  guard value >= least, let scalar = Unicode.Scalar(value) else { return nil }
  return (scalar, length)
}

/// The escape whose backslash is at `at`: its length, and the scalar a `\u` writes, by two escapes past U+FFFF. No scalar
/// for the other escapes, half of a pair and what is no escape, none of which is a mark.
private func escape(at: Int, in bytes: Span<UInt8>) -> (scalar: Unicode.Scalar?, length: Int) {
  /// The number four hex digits write after a `\u` that begins at `at`.
  func unit(at: Int) -> UInt32? {
    guard at + 6 <= bytes.count, bytes[at] == UInt8(ascii: "\\"), bytes[at + 1] == UInt8(ascii: "u")
    else { return nil }
    var value: UInt32 = 0
    for next in at + 2..<at + 6 {
      guard let digit = Character(Unicode.Scalar(bytes[next])).hexDigitValue else { return nil }
      value = value << 4 | UInt32(digit)
    }
    return value
  }
  guard let first = unit(at: at) else { return (nil, min(2, bytes.count - at)) }
  if (0xD800..<0xDC00).contains(first), let second = unit(at: at + 6),
    (0xDC00..<0xE000).contains(second)
  {
    return (Unicode.Scalar(0x10000 + (first - 0xD800) << 10 + (second - 0xDC00)), 12)
  }
  return (Unicode.Scalar(first), 6)
}
