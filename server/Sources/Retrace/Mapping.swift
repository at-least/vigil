// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; BSD-3-Clause (THIRD_PARTY_NOTICES.md).

public import Budget
import Domain
import Foundation
import MarkRuns

/// The original classes, methods and lines that R8's mapping gives for the names it wrote.
public struct Mapping: Sendable {
  var names = Names()
  var classes: ClassTable = [:]
  var facts = Facts()

  /// Keeps `bytes` for as long as the mapping is kept, as its names are parts of it. Draws a step for each byte scanned
  /// or hashed, and the bytes of all it keeps beside `bytes`.
  public init(parsing bytes: [UInt8], budget: inout WorkBudget) throws(MappingError) {
    var mapping = Mapping()
    try MappingLines.read(bytes, budget: &budget) { (lines, budget) throws(TooMuchWork) in
      try mapping.read(&lines, budget: &budget)
    }
    self = mapping
  }

  private init() {}

  private mutating func read(_ lines: inout MappingLines, budget: inout WorkBudget)
    throws(TooMuchWork)
  {
    while let line = try lines.nextClass(budget: &budget) {
      try budget.step()
      try budget.allocate(
        inTable(NameID.self, MappedClass.self) + inTable(NameID.self, Facts.OfClass.self))
      let original = try names.add(line.original, budget: &budget)
      let obfuscated = try names.add(line.obfuscated, budget: &budget)
      facts.classes[original] = Facts.OfClass(sourceFile: nil, isSynthesized: false)
      // taken out while its members are added, so that none of them is copied; a class written twice keeps both parts'
      var mapped =
        classes.removeValue(forKey: obfuscated) ?? MappedClass(original: original, members: [:])
      mapped.original = original
      try readClass(&lines, into: &mapped, budget: &budget)
      classes[obfuscated] = mapped
    }
  }

  /// The lines of one class, up to the next one's. A header is about the class or the member above it, and nothing is kept
  /// of a field or of its headers.
  private mutating func readClass(
    _ lines: inout MappingLines, into mapped: inout MappedClass, budget: inout WorkBudget
  ) throws(TooMuchWork) {
    var isUnderTheClass = true
    var open: OpenMember?
    while let line = try lines.nextOfClass(budget: &budget) {
      try budget.step()
      switch line {
      case .method(let method):
        mapped.keep(open)
        isUnderTheClass = false
        open = try member(method, of: mapped.original, budget: &budget)
      case .field:
        mapped.keep(open)
        isUnderTheClass = false
        open = nil
      case .header(let json):
        guard isUnderTheClass || open != nil,
          let header = try r8Header(json, budget: &budget)
        else {
          continue
        }
        if isUnderTheClass {
          try take(header, ofClass: mapped.original, budget: &budget)
        } else {
          try open?.take(header, names: &names, facts: &facts, budget: &budget)
        }
      }
    }
    mapped.keep(open)
  }

  private mutating func member(
    _ line: MethodLine, of className: NameID, budget: inout WorkBudget
  ) throws(TooMuchWork) -> OpenMember {
    // an array of one member, its header with it, is the most a member takes
    try budget.allocate(32 + inArray(Member.self) + inTable(NameID.self, [Member].self))
    var className = className
    if let written = line.originalClass {
      className = try names.add(written, budget: &budget)
    }
    let key = MethodKey(
      className: className, name: try names.add(line.name, budget: &budget),
      arguments: try names.add(line.arguments, budget: &budget))
    return OpenMember(
      obfuscated: try names.add(line.obfuscated, budget: &budget),
      member: Member(
        key: key, returnType: try names.add(line.returnType, budget: &budget),
        minified: line.minified, original: line.original,
        outlineCallsites: [:], rewriteRules: []))
  }

  private mutating func take(
    _ header: R8Header, ofClass original: NameID, budget: inout WorkBudget
  ) throws(TooMuchWork) {
    switch header {
    case .sourceFile(let fileName):
      let bytes = Array(fileName.utf8)
      try budget.allocate(bytes.count)
      facts.classes[original]?.sourceFile = try names.add(bytes[...], budget: &budget)
    case .synthesized:
      facts.classes[original]?.isSynthesized = true
    case .other, .outline, .outlineCallsite, .rewriteFrame:
      break
    }
  }
}

/// A member whose headers are being read: it is put into its class's table once they are.
private struct OpenMember {
  let obfuscated: NameID
  var member: Member

  mutating func take(
    _ header: R8Header, names: inout Names, facts: inout Facts, budget: inout WorkBudget
  ) throws(TooMuchWork) {
    switch header {
    case .synthesized:
      try budget.allocate(inTable(MethodKey.self, Facts.OfMethod.self))
      facts.methods[member.key, default: Facts.OfMethod()].isSynthesized = true
    case .outline:
      try budget.allocate(inTable(MethodKey.self, Facts.OfMethod.self))
      facts.methods[member.key, default: Facts.OfMethod()].isOutline = true
    case .rewriteFrame(let conditions, let actions):
      if let rule = try RewriteRule(
        conditions: conditions, actions: actions, names: &names, budget: &budget)
      {
        try budget.allocate(inArray(RewriteRule.self))
        member.rewriteRules.append(rule)
      }
    case .outlineCallsite(let positions):
      try budget.allocate(positions.count * inTable(Int.self, Int.self))
      // lookup: read by outline position
      var lines: [Int: Int] = [:]
      for (position, line) in positions {
        try budget.step(1 + position.utf8.count)
        if let position = decimal(position.utf8), let line = Int(exactly: line.value) {
          lines[position] = line
        }
      }
      if !lines.isEmpty {
        member.outlineCallsites = lines
      }
    case .other, .sourceFile:
      break
    }
  }
}

extension MappedClass {
  fileprivate mutating func keep(_ open: OpenMember?) {
    if let open {
      members[open.obfuscated, default: []].append(open.member)
    }
  }
}

// lookup: read by a frame's obfuscated class name
typealias ClassTable = [NameID: MappedClass]

struct MappedClass: Sendable {
  var original: NameID
  /// Each name's members in file order.
  // lookup: read by a frame's obfuscated method name
  var members: [NameID: [Member]]
}

struct Member: Sendable {
  var key: MethodKey
  var returnType: NameID
  var minified: MinifiedLines
  /// One line where the mapping gives one, 0 for a call whose line it does not know; nil where it gives none, and the
  /// frame's own is right.
  var original: ClosedRange<Int>?
  // lookup: read by outline position
  var outlineCallsites: [Int: Int]
  var rewriteRules: [RewriteRule]
}

/// The lines of the obfuscated method that an entry is about.
enum MinifiedLines: Equatable, Sendable {
  /// It stands for a frame whose line no other entry of the name holds.
  case unwritten
  /// 0:0
  case zero
  /// From 0 on, it is also about a frame that says no line.
  case lines(ClosedRange<Int>)

  /// Whether they hold `line`, nil for a frame that says none, which stands at 0 of a mapping, as the caller of an outline does
  /// whose header gives no line: 0:0 holds that alone.
  func hold(_ line: Int?) -> Bool {
    switch self {
    case .unwritten: false
    case .zero: line ?? 0 == 0
    case .lines(let lines): lines.contains(line ?? 0)
    }
  }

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

/// What R8's headers say of the original classes and methods, looked up where a frame is answered: one may stand anywhere
/// in the file, after members of its class or method that were read before it.
struct Facts: Sendable {
  struct OfClass: Sendable {
    var sourceFile: NameID?
    var isSynthesized: Bool
  }

  struct OfMethod: Sendable {
    var isSynthesized = false
    var isOutline = false
  }

  // lookup: read by original class name
  var classes: [NameID: OfClass] = [:]
  /// Those of the methods a header says anything of.
  // lookup: read by method key
  var methods: [MethodKey: OfMethod] = [:]

  func sourceFile(of className: NameID) -> NameID? { classes[className]?.sourceFile }

  func isSynthesized(_ method: MethodKey) -> Bool {
    methods[method]?.isSynthesized ?? false || classes[method.className]?.isSynthesized ?? false
  }

  func isOutline(_ method: MethodKey) -> Bool { methods[method]?.isOutline ?? false }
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

/// Nil for JSON that is no header R8 writes. What is kept of a header is drawn where it is kept.
private func r8Header(_ json: ArraySlice<UInt8>, budget: inout WorkBudget) throws(TooMuchWork)
  -> R8Header?
{
  let decoding = json.count * bytesPerJSONByteDecoded
  try budget.allocate(decoding)
  try budget.step(stepsPerJSONDecoded)
  defer { budget.letGo(decoding) }
  guard isUTF8(json: json) else {
    return nil
  }
  return try? JSONDecoder().decode(
    R8Header.self, from: withoutLongMarkRuns(inJSON: Data(json)))
}

private enum R8Header: Decodable {
  case other
  case sourceFile(String)
  case synthesized
  case outline
  // lookup: read into a table by position
  case outlineCallsite([String: WholeNumber<UInt64>])
  case rewriteFrame(conditions: [String], actions: [String])

  private struct Key: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }

  /// The variant named by "id" needs its own fields, and ignores others; an unknown id is other. A list or an id of null is
  /// an empty one, and a file name of null says nothing; a repeated key takes its first, a position may be written 1.0 or
  /// 1e2, and a lone surrogate fails the header.
  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    func field<T: Decodable>(_ name: String, empty: T) throws -> T {
      let key = Key(stringValue: name)
      // decodeNil throws for an absent key, which fails the header
      return try container.decodeNil(forKey: key) ? empty : container.decode(T.self, forKey: key)
    }
    switch try field("id", empty: "") {
    case "sourceFile":
      self = try field("fileName", empty: String?.none).map(R8Header.sourceFile) ?? .other
    case "com.android.tools.r8.synthesized":
      self = .synthesized
    case "com.android.tools.r8.outline":
      self = .outline
    case "com.android.tools.r8.outlineCallsite":
      // lookup: read into a table by position
      let positions = try field("positions", empty: [String: WholeNumber<UInt64>]())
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
