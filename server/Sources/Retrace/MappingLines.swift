// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; BSD-3-Clause (THIRD_PARTY_NOTICES.md).

public import Budget
import MarkRuns

/// Why a mapping is not read.
public enum MappingError: Error, Equatable, Sendable {
  case broken(BrokenLine)
  case tooMuchWork(TooMuchWork)
}

/// The first line of a mapping that is neither a class, a member of one, a comment nor blank: R8 writes none, so the file was
/// cut, or is something else.
public struct BrokenLine: Equatable, Sendable {
  public enum Fault: Error, Equatable, Sendable {
    case memberBeforeAnyClass
    /// Not indented, as a class's line is.
    case noClass
    /// Indented, as a member's line is.
    case noMember
    case notUTF8
  }

  /// The first line of the file is 1.
  public let number: Int
  public let fault: Fault
  /// The line's text from its start on, `maxStartBytes` at the most: U+FFFD, of three, for what is no UTF-8.
  public let start: String
  /// How many of the line's bytes, as the file holds them, are not in `start`.
  public let bytesLeftOut: Int

  /// `line 3 is …`, as the journal and an upload's refusal say it; the line's own text is not in it.
  public var words: String {
    let wrong =
      switch fault {
      case .memberBeforeAnyClass:
        "is a class's member, as it is indented, and no class stands before it"
      case .noClass: "is not indented, and is no class: `original -> obfuscated:`"
      case .noMember:
        "is indented, and is neither a field nor a method of a class: `type name -> obfuscated`, or "
          + "`start:end:type name(arguments):start:end -> obfuscated`"
      case .notUTF8: "is not UTF-8"
      }
    return "line \(number) \(wrong)"
  }

  /// A line may be the whole file.
  static let maxStartBytes = 200

  fileprivate init(_ line: ArraySlice<UInt8>, number: Int, _ fault: Fault) {
    self.number = number
    self.fault = fault
    var read = ""
    var bytesRead = 0
    var bytes = line.makeIterator()
    var parser = UTF8.ForwardParser()
    // a character at a time, each with the bytes of the file that it stands for
    // bounded: at most maxStartBytes, and one character past them
    reading: while true {
      let scalar: Unicode.Scalar
      let count: Int
      switch parser.parseScalar(from: &bytes) {
      case .valid(let encoded): (scalar, count) = (UTF8.decode(encoded), encoded.count)
      case .error(let length): (scalar, count) = ("\u{FFFD}", length)
      case .emptyInput: break reading
      }
      guard read.utf8.count + scalar.utf8.count <= Self.maxStartBytes else {
        break
      }
      read.unicodeScalars.append(scalar)
      bytesRead += count
    }
    start = withoutLongMarkRuns(read)
    // a mark that is cut has the bytes in the text that it has in the file
    bytesLeftOut = line.count - bytesRead + read.utf8.count - start.utf8.count
  }
}

/// Reads each line of a mapping as `Mapping(parsing:)` does and keeps none of them, so that an upload is refused for a
/// broken one before a report names the file. Draws a step for each byte, and no bytes.
public func look(atMapping bytes: [UInt8], budget: inout WorkBudget) throws(MappingError) {
  try MappingLines.read(bytes, budget: &budget) { (lines, budget) throws(TooMuchWork) in
    // bounded: a turn a class, whose lines' bytes `nextClass` draws
    while try lines.nextClass(budget: &budget) != nil {}
  }
}

/// `original -> obfuscated:`
struct ClassLine {
  var original: ArraySlice<UInt8>
  var obfuscated: ArraySlice<UInt8>
}

/// `[start:end:]type name(arguments)[:originalStart[:originalEnd]] -> obfuscated`, indented.
struct MethodLine {
  var returnType: ArraySlice<UInt8>
  var name: ArraySlice<UInt8>
  /// Nil: the class the line stands under.
  var originalClass: ArraySlice<UInt8>?
  var arguments: ArraySlice<UInt8>
  var obfuscated: ArraySlice<UInt8>
  var minified: MinifiedLines
  var original: ClosedRange<Int>?
}

/// What stands under a class's line.
enum LineOfAClass {
  case method(MethodLine)
  case field
  /// A comment's JSON, not decoded: a header of the class or the member above it.
  case header(ArraySlice<UInt8>)
}

/// A mapping's lines in turn, each told by itself alone: a class, a member of it, a comment or nothing but white space.
/// It keeps none of them. A comment, and a header before the first class, say nothing of a class. They end at the
/// mapping's end or at a broken line, which `read` alone tells apart.
struct MappingLines {
  private var lines: Lines
  private var number = 0
  /// The class's line that ended the class before it.
  private var ahead: ClassLine?
  private var isPastAClass = false
  private var broken: BrokenLine?

  private init(_ mapping: [UInt8]) {
    lines = Lines(mapping)
  }

  /// Gives `take` the lines of `mapping`, and throws the broken one that they ended at.
  static func read(
    _ mapping: [UInt8], budget: inout WorkBudget,
    _ take: (inout MappingLines, inout WorkBudget) throws(TooMuchWork) -> Void
  ) throws(MappingError) {
    var lines = MappingLines(mapping)
    do throws(TooMuchWork) {
      try take(&lines, &budget)
    } catch {
      throw .tooMuchWork(error)
    }
    if let broken = lines.broken {
      throw .broken(broken)
    }
  }

  /// The next class's line, past what is left of the class before it; nil at the lines' end.
  mutating func nextClass(budget: inout WorkBudget) throws(TooMuchWork) -> ClassLine? {
    if let ahead {
      self.ahead = nil
      return ahead
    }
    // bounded: a turn a line, whose bytes `next` draws
    while let line = try next(budget: &budget) {
      if case .class(let line) = line {
        return line
      }
    }
    return nil
  }

  /// The next line of the class that `nextClass` answered; nil at its end.
  mutating func nextOfClass(budget: inout WorkBudget) throws(TooMuchWork) -> LineOfAClass? {
    // bounded: a turn a line, whose bytes `next` draws
    while let line = try next(budget: &budget) {
      switch line {
      case .class(let line):
        ahead = line
        return nil
      case .member(let line): return line
      case .header(let json): return .header(json)
      case .comment, .blank: continue
      }
    }
    return nil
  }

  private mutating func next(budget: inout WorkBudget) throws(TooMuchWork) -> Line? {
    guard broken == nil, let line = try lines.next(budget: &budget) else {
      return nil
    }
    number += 1
    let fault: BrokenLine.Fault
    do throws(BrokenLine.Fault) {
      let read = try Line(line)
      switch read {
      case .class: isPastAClass = true
      case .member where !isPastAClass: throw .memberBeforeAnyClass
      case .member, .header, .comment, .blank: break
      }
      return read
    } catch {
      fault = error
    }
    broken = BrokenLine(line, number: number, fault)
    return nil
  }
}

/// A text's lines in turn, each without its end: a line feed, a carriage return, or the two together.
struct Lines {
  private let text: [UInt8]
  private var at = 0

  init(_ text: [UInt8]) {
    self.text = text
  }

  /// Draws a step for each byte of the line and of its end.
  mutating func next(budget: inout WorkBudget) throws(TooMuchWork) -> ArraySlice<UInt8>? {
    guard at < text.count else {
      return nil
    }
    let end = text[at...].index(where: isNewline) ?? text.count
    let line = text[at..<end]
    var next = min(end + 1, text.count)
    if next < text.count, text[end] == UInt8(ascii: "\r"), text[next] == UInt8(ascii: "\n") {
      next += 1
    }
    try budget.step(next - at)
    at = next
    return line
  }
}

private enum Line {
  case `class`(ClassLine)
  /// A field or a method.
  case member(LineOfAClass)
  /// A comment's JSON, not decoded.
  case header(ArraySlice<UInt8>)
  case comment
  case blank

  /// White space around an arrow and at a line's end is passed over, as R8's own reader does, and a name may hold a
  /// space, as a Kotlin function's between backticks does on Android 11 and later.
  init(_ line: ArraySlice<UInt8>) throws(BrokenLine.Fault) {
    let text = trimmingWhitespace(line)
    guard let first = text.first else {
      self = .blank
      return
    }
    if first == UInt8(ascii: "#") {
      let comment = trimmingWhitespace(text.dropFirst())
      self = comment.first == UInt8(ascii: "{") ? .header(comment) : .comment
      return
    }
    guard (try? UTF8Span(validating: text.span)) != nil else {
      throw .notUTF8
    }
    if text.startIndex == line.startIndex {
      guard let line = ClassLine(text) else {
        throw .noClass
      }
      self = .class(line)
    } else {
      guard let line = LineOfAClass(member: text) else {
        throw .noMember
      }
      self = .member(line)
    }
  }
}

extension ClassLine {
  fileprivate init?(_ line: ArraySlice<UInt8>) {
    // a second colon is another line's, put behind this one
    guard line.last == UInt8(ascii: ":"), let (original, obfuscated) = sides(of: line.dropLast()),
      line.dropLast().index(where: { $0 == UInt8(ascii: ":") }) == nil
    else {
      return nil
    }
    self.init(original: original, obfuscated: obfuscated)
  }
}

extension LineOfAClass {
  fileprivate init?(member line: ArraySlice<UInt8>) {
    guard let (whole, obfuscated) = sides(of: line) else {
      return nil
    }
    var left = whole
    var minified = MinifiedLines.unwritten
    if let first = left.first, isDigit(first) {
      guard let start = left.takeNumber(), left.take(":"), let end = left.takeNumber(),
        left.take(":")
      else {
        return nil
      }
      minified = start == 0 && end == 0 ? .zero : .lines(min(start, end)...max(start, end))
    }
    guard let space = left.index(where: isWhitespace), space > left.startIndex else {
      return nil
    }
    let returnType = left[..<space]
    left = trimmingWhitespace(left[space...])
    guard let open = left.index(where: { $0 == UInt8(ascii: "(") }) else {
      self = .field
      return
    }
    let qualifiedName = left[..<open]
    left = left[(open + 1)...]
    guard !qualifiedName.isEmpty, let close = left.index(where: { $0 == UInt8(ascii: ")") }) else {
      return nil
    }
    let arguments = left[..<close]
    left = left[(close + 1)...]
    var original: ClosedRange<Int>?
    switch minified {
    case .lines(let lines): original = lines
    case .zero: original = 0...0
    case .unwritten: break
    }
    if left.take(":") {
      guard let start = left.takeNumber() else {
        return nil
      }
      var end = start
      if left.take(":") {
        guard let written = left.takeNumber() else {
          return nil
        }
        end = written
      }
      original = min(start, end)...max(start, end)
    }
    guard left.isEmpty else {
      return nil
    }
    let dot = qualifiedName.lastIndex(of: UInt8(ascii: "."))
    self = .method(
      MethodLine(
        returnType: returnType, name: dot.map { qualifiedName[($0 + 1)...] } ?? qualifiedName,
        originalClass: dot.map { qualifiedName[..<$0] }, arguments: arguments,
        obfuscated: obfuscated, minified: minified, original: original))
  }
}

/// What stands before a line's last arrow and what after it, neither of them empty.
private func sides(of line: ArraySlice<UInt8>)
  -> (left: ArraySlice<UInt8>, right: ArraySlice<UInt8>)?
{
  let bytes = line.span
  var head = bytes.count - 1
  // bounded: one pass over a line whose bytes its reader drew, from the end where the shorter name stands
  while head > 0 {
    if bytes[head] == UInt8(ascii: ">"), bytes[head - 1] == UInt8(ascii: "-") {
      let left = trimmingWhitespace(line.prefix(head - 1))
      let right = trimmingWhitespace(line.dropFirst(head + 1))
      return left.isEmpty || right.isEmpty ? nil : (left, right)
    }
    head -= 1
  }
  return nil
}

func trimmingWhitespace(_ line: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
  let bytes = line.span
  var (start, end) = (0, bytes.count)
  // bounded: one pass over a line whose bytes its reader drew, and so is the next
  while start < end, isWhitespace(bytes[start]) {
    start += 1
  }
  // bounded: the same pass, from the other end
  while start < end, isWhitespace(bytes[end - 1]) {
    end -= 1
  }
  return line[(line.startIndex + start)..<(line.startIndex + end)]
}

private func isNewline(_ byte: UInt8) -> Bool {
  byte == UInt8(ascii: "\r") || byte == UInt8(ascii: "\n")
}

/// A space, a tab, a vertical tab or a form feed: a line holds no newline.
private func isWhitespace(_ byte: UInt8) -> Bool {
  byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == 0x0B || byte == 0x0C
}

private func isDigit(_ byte: UInt8) -> Bool {
  byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
}

extension ArraySlice<UInt8> {
  /// `firstIndex(where:)`, in a third of its time.
  @inline(__always)
  fileprivate func index(where matches: (UInt8) -> Bool) -> Int? {
    let bytes = span
    // bounded: one pass over a line, or up to its end, whose bytes its reader draws
    for i in bytes.indices where matches(bytes[i]) {
      return startIndex + i
    }
    return nil
  }

  fileprivate mutating func take(_ character: Unicode.Scalar) -> Bool {
    guard first == UInt8(ascii: character) else {
      return false
    }
    removeFirst()
    return true
  }

  /// Nil where no digit stands first, or for a number past Int's.
  fileprivate mutating func takeNumber() -> Int? {
    let digits = prefix(while: isDigit)
    guard let value = decimal(digits) else {
      return nil
    }
    self = self[digits.endIndex...]
    return value
  }
}

/// Digits alone: Int(_:) would take a sign.
func decimal(_ digits: some Collection<UInt8>) -> Int? {
  guard !digits.isEmpty else {
    return nil
  }
  var value = 0
  // bounded: digits whose bytes the caller drew
  for digit in digits {
    guard isDigit(digit) else {
      return nil
    }
    let (times10, overflow) = value.multipliedReportingOverflow(by: 10)
    let (sum, overflowSum) = times10.addingReportingOverflow(Int(digit - UInt8(ascii: "0")))
    if overflow || overflowSum {
      return nil
    }
    value = sum
  }
  return value
}
