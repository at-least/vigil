// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; BSD-3-Clause (THIRD_PARTY_NOTICES.md).

import Budget

/// R8's catch-all range 0:65535 bounds a span; a wider one is malformed and maps to a single line.
private let maxSpanExpansion = 65535
/// The most frames one obfuscated frame becomes: a mapping of many members over a wide span would make billions.
let maxFramesPerFrame = 1_024

/// A frame's names as a mapping knows them. A line here may be 0 or below after an outline's callsite; only
/// `OriginalFrame` drops such a line.
struct Lookup {
  /// The obfuscated class, and once it is found the original one.
  var className: NameID
  /// Nil for a method the mapping has no name of.
  var method: NameID?
  var line: Int?
}

struct MappedFrame {
  var className: NameID
  /// Nil: the method as the frame was sent, of which the mapping knows the class alone.
  var method: NameID?
  var file: SourceFile
  var line: Int?
  var isSynthesized: Bool
}

/// A frame's source file, by what it is made of: the frames of one class share it, and its name is made once.
enum SourceFile: Hashable {
  case written(NameID)
  /// The outer class's name with the extension of `beside`, the file a header gives the frame's own class.
  case guessed(of: NameID, beside: NameID?)
  case outerClass(of: NameID)
}

enum Answer {
  case outline
  case unknown
  case known([MappedFrame])
}

extension Mapping {
  /// `rewritingFor`: the thrown class's descriptor while rewrite rules apply; `outlinePosition`: what an outline frame
  /// leaves for the next frame. Draws a step for each member of the method's name, each of which it weighs.
  func remap(
    _ frame: Lookup, rewritingFor thrownDescriptor: NameID?, outlinePosition: inout Int?,
    budget: inout WorkBudget
  ) throws(TooMuchWork) -> Answer {
    if let member = members(of: frame).first, facts.isOutline(member.key) {
      outlinePosition = frame.line ?? 0
      return .outline
    }
    var frame = frame
    if let position = outlinePosition {
      outlinePosition = nil
      if let line = try callsiteLine(of: frame, position: position, budget: &budget) {
        frame.line = line
      }
    }
    guard let mapped = classes[frame.className] else {
      return .unknown
    }
    let members = frame.method.flatMap { mapped.members[$0] } ?? []
    try budget.step(members.count)
    frame.className = mapped.original
    if members.isEmpty {
      return .known([mapped.classOnlyFrame(frame, in: self)])
    }
    var isCovered = false
    var removed = 0
    for member in members {
      try budget.step()
      guard member.covers(frame.line ?? 0) else {
        continue
      }
      isCovered = true
      if let thrownDescriptor {
        for rule in member.rewriteRules {
          try budget.step(rule.conditions.count)
          if rule.matches(thrown: thrownDescriptor) {
            // saturates: a sum past Int.max removes every frame instead of trapping
            let (sum, overflow) = removed.addingReportingOverflow(rule.framesRemoved)
            removed = overflow ? .max : sum
          }
        }
      }
    }
    let frames = Array(
      try mapped.frames(frame, members: members, in: self, budget: &budget).dropFirst(removed))
    if frames.isEmpty && !isCovered {
      return .unknown
    }
    return .known(frames)
  }

  private func members(of frame: Lookup) -> [Member] {
    frame.method.flatMap { classes[frame.className]?.members[$0] } ?? []
  }

  private func callsiteLine(of frame: Lookup, position: Int, budget: inout WorkBudget)
    throws(TooMuchWork) -> Int?
  {
    for member in members(of: frame) {
      try budget.step()
      if member.covers(frame.line ?? 0), let line = member.outlineCallsites[position] {
        return line
      }
    }
    return nil
  }
}

extension Member {
  func covers(_ line: Int) -> Bool {
    minified.lines.map { $0.contains(line) } ?? true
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

/// `mapping` is the one the class is of.
extension MappedClass {
  fileprivate func classOnlyFrame(_ frame: Lookup, in mapping: Mapping) -> MappedFrame {
    MappedFrame(
      className: frame.className, method: nil,
      file: .guessed(of: frame.className, beside: mapping.facts.sourceFile(of: original)),
      line: frame.line,
      isSynthesized: false)
  }

  private func memberFrame(_ frame: Lookup, member: Member, line: Int?, in mapping: Mapping)
    -> MappedFrame
  {
    let className = member.originalClass ?? frame.className
    return MappedFrame(
      className: className, method: member.key.name,
      file: .guessed(of: className, beside: mapping.facts.sourceFile(of: original)), line: line,
      isSynthesized: mapping.facts.isSynthesized(member.key))
  }

  fileprivate func frames(
    _ frame: Lookup, members: [Member], in mapping: Mapping, budget: inout WorkBudget
  ) throws(TooMuchWork) -> [MappedFrame] {
    guard let line = frame.line, line != 0 else {
      return try framesWithoutLine(
        frame, members: members, in: mapping, budget: &budget)
    }
    let hasLineInfo = members.contains { $0.minified.lines != nil }
    var mapped: [MappedFrame] = []
    for member in members {
      try budget.step()
      guard mapped.count < maxFramesPerFrame else {
        break
      }
      mapped += frames(
        frame, line: line, member: member, hasLineInfo: hasLineInfo, in: mapping
      )
      .prefix(maxFramesPerFrame - mapped.count)
    }
    if mapped.isEmpty && hasLineInfo {
      // no entry covers the line: only the class is remapped
      return [classOnlyFrame(frame, in: mapping)]
    }
    return mapped
  }

  private func frames(
    _ frame: Lookup, line: Int, member: Member, hasLineInfo: Bool, in mapping: Mapping
  ) -> [MappedFrame] {
    guard let minified = member.minified.lines else {
      if hasLineInfo && line > 0 {
        return []
      }
      guard let original = member.original else {
        return [memberFrame(frame, member: member, line: frame.line, in: mapping)]
      }
      if original.lowerBound != original.upperBound,
        original.upperBound - original.lowerBound <= maxSpanExpansion
      {
        return original.prefix(maxFramesPerFrame).map {
          memberFrame(frame, member: member, line: $0, in: mapping)
        }
      }
      return [memberFrame(frame, member: member, line: original.lowerBound, in: mapping)]
    }
    guard minified.contains(line) else {
      return []
    }
    // an inlined frame's parents have no original range and keep its start; past Int.max the line wraps
    var originalLine = member.original?.lowerBound ?? 0
    if let original = member.original, original.lowerBound != original.upperBound {
      originalLine = original.lowerBound &+ line &- minified.lowerBound
    }
    let className = member.originalClass ?? frame.className
    var file = SourceFile.guessed(
      of: className, beside: mapping.facts.sourceFile(of: original))
    if let memberFile = mapping.facts.sourceFile(of: member.key.className) {
      file =
        mapping.names[memberFile].elementsEqual("R8$$SyntheticClass".utf8)
        ? .outerClass(of: className) : .written(memberFile)
    }
    return [
      MappedFrame(
        className: className, method: member.key.name, file: file, line: originalLine,
        isSynthesized: mapping.facts.isSynthesized(member.key))
    ]
  }

  /// At most `maxFramesPerFrame`, the first in the order retrace gives them.
  private func framesWithoutLine(
    _ frame: Lookup, members: [Member], in mapping: Mapping, budget: inout WorkBudget
  ) throws(TooMuchWork) -> [MappedFrame] {
    var hasBase = false
    var anyZeroHasRange = false
    var unwritten = 0
    var firstUnwritten: NameID?
    var allUnwrittenSameName = true
    var allUnwrittenHaveLines = true
    for member in members {
      try budget.step()
      switch member.minified {
      case .lines:
        continue
      case .zero:
        anyZeroHasRange =
          anyZeroHasRange || member.original.map { $0.lowerBound != $0.upperBound } == true
      case .unwritten:
        unwritten += 1
        allUnwrittenSameName =
          allUnwrittenSameName && member.key.name == firstUnwritten ?? member.key.name
        firstUnwritten = firstUnwritten ?? member.key.name
        allUnwrittenHaveLines = allUnwrittenHaveLines && member.original != nil
      }
      hasBase = true
    }
    guard hasBase else {
      // entries sharing the first minified range are one inlined chain; its outermost is the method this class
      // really has
      let chain = members.prefix { $0.minified == members.first?.minified }
      return chain.last.map { [memberFrame(frame, member: $0, line: nil, in: mapping)] } ?? []
    }

    // what is sorted is made whole; the rest is cut as it is made
    let isSorted = !allUnwrittenSameName && allUnwrittenHaveLines
    var frames: [MappedFrame] = []
    var unwrittenEmitted = false
    for member in members {
      try budget.step()
      guard isSorted || frames.count < maxFramesPerFrame else {
        break
      }
      guard member.minified.lines == nil else {
        continue
      }
      // the array's, and the two that sort it
      try budget.allocate(3 * inArray(MappedFrame.self))
      let line = member.original?.lowerBound
      if member.minified == .zero {
        frames.append(
          memberFrame(frame, member: member, line: anyZeroHasRange ? nil : line, in: mapping))
      } else if !allUnwrittenSameName {
        frames.append(memberFrame(frame, member: member, line: nil, in: mapping))
      } else if !unwrittenEmitted {
        unwrittenEmitted = true
        frames.append(
          memberFrame(frame, member: member, line: unwritten > 1 ? nil : line, in: mapping))
      }
    }
    if isSorted {
      // stable, and by bytes, as retrace orders; each name is compared once at each of the sort's log2 n levels
      var bytes = 0
      let levels = Int.bitWidth - frames.count.leadingZeroBitCount
      for frame in frames {
        try budget.step()
        bytes += frame.method.map { mapping.names[$0].count } ?? 0
      }
      let (steps, overflow) = bytes.multipliedReportingOverflow(by: levels)
      try budget.step(overflow ? .max : steps)
      frames = frames.enumerated().sorted { a, b in
        guard let first = a.element.method, let second = b.element.method, first != second else {
          return a.offset < b.offset
        }
        return mapping.names[first].lexicographicallyPrecedes(mapping.names[second])
      }.map(\.element)
    }
    return Array(frames.prefix(maxFramesPerFrame))
  }
}
