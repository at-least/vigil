// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; BSD-3-Clause (THIRD_PARTY_NOTICES.md).

import Budget

/// The most calls one obfuscated frame becomes, the innermost, each inlined into the next: a mapping may write any number of
/// entries for one line. R8 inlines some tens at the most. A guess, measured on no app.
let maxFramesPerFrame = 1_024

/// The most methods written out of a call that is one of several; the others are counted. R8 gives a name to several methods
/// of a class whose arguments differ, some of them to hundreds. A guess, measured on no app.
let maxMethodsPerCall = 4

/// The most lines written out of a method that is at one of several; the others are counted. An entry with no lines of its own
/// may stand for each line of a method. A guess, measured on no app.
let maxLinesPerMethod = 4

/// A frame's names as a mapping knows them.
struct Lookup: Hashable {
  /// The obfuscated class.
  var className: NameID
  /// Nil for a method the mapping has no name of.
  var method: NameID?
  var line: Int?
}

/// A call that a frame stands for, by the names' numbers. It is one of its methods, which are alternatives: none called
/// another.
struct MappedCall {
  struct Method: Hashable {
    var className: NameID
    /// Nil: the method as the frame was sent, of which the mapping knows the class alone.
    var name: NameID?
  }

  /// Each method once, whatever its arguments, the first `maxMethodsPerCall` in the order retrace gives them.
  var methods: [(method: Method, file: SourceFile, lines: MappedLines)]
  var methodsLeftOut: Int
  /// Some of what the frame may be holds no call here, as it is a chain of fewer.
  var mayBeNone: Bool
}

/// The lines that a method of a call may be at.
struct MappedLines {
  /// The first `maxLinesPerMethod`, each once.
  var first: [Int]
  var leftOut: Int
}

/// A frame's source file, by what it is made of: the frames of one class share it, and its name is made once.
enum SourceFile: Hashable {
  case written(NameID)
  /// The outer class's name with the extension of `beside`, the file a header gives the frame's own class.
  case guessed(of: NameID, beside: NameID?)
  case outerClass(of: NameID)
}

enum Answer {
  case unknown
  /// The frame is an outline's, a part of several methods that R8 moved into one of its own.
  case outline
  /// A synthesized method, or a frame that a rewrite rule removes.
  case leftOut
  /// Innermost first, each called by the next, and how many more there are outside them.
  case calls([MappedCall], leftOut: Int)

  /// What it holds: its calls, and the lists of the methods of each and of their lines.
  var held: Int {
    guard case .calls(let calls, _) = self else {
      return 0
    }
    // bounded: at most maxFramesPerFrame calls, each of maxMethodsPerCall methods
    return calls.reduce(bytesPerObject) { sum, call in
      sum + inArray(MappedCall.self) + bytesPerObject
        + call.methods.count
        * (inArray((method: MappedCall.Method, file: SourceFile, lines: MappedLines).self)
          + bytesPerObject + maxLinesPerMethod * inArray(Int.self))
    }
  }
}

extension Mapping {
  /// `rewritingFor`: the thrown class's descriptor while rewrite rules apply; `outlinePosition`: where the outline that the
  /// frame called stood in itself. Draws a step for each member of the method's name, each of which it weighs, and the bytes
  /// of all that it works with, which it gives back: what the answer holds is its caller's to draw.
  func remap(
    _ frame: Lookup, rewritingFor thrownDescriptor: NameID?, outlinePosition: Int?,
    budget: inout WorkBudget
  ) throws(TooMuchWork) -> Answer {
    let before = budget.bytesSpent
    defer { budget.letGo(budget.bytesSpent - before) }
    guard let mapped = classes[frame.className] else {
      return .unknown
    }
    let members = frame.method.flatMap { mapped.members[$0] } ?? []
    if let member = members.first, facts.isOutline(member.key) {
      return .outline
    }
    var line = frame.line
    if let outlinePosition {
      line =
        try callsiteLine(of: members, at: line, position: outlinePosition, budget: &budget) ?? line
    }
    let entries = Entries(
      of: members, in: mapped, mapping: self, line: line, lineSent: frame.line)
    let choices = try entries.choices(rewritingFor: thrownDescriptor, budget: &budget)
    guard let choices else {
      return .calls([entries.callOfTheClassAlone()], leftOut: 0)
    }
    if choices.isEmpty {
      return .leftOut
    }
    return try entries.calls(of: choices, budget: &budget)
  }

  /// The line of the frame that called an outline, which a header of the entry that stands for it gives for where the
  /// outline stood: 0 where R8 knows none, which is looked for as it stands and is none that a frame has.
  private func callsiteLine(
    of members: [Member], at line: Int?, position: Int, budget: inout WorkBudget
  ) throws(TooMuchWork) -> Int? {
    for member in members {
      try budget.step()
      if member.minified == .unwritten || member.minified.hold(line),
        let line = member.outlineCallsites[position]
      {
        return line
      }
    }
    return nil
  }
}

/// The entries of the methods that one obfuscated name of a class stands for, asked for a frame of it at `line`. That is the
/// frame's own, `lineSent`, or for one that called an outline the line that its mapping has for it.
///
/// Entries that follow one another with the same lines are a chain: each but the first is the method that the one before it
/// was inlined into. Where several chains stand for the frame, it is one of them, a choice.
private struct Entries {
  let members: [Member]
  let mapped: MappedClass
  let mapping: Mapping
  /// Nil for a frame that says none.
  let line: Int?
  /// What is said where the mapping gives no line of its own, as retrace does.
  let lineSent: Int?

  init(
    of members: [Member], in mapped: MappedClass, mapping: Mapping, line: Int?, lineSent: Int?
  ) {
    self.members = members
    self.mapped = mapped
    self.mapping = mapping
    self.line = line
    self.lineSent = lineSent
  }

  /// A chain that stands for the frame.
  struct Choice {
    /// The chain's innermost entry.
    var top: Int
    /// The entries whose calls the frame is, from the innermost on; the first of them is not synthesized.
    var rest: Range<Int>
  }

  /// What the frame is one of.
  struct Choices {
    var all: [Choice]
    /// Whether the frame's own missing line leaves open which line a choice is at.
    var haveNoLine: Bool
    var isEmpty: Bool { all.isEmpty }
  }

  private var facts: Facts { mapping.facts }

  func callOfTheClassAlone() -> MappedCall {
    MappedCall(
      methods: [
        (
          MappedCall.Method(className: mapped.original, name: nil), file(of: mapped.original),
          MappedLines(first: lineSent.map { [$0] } ?? [], leftOut: 0)
        )
      ], methodsLeftOut: 0, mayBeNone: false)
  }

  /// A method that R8 gave the name to: the last of a chain, as the others were inlined into it.
  private struct Outermost: Hashable, BitwiseCopyable {
    let method: MethodKey
    let returnType: NameID
  }

  /// What tells the methods of one obfuscated name of a class apart.
  private struct Types: Hashable, BitwiseCopyable {
    let arguments: NameID
    let returned: NameID

    init(of member: Member) {
      arguments = member.key.arguments
      returned = member.returnType
    }
  }

  /// The chains that stand for the frame, in the order that retrace gives them; nil where the entries say nothing of its line
  /// but the class. A synthesized method is left out of a chain, as are the innermost calls that its rewrite rules remove,
  /// and a chain that holds nothing else is no choice.
  ///
  /// Of each method the first chain that holds the line answers. With none that does, each entry with no lines does; and for a
  /// frame that says no line, of each method that has no chain for that, its first entry with no lines. A frame with no line
  /// that nothing stands for is one of the methods themselves: of those of the same types, which R8 made one method of the
  /// obfuscated class, the first, as retrace answers.
  func choices(rewritingFor thrown: NameID?, budget: inout WorkBudget) throws(TooMuchWork)
    -> Choices?
  {
    guard !members.isEmpty else {
      return nil
    }
    let chains = try chains(budget: &budget)
    try budget.allocate(
      chains.count
        * (inArray(Choice.self) + inTable(Outermost.self, Void.self)
          + inTable(Types.self, Void.self)))
    var standing: [Range<Int>] = []
    // lookup: whether a method has a chain already
    var seen: Set<Outermost> = []
    for chain in chains {
      try budget.step()
      if members[chain.lowerBound].minified.hold(line), seen.insert(outermost(chain)).inserted {
        standing.append(chain)
      }
    }
    if line == nil || standing.isEmpty {
      for chain in chains {
        try budget.step()
        if members[chain.lowerBound].minified == .unwritten,
          seen.insert(outermost(chain)).inserted || line != nil
        {
          standing.append(chain)
        }
      }
    }
    if standing.isEmpty {
      guard line == nil else {
        return nil
      }
      // lookup: whether a method of these types was met
      var types: Set<Types> = []
      for chain in chains {
        try budget.step()
        let last = members[chain.upperBound - 1]
        if types.insert(Types(of: last)).inserted {
          standing.append(chain.upperBound - 1..<chain.upperBound)
        }
      }
      return try kept(standing, rewritingFor: nil, haveNoLine: true, budget: &budget)
    }
    let isOneOfLines = members[standing[0].lowerBound].isAtOneOfItsLines
    return try kept(
      standing, rewritingFor: thrown,
      haveNoLine: line == nil && (standing.count > 1 || isOneOfLines), budget: &budget)
  }

  private func outermost(_ chain: Range<Int>) -> Outermost {
    let member = members[chain.upperBound - 1]
    return Outermost(method: member.key, returnType: member.returnType)
  }

  private func chains(budget: inout WorkBudget) throws(TooMuchWork) -> [Range<Int>] {
    try budget.allocate(members.count * inArray(Range<Int>.self))
    var chains: [Range<Int>] = []
    for i in members.indices {
      try budget.step()
      if let last = chains.last, members[i].minified != .unwritten,
        members[last.lowerBound].minified == members[i].minified
      {
        chains[chains.count - 1] = last.lowerBound..<i + 1
      } else {
        chains.append(i..<i + 1)
      }
    }
    return chains
  }

  private func kept(
    _ chains: [Range<Int>], rewritingFor thrown: NameID?, haveNoLine: Bool,
    budget: inout WorkBudget
  ) throws(TooMuchWork) -> Choices {
    var choices: [Choice] = []
    for chain in chains {
      try budget.step()
      let removed = try framesRemoved(from: chain, rewritingFor: thrown, budget: &budget)
      let rest = try withoutSynthesized(chain.dropFirst(removed), budget: &budget)
      if !rest.isEmpty {
        choices.append(Choice(top: chain.lowerBound, rest: rest))
      }
    }
    return Choices(
      all: try sorted(choices, haveNoLine: haveNoLine, budget: &budget), haveNoLine: haveNoLine)
  }

  private func framesRemoved(
    from chain: Range<Int>, rewritingFor thrown: NameID?, budget: inout WorkBudget
  ) throws(TooMuchWork) -> Int {
    guard let thrown else {
      return 0
    }
    var removed = 0
    for i in chain {
      try budget.step()
      for rule in members[i].rewriteRules {
        try budget.step(rule.conditions.count)
        if rule.matches(thrown: thrown) {
          // saturates: a sum past Int.max removes every frame instead of trapping
          let (sum, overflow) = removed.addingReportingOverflow(rule.framesRemoved)
          removed = overflow ? .max : sum
        }
      }
    }
    return removed
  }

  /// `rest` from its first entry on that is not synthesized.
  private func withoutSynthesized(_ rest: Range<Int>, budget: inout WorkBudget)
    throws(TooMuchWork) -> Range<Int>
  {
    var rest = rest
    while let first = rest.first {
      try budget.step()
      guard facts.isSynthesized(members[first].key) else {
        return rest
      }
      rest = rest.dropFirst()
    }
    return rest
  }

  /// By the innermost call's class, name, return type, arguments and line, as retrace orders them; those that are alike stay
  /// in the mapping's order.
  private func sorted(_ choices: [Choice], haveNoLine: Bool, budget: inout WorkBudget)
    throws(TooMuchWork) -> [Choice]
  {
    guard choices.count > 1 else {
      return choices
    }
    let ranks = try ranks(ofTheNamesOf: choices, budget: &budget)
    var keyed: [(key: [Int], choice: Choice)] = []
    for choice in choices {
      try budget.step()
      let member = members[choice.rest.lowerBound]
      let names = [member.key.className, member.key.name, member.returnType, member.key.arguments]
      let line = lines(of: choice, haveNoLine: haveNoLine)?.lowerBound ?? 0
      typealias Keyed = (key: [Int], choice: Choice)
      try budget.allocate(
        inArray(Keyed.self) + inSort(Keyed.self) + bytesPerObject + 5 * inArray(Int.self))
      // bounded: four names and a line
      keyed.append((names.map { ranks[$0] ?? 0 } + [line], choice))
    }
    try budget.step(keyed.count * levels(ofSorting: keyed.count))
    // the sort is stable
    return keyed.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map(\.choice)
  }

  /// The place of each name that the innermost calls hold among them all, by its bytes: a name that many share is compared
  /// once.
  // lookup: a name's place, by its number
  private func ranks(ofTheNamesOf choices: [Choice], budget: inout WorkBudget)
    throws(TooMuchWork) -> [NameID: Int]
  {
    // lookup: a name's place, by its number
    var ranks: [NameID: Int] = [:]
    var names: [NameID] = []
    var bytes = 0
    for choice in choices {
      try budget.step(4)
      let member = members[choice.rest.lowerBound]
      // bounded: four names
      for name in [
        member.key.className, member.key.name, member.returnType, member.key.arguments,
      ] where ranks.updateValue(0, forKey: name) == nil {
        names.append(name)
        bytes += mapping.names[name].count
      }
    }
    try budget.allocate(
      names.count
        * (inArray(NameID.self) + inSort(NameID.self) + inTable(NameID.self, Int.self)))
    let (steps, overflow) = bytes.multipliedReportingOverflow(by: levels(ofSorting: names.count))
    try budget.step(overflow ? .max : steps)
    let sorted = names.sorted { mapping.names[$0].lexicographicallyPrecedes(mapping.names[$1]) }
    for (place, name) in sorted.enumerated() {
      try budget.step()
      ranks[name] = place
    }
    return ranks
  }

  /// The lines that the first entry left of `choice` may be at; nil where none is known. Only a chain's innermost call may be
  /// at one of several: what is inlined into a method is so at one line of it.
  private func lines(of choice: Choice, haveNoLine: Bool) -> ClosedRange<Int>? {
    let member = members[choice.rest.lowerBound]
    if haveNoLine {
      return nil
    }
    guard let original = member.original else {
      return lineSent.map { $0...$0 }
    }
    let first = max(original.lowerBound, 1)
    guard let line, original.lowerBound != original.upperBound else {
      return original.upperBound > 0 ? first...first : nil
    }
    if choice.rest.lowerBound == choice.top, member.isAtOneOfItsLines {
      return first...original.upperBound
    }
    guard case .lines(let minified) = member.minified else {
      return first...first
    }
    // past Int.max the line wraps, and one below 1 is none
    let at = original.lowerBound &+ line &- minified.lowerBound
    return at > 0 ? at...at : nil
  }

  /// The calls that the frame is: at each place of a chain, counted from the innermost, one of the choices' calls there.
  func calls(of choices: Choices, budget: inout WorkBudget) throws(TooMuchWork) -> Answer {
    var calls: [MappedCall] = []
    var leftOut = 0
    var left = choices.all
    while !left.isEmpty {
      try budget.step()
      var call = CallBeingRead()
      var longer: [Choice] = []
      for choice in left {
        try budget.step()
        if calls.count < maxFramesPerFrame {
          let key = members[choice.rest.lowerBound].key
          try call.add(
            MappedCall.Method(className: key.className, name: key.name),
            at: lines(of: choice, haveNoLine: choices.haveNoLine), budget: &budget)
        }
        let rest = try withoutSynthesized(choice.rest.dropFirst(), budget: &budget)
        if !rest.isEmpty {
          longer.append(Choice(top: choice.top, rest: rest))
        }
      }
      if calls.count < maxFramesPerFrame {
        try budget.allocate(inArray(MappedCall.self))
        calls.append(
          try call.read(
            isOneOfAll: left.count == choices.all.count, budget: &budget
          ) { file(of: $0) })
      } else {
        leftOut += 1
      }
      left = longer
    }
    return .calls(calls, leftOut: leftOut)
  }

  private func file(of className: NameID) -> SourceFile {
    if let written = facts.sourceFile(of: className) {
      return mapping.names[written].elementsEqual("R8$$SyntheticClass".utf8)
        ? .outerClass(of: className) : .written(written)
    }
    return .guessed(of: className, beside: facts.sourceFile(of: mapped.original))
  }
}

/// The compares that each of `count` values takes part in as they are sorted.
private func levels(ofSorting count: Int) -> Int { Int.bitWidth - count.leadingZeroBitCount }

/// The choices at one place of a frame's chains, as they are gathered into a call.
private struct CallBeingRead {
  private struct Method {
    let method: MappedCall.Method
    /// What its choices may be at.
    var lines: [ClosedRange<Int>] = []
    /// Whether one of its choices has no line that is known.
    var lacksALine = false
  }

  /// The first `maxMethodsPerCall`.
  private var methods: [Method] = []
  // lookup: whether a method was counted
  private var seen: Set<MappedCall.Method> = []

  mutating func add(
    _ method: MappedCall.Method, at lines: ClosedRange<Int>?, budget: inout WorkBudget
  ) throws(TooMuchWork) {
    try budget.allocate(inTable(MappedCall.Method.self, Void.self) + inArray(ClosedRange<Int>.self))
    if seen.insert(method).inserted, methods.count < maxMethodsPerCall {
      methods.append(Method(method: method))
    }
    // bounded: at most maxMethodsPerCall
    guard let i = methods.firstIndex(where: { $0.method == method }) else {
      return
    }
    if let lines {
      methods[i].lines.append(lines)
    } else {
      methods[i].lacksALine = true
    }
  }

  func read(
    isOneOfAll: Bool, budget: inout WorkBudget, file: (NameID) -> SourceFile
  ) throws(TooMuchWork) -> MappedCall {
    var read = MappedCall(
      methods: [], methodsLeftOut: seen.count - methods.count, mayBeNone: !isOneOfAll)
    for method in methods {
      try budget.step()
      read.methods.append(
        (
          method.method, file(method.method.className),
          // one that is not known leaves the others no answer either
          method.lacksALine
            ? MappedLines(first: [], leftOut: 0)
            : try MappedLines(of: method.lines, budget: &budget)
        ))
    }
    return read
  }
}

extension MappedLines {
  /// Each line of `ranges` once, in their order.
  fileprivate init(of ranges: [ClosedRange<Int>], budget: inout WorkBudget) throws(TooMuchWork) {
    first = []
    // bounded: past the lines it has already, each range gives at most maxLinesPerMethod
    for range in ranges {
      var line = range.lowerBound
      // bounded: a turn a line that is kept, before it or now
      while first.count < maxLinesPerMethod {
        if !first.contains(line) {
          first.append(line)
        }
        guard line < range.upperBound else {
          break
        }
        line += 1
      }
    }
    try budget.step(ranges.count * levels(ofSorting: ranges.count))
    var count = 0
    var last = 0
    for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
      try budget.step()
      if range.upperBound > last {
        count += range.upperBound - max(last, range.lowerBound - 1)
        last = range.upperBound
      }
    }
    leftOut = count - first.count
  }
}

extension Member {
  /// Whether a frame that it stands for may be at any of its original lines: they are several, and its own lines do not tell
  /// them apart.
  fileprivate var isAtOneOfItsLines: Bool {
    guard let original, original.lowerBound != original.upperBound else {
      return false
    }
    guard let minified = minified.lines else {
      return true
    }
    return minified.upperBound - minified.lowerBound != original.upperBound - original.lowerBound
  }
}

extension RewriteRule {
  func matches(thrown descriptor: NameID) -> Bool {
    conditions.allSatisfy { condition in
      switch condition {
      case .throwsException(let thrown):
        thrown == descriptor
      case .unknown:
        false
      }
    }
  }
}

func descriptor(ofClass className: String) -> [UInt8] {
  Array("L".utf8)
    + className.utf8.map { $0 == UInt8(ascii: ".") ? UInt8(ascii: "/") : $0 } + Array(";".utf8)
}

extension Mapping {
  /// The name of `file`, made anew. Draws its bytes, and a step for each byte of the names it is made of.
  func name(of file: SourceFile, budget: inout WorkBudget) throws(TooMuchWork) -> String {
    let made: [UInt8]
    switch file {
    case .written(let id):
      try budget.step(names[id].count)
      try budget.allocate(names[id].count)
      made = Array(names[id])
    case .outerClass(let className):
      try budget.step(names[className].count)
      try budget.allocate(names[className].count)
      made = Array(outerClass(of: simpleName(of: names[className])))
    case .guessed(let className, let reference):
      let reference = reference.map { names[$0] }
      let count = names[className].count + (reference?.count ?? 0)
      try budget.step(count)
      try budget.allocate(count + 5)
      made = guessedSourceFile(of: names[className], beside: reference)
    }
    return String(decoding: made, as: UTF8.self)
  }
}

private func simpleName(of className: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
  className.lastIndex(of: UInt8(ascii: ".")).map { className[($0 + 1)...] } ?? className
}

private func outerClass(of simpleName: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
  simpleName.prefix { $0 != UInt8(ascii: "$") }
}

private func guessedSourceFile(
  of className: ArraySlice<UInt8>, beside reference: ArraySlice<UInt8>?
) -> [UInt8] {
  let simpleName = simpleName(of: className)
  var rest = simpleName
  // bounded: the parts of a name whose bytes the caller drew
  while true {
    let segment = outerClass(of: rest)
    if segment.count > 2 && segment.suffix(2).elementsEqual("Kt".utf8) {
      return Array(segment.dropLast(2)) + Array(".kt".utf8)
    }
    guard segment.endIndex < rest.endIndex else {
      break
    }
    rest = rest[(segment.endIndex + 1)...]
  }
  let outer = Array(outerClass(of: simpleName))
  if let reference, let dot = reference.lastIndex(of: UInt8(ascii: ".")) {
    return outer + reference[dot...]
  }
  return outer + Array(".java".utf8)
}
