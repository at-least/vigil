// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; BSD-3-Clause (THIRD_PARTY_NOTICES.md).

public import Budget
import Foundation

// Kept on purpose, as the upstream parser reads a file: an unreadable line is skipped, text after a class line's ':'
// is the next record, and bytes are read, not Characters, so "\r\n" is two newlines.

public struct Mapping: Sendable {
  var names = Names()
  var classes: ClassTable = [:]

  /// Keeps `data` for as long as the mapping is kept, as its names are parts of it. Draws a step for each byte scanned
  /// or hashed, and the bytes of all it keeps beside `data`.
  public init(parsing data: some Collection<UInt8>, budget: inout WorkBudget) throws(TooMuchWork) {
    var reading = MappingReading()
    try reading.read(Cursor(rest: ArraySlice(data)), budget: &budget)
    names = reading.names
    classes = reading.classes
  }
}

/// A mapping as its records are read in turn.
private struct MappingReading {
  var names = Names()
  var classes: ClassTable = [:]
  // lookup: read by original class name
  private var classFacts: [NameID: ClassFacts] = [:]
  /// Those of the methods a header says anything of.
  // lookup: read by method key
  private var methodFacts: [MethodKey: MethodFacts] = [:]
  private var current: (obfuscated: NameID, original: NameID)?
  /// The record an R8 header written right after it belongs to.
  private var headed: Headed?

  private enum Headed {
    case `class`(original: NameID)
    /// The last member of its obfuscated name in the current class.
    case method(MethodKey, obfuscated: NameID)
  }

  mutating func read(_ cursor: Cursor, budget: inout WorkBudget) throws(TooMuchWork) {
    var cursor = cursor
    let decoder = JSONDecoder()
    while true {
      try budget.step()
      cursor.skip(while: isNewline)
      if cursor.rest.isEmpty {
        break
      }
      var line = cursor
      let record = try record(&line, decoder: decoder, budget: &budget)
      // what a record that is none was scanned for as well, which may reach past its line
      try budget.step(line.scanned)
      guard let record else {
        cursor.scanned = 0
        cursor.skipLine()
        continue
      }
      cursor = line
      cursor.scanned = 0
      switch record {
      case .class(let original, let obfuscated):
        try startClass(original: original, obfuscated: obfuscated, budget: &budget)
      case .method(let method):
        guard current != nil else {
          // a member before any class empties the whole mapping, as the upstream parser gives up there
          self = MappingReading()
          return
        }
        try append(method, budget: &budget)
      case .r8(let header):
        try take(header, budget: &budget)
      case .ignored:
        headed = nil
      }
    }
    try setFacts(budget: &budget)
  }

  private mutating func startClass(
    original: ArraySlice<UInt8>, obfuscated: ArraySlice<UInt8>, budget: inout WorkBudget
  ) throws(TooMuchWork) {
    try budget.allocate(
      inTable(NameID.self, MappedClass.self) + inTable(NameID.self, ClassFacts.self))
    let original = try names.add(original, budget: &budget)
    let obfuscated = try names.add(obfuscated, budget: &budget)
    classes[obfuscated, default: MappedClass(original: original, sourceFile: nil, members: [:])]
      .original = original
    classFacts[original] = ClassFacts(sourceFile: nil, isSynthesized: false)
    current = (obfuscated, original)
    headed = .class(original: original)
  }

  private mutating func append(_ method: MethodLine, budget: inout WorkBudget) throws(TooMuchWork) {
    guard let current else {
      fatalError("a method appended with no class before it")
    }
    // an array of one member, its header with it, is the most a member takes
    try budget.allocate(32 + inArray(Member.self) + inTable(NameID.self, [Member].self))
    let originalClass: NameID?
    if let written = method.originalClass {
      originalClass = try names.add(written, budget: &budget)
    } else {
      originalClass = nil
    }
    let key = MethodKey(
      className: originalClass ?? current.original,
      name: try names.add(method.name, budget: &budget),
      arguments: try names.add(method.arguments, budget: &budget))
    let obfuscated = try names.add(method.obfuscated, budget: &budget)
    classes[current.obfuscated]?.members[obfuscated, default: []].append(
      Member(
        key: key, originalClass: originalClass, minified: method.minified,
        original: method.original, file: nil, isSynthesized: false, isOutline: false,
        outlineCallsites: [:], rewriteRules: []))
    headed = .method(key, obfuscated: obfuscated)
  }

  private mutating func take(_ header: R8Header, budget: inout WorkBudget) throws(TooMuchWork) {
    switch headed {
    case nil:
      return
    case .class(let original):
      switch header {
      case .sourceFile(let fileName):
        let bytes = Array(fileName.utf8)
        try budget.allocate(bytes.count)
        classFacts[original]?.sourceFile = try names.add(bytes[...], budget: &budget)
      case .synthesized:
        classFacts[original]?.isSynthesized = true
      case .other, .outline, .outlineCallsite, .rewriteFrame:
        break
      }
    case .method(let key, let obfuscated):
      switch header {
      case .synthesized:
        try budget.allocate(inTable(MethodKey.self, MethodFacts.self))
        methodFacts[key, default: MethodFacts()].isSynthesized = true
      case .outline:
        try budget.allocate(inTable(MethodKey.self, MethodFacts.self))
        methodFacts[key, default: MethodFacts()].isOutline = true
      case .rewriteFrame(let conditions, let actions):
        if let rule = try RewriteRule(
          conditions: conditions, actions: actions, names: &names, budget: &budget)
        {
          try budget.allocate(inArray(RewriteRule.self))
          updateLastMember(of: obfuscated) { $0.rewriteRules.append(rule) }
        }
      case .outlineCallsite(let positions):
        try budget.allocate(positions.count * inTable(Int.self, Int.self))
        // lookup: read by outline position
        var lines: [Int: Int] = [:]
        for (position, line) in positions {
          try budget.step(1 + position.utf8.count)
          if let position = decimal(position.utf8) {
            // wraps past Int.max, as the upstream's cast does, rather than dropping the position
            lines[position] = Int(truncatingIfNeeded: line)
          }
        }
        if !lines.isEmpty {
          updateLastMember(of: obfuscated) { $0.outlineCallsites = lines }
        }
      case .other, .sourceFile:
        break
      }
    }
  }

  private mutating func updateLastMember(of obfuscated: NameID, _ update: (inout Member) -> Void) {
    guard let current, let c = classes.index(forKey: current.obfuscated),
      let m = classes.values[c].members.index(forKey: obfuscated),
      let last = classes.values[c].members.values[m].indices.last
    else {
      fatalError("a header of a method that was not appended")
    }
    update(&classes.values[c].members.values[m][last])
  }

  /// Sets each class's file and each member's file, synthesized and outline flags, in place: they come from headers
  /// anywhere in the file, so they are set last.
  private mutating func setFacts(budget: inout WorkBudget) throws(TooMuchWork) {
    for c in classes.values.indices {
      try budget.step()
      classes.values[c].sourceFile = classFacts[classes.values[c].original]?.sourceFile
      for m in classes.values[c].members.values.indices {
        try budget.step()
        for i in classes.values[c].members.values[m].indices {
          try budget.step()
          let key = classes.values[c].members.values[m][i].key
          let (ofClass, ofMethod) = (classFacts[key.className], methodFacts[key])
          classes.values[c].members.values[m][i].file = ofClass?.sourceFile
          classes.values[c].members.values[m][i].isSynthesized =
            (ofMethod?.isSynthesized ?? false) || (ofClass?.isSynthesized ?? false)
          classes.values[c].members.values[m][i].isOutline = ofMethod?.isOutline ?? false
        }
      }
    }
  }
}

// lookup: read by a frame's obfuscated class name
typealias ClassTable = [NameID: MappedClass]

struct MappedClass: Sendable {
  var original: NameID
  var sourceFile: NameID?
  /// Each name's members in file order.
  // lookup: read by a frame's obfuscated method name
  var members: [NameID: [Member]]
}

struct Member: Sendable {
  var key: MethodKey
  /// nil: the frame's own class.
  var originalClass: NameID?
  var minified: MinifiedLines
  /// One line where the mapping gives one.
  var original: ClosedRange<Int>?
  var file: NameID?
  var isSynthesized: Bool
  var isOutline: Bool
  // lookup: read by outline position
  var outlineCallsites: [Int: Int]
  var rewriteRules: [RewriteRule]
}

/// An entry with no lines, or 0:0, stands for every line, and retrace answers each of the two its own way.
enum MinifiedLines: Equatable, Sendable {
  case unwritten
  case zero
  case lines(ClosedRange<Int>)

  var lines: ClosedRange<Int>? {
    if case .lines(let lines) = self {
      return lines
    }
    return nil
  }
}

/// Bitwise copyable, so no name's bytes can stand in it, which a class of many methods would hash for each of them.
struct MethodKey: Hashable, BitwiseCopyable, Sendable {
  var className: NameID
  var name: NameID
  var arguments: NameID
}

private struct MethodFacts {
  var isSynthesized = false
  var isOutline = false
}

private struct ClassFacts {
  var sourceFile: NameID?
  var isSynthesized: Bool
}

struct RewriteRule: Sendable {
  enum Condition: Sendable {
    case throwsException(descriptor: NameID)
    /// Never matches.
    case unknown
  }

  var conditions: [Condition]
  /// Actions other than removeInnerFrames are ignored.
  var framesRemoved: Int

  /// Nil for a rule that is malformed.
  init?(
    conditions: [String], actions: [String], names: inout Names, budget: inout WorkBudget
  ) throws(TooMuchWork) {
    if conditions.isEmpty || actions.isEmpty {
      return nil
    }
    self.conditions = []
    framesRemoved = 0
    for condition in conditions {
      try budget.step()
      // kept as the descriptor in it
      try budget.allocate(inArray(Condition.self) + condition.utf8.count)
      let condition = Array(condition.trimmingCharacters(in: .whitespacesAndNewlines).utf8)[...]
      if condition.isEmpty {
        return nil
      }
      if let descriptor = condition.between(prefix: "throws(", suffix: ")") {
        guard !descriptor.isEmpty else {
          return nil
        }
        self.conditions.append(
          .throwsException(descriptor: try names.add(descriptor, budget: &budget)))
      } else if condition.starts(with: "throws(".utf8) {
        return nil
      } else {
        self.conditions.append(.unknown)
      }
    }
    // bounded: the header's own actions, whose bytes were drawn as they were scanned
    for action in actions {
      let action = Array(action.trimmingCharacters(in: .whitespacesAndNewlines).utf8)[...]
      if action.isEmpty {
        return nil
      }
      if action.starts(with: "removeInnerFrames(".utf8) {
        guard let count = action.between(prefix: "removeInnerFrames(", suffix: ")").flatMap(decimal)
        else {
          return nil
        }
        // saturates: a sum past Int.max removes every frame instead of trapping
        let (sum, overflow) = framesRemoved.addingReportingOverflow(count)
        framesRemoved = overflow ? .max : sum
      }
    }
  }
}

extension ArraySlice<UInt8> {
  fileprivate func between(prefix: String, suffix: String) -> ArraySlice<UInt8>? {
    guard starts(with: prefix.utf8), count >= prefix.utf8.count + suffix.utf8.count,
      reversed().starts(with: suffix.utf8.reversed())
    else {
      return nil
    }
    return dropFirst(prefix.utf8.count).dropLast(suffix.utf8.count)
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

private enum Record {
  case `class`(original: ArraySlice<UInt8>, obfuscated: ArraySlice<UInt8>)
  case method(MethodLine)
  case r8(R8Header)
  /// A field or a comment: nothing retrace reads, but an R8 header after it belongs to neither.
  case ignored
}

private struct MethodLine {
  var name: ArraySlice<UInt8>
  var obfuscated: ArraySlice<UInt8>
  var originalClass: ArraySlice<UInt8>?
  var arguments: ArraySlice<UInt8>
  var minified: MinifiedLines
  var original: ClosedRange<Int>?
}

private func record(_ cursor: inout Cursor, decoder: JSONDecoder, budget: inout WorkBudget)
  throws(TooMuchWork) -> Record?
{
  var comment = cursor
  comment.skip(while: isASCIISpace)
  if comment.skip("#") {
    comment.skip(while: isASCIISpace)
    cursor = comment
    return cursor.rest.first == UInt8(ascii: "{")
      ? try r8Header(&cursor, decoder: decoder, budget: &budget) : header(&cursor)
  }
  cursor.scanned = comment.scanned
  if let first = cursor.rest.first, first == UInt8(ascii: " ") || first == UInt8(ascii: "\t") {
    return member(&cursor)
  }
  return classLine(&cursor)
}

private func header(_ cursor: inout Cursor) -> Record? {
  guard cursor.text(until: { $0 == UInt8(ascii: ":") || isNewline($0) }) != nil else {
    return nil
  }
  if cursor.skip(":"), cursor.text(until: isNewline) == nil {
    return nil
  }
  return .ignored
}

private func r8Header(_ cursor: inout Cursor, decoder: JSONDecoder, budget: inout WorkBudget)
  throws(TooMuchWork) -> Record?
{
  guard let json = cursor.text(until: isNewline) else {
    return nil
  }
  // what the decoder holds is let go with this call; what is kept of the header is drawn where it is kept
  try budget.checkRoom(for: json.count, times: bytesPerJSONByteDecoded)
  guard let header = try? decoder.decode(R8Header.self, from: Data(json))
  else {
    return nil
  }
  return .r8(header)
}

/// `[start:end:]type name[(arguments)[:originalStart[:originalEnd]]] -> obfuscated`, a method where it has arguments.
private func member(_ cursor: inout Cursor) -> Record? {
  cursor.skip(while: isASCIISpace)
  var minified = MinifiedLines.unwritten
  if let start = cursor.number() {
    guard cursor.skip(":"), let end = cursor.number(), cursor.skip(":") else {
      return nil
    }
    minified = start == 0 && end == 0 ? .zero : .lines(min(start, end)...max(start, end))
  }
  guard cursor.textOnLine(until: { $0 == UInt8(ascii: " ") }) != nil, cursor.skip(" "),
    let qualifiedName = cursor.textOnLine(until: {
      $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "(")
    })
  else {
    return nil
  }
  guard cursor.skip("(") else {
    guard cursor.skip(" -> "), cursor.text(until: isNewline) != nil else {
      return nil
    }
    return .ignored
  }
  guard let arguments = cursor.textOnLine(until: { $0 == UInt8(ascii: ")") }), cursor.skip(")")
  else {
    return nil
  }
  var original: ClosedRange<Int>?
  switch minified {
  case .lines(let lines):
    original = lines
  case .zero:
    original = 0...0
  case .unwritten:
    break
  }
  if cursor.skip(":") {
    guard let start = cursor.number() else {
      return nil
    }
    var end = start
    if cursor.skip(":") {
      guard let written = cursor.number() else {
        return nil
      }
      end = written
    }
    original = min(start, end)...max(start, end)
  }
  guard cursor.skip(" -> "), let obfuscated = cursor.text(until: isNewline) else {
    return nil
  }
  let dot = qualifiedName.lastIndex(of: UInt8(ascii: "."))
  return .method(
    MethodLine(
      name: dot.map { qualifiedName[($0 + 1)...] } ?? qualifiedName, obfuscated: obfuscated,
      originalClass: dot.map { qualifiedName[..<$0] }, arguments: arguments,
      minified: minified, original: original))
}

/// `original -> obfuscated:`; what follows the colon is read as the next record.
private func classLine(_ cursor: inout Cursor) -> Record? {
  guard let original = cursor.textOnLine(until: { $0 == UInt8(ascii: " ") }), cursor.skip(" -> "),
    let obfuscated = cursor.textOnLine(until: { $0 == UInt8(ascii: ":") }), cursor.skip(":")
  else {
    return nil
  }
  return .class(original: original, obfuscated: obfuscated)
}

private func isNewline(_ byte: UInt8) -> Bool {
  byte == UInt8(ascii: "\r") || byte == UInt8(ascii: "\n")
}

/// Leaves \v, which the upstream parser does not count as whitespace.
private func isASCIISpace(_ byte: UInt8) -> Bool {
  byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == 0x0C || isNewline(byte)
}

private func isDigit(_ byte: UInt8) -> Bool {
  byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
}

private struct Cursor {
  var rest: ArraySlice<UInt8>
  /// The bytes looked at since the cursor's owner set it to 0, which the owner draws.
  var scanned = 0

  init(rest: ArraySlice<UInt8>) {
    self.rest = rest
  }

  mutating func skip(while predicate: (UInt8) -> Bool) {
    let after = rest.drop(while: predicate)
    scanned += rest.count - after.count
    rest = after
  }

  mutating func skip(_ literal: String) -> Bool {
    guard rest.starts(with: literal.utf8) else {
      return false
    }
    rest = rest.dropFirst(literal.utf8.count)
    return true
  }

  mutating func skipLine() {
    let after =
      rest.firstIndex(where: isNewline).map { rest[($0 + 1)...] } ?? rest[rest.endIndex...]
    scanned += rest.count - after.count
    rest = after
  }

  /// The bytes up to the first `stop` or the end, if they are UTF-8.
  mutating func text(until stop: (UInt8) -> Bool) -> ArraySlice<UInt8>? {
    let end = rest.firstIndex(where: stop) ?? rest.endIndex
    let text = rest[..<end]
    scanned += text.count
    guard (try? UTF8Span(validating: text.span)) != nil else {
      return nil
    }
    rest = rest[end...]
    return text
  }

  /// As `text(until:)`, nil where a newline comes before `stop`.
  mutating func textOnLine(until stop: (UInt8) -> Bool) -> ArraySlice<UInt8>? {
    guard let text = text(until: { isNewline($0) || stop($0) }),
      !(rest.first.map(isNewline) ?? false)
    else {
      return nil
    }
    return text
  }

  mutating func number() -> Int? {
    let end = rest.firstIndex(where: { !isDigit($0) }) ?? rest.endIndex
    scanned += end - rest.startIndex
    guard let value = decimal(rest[..<end]) else {
      return nil
    }
    rest = rest[end...]
    return value
  }
}

private enum R8Header: Decodable {
  case other
  case sourceFile(String)
  case synthesized
  case outline
  // lookup: read into a table by position
  case outlineCallsite([String: UInt64])
  case rewriteFrame(conditions: [String], actions: [String])

  private struct Key: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }

  /// The variant named by "id" needs its own fields, null standing for empty, and ignores others; an unknown id is other;
  /// a repeated key takes its first, a position may be written 1.0 or 1e2, and a lone surrogate fails the header.
  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    func field<T: Decodable>(_ name: String, empty: T) throws -> T {
      let key = Key(stringValue: name)
      // decodeNil throws for an absent key, which fails the header
      return try container.decodeNil(forKey: key) ? empty : container.decode(T.self, forKey: key)
    }
    switch try field("id", empty: "") {
    case "sourceFile":
      self = .sourceFile(try field("fileName", empty: ""))
    case "com.android.tools.r8.synthesized":
      self = .synthesized
    case "com.android.tools.r8.outline":
      self = .outline
    case "com.android.tools.r8.outlineCallsite":
      // lookup: read into a table by position
      let positions = try field("positions", empty: [String: UInt64]())
      if container.contains(Key(stringValue: "outline")) {
        _ = try field("outline", empty: "")
      }
      self = .outlineCallsite(positions)
    case "com.android.tools.r8.rewriteFrame":
      self = .rewriteFrame(
        conditions: try field("conditions", empty: [String]()),
        actions: try field("actions", empty: [String]()))
    default:
      self = .other
    }
  }
}
