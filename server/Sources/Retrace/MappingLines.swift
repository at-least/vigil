// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; BSD-3-Clause (THIRD_PARTY_NOTICES.md).

import Budget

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
/// It keeps none of them. A comment, and a header before the first class, say nothing of a class.
struct MappingLines {
  private var lines: Lines
  /// The class's line that ended the class before it.
  private var ahead: ClassLine?

  init(_ mapping: [UInt8]) {
    lines = Lines(mapping)
  }

  /// The next class's line, past what is left of the class before it; nil at the mapping's end.
  mutating func nextClass(budget: inout WorkBudget) throws(TooMuchWork) -> ClassLine? {
    if let ahead {
      self.ahead = nil
      return ahead
    }
    // bounded: a turn a line, whose bytes `next` draws
    while let line = try lines.next(budget: &budget) {
      if case .class(let line)? = Line(line) {
        return line
      }
    }
    return nil
  }

  /// The next line of the class that `nextClass` answered; nil at its end.
  mutating func nextOfClass(budget: inout WorkBudget) throws(TooMuchWork) -> LineOfAClass? {
    // bounded: a turn a line, whose bytes `next` draws
    while let line = try lines.next(budget: &budget) {
      switch Line(line) {
      case .class(let line):
        ahead = line
        return nil
      case .ofAClass(let line): return line
      case .comment, .blank, nil: continue
      }
    }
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
  case ofAClass(LineOfAClass)
  case comment
  case blank

  /// Nil for a line of no form that a mapping has. White space around an arrow and at a line's end is passed over, as R8's
  /// own reader does, and a name may hold a space, as a Kotlin function's between backticks does on Android 11 and later.
  init?(_ line: ArraySlice<UInt8>) {
    let text = trimmingWhitespace(line)
    guard let first = text.first else {
      self = .blank
      return
    }
    if first == UInt8(ascii: "#") {
      let comment = trimmingWhitespace(text.dropFirst())
      self = comment.first == UInt8(ascii: "{") ? .ofAClass(.header(comment)) : .comment
      return
    }
    guard (try? UTF8Span(validating: text.span)) != nil else {
      return nil
    }
    if text.startIndex == line.startIndex {
      guard let line = ClassLine(text) else {
        return nil
      }
      self = .class(line)
    } else {
      guard let line = LineOfAClass(member: text) else {
        return nil
      }
      self = .ofAClass(line)
    }
  }
}

extension ClassLine {
  fileprivate init?(_ line: ArraySlice<UInt8>) {
    guard line.last == UInt8(ascii: ":"), let (original, obfuscated) = sides(of: line.dropLast())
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
