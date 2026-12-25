// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; MIT (THIRD_PARTY_NOTICES.md).

import Budget
import MarkRuns

/// How many DW_AT_abstract_origin or DW_AT_specification references are followed for a function's name or language;
/// a longer chain, which no compiler writes, refuses the file as a missing entry does.
let maxResolveFunctionDepth = 32

/// What takes each function once it is read; the tree is let go once it has been taken.
typealias FunctionSink = (FunctionTree, inout WorkBudget) throws(ParseError) -> Void

/// Gives `take` every function the DWARF describes, then those with line rows and no subprogram, named by their symbol.
/// Units that share a line program read it once, and the first of them gives its language. Answers what the paths hold
/// that the functions' lines name.
func dwarfFunctions(
  _ dwarf: DWARF, symbols: [Symbol], loadAddress: UInt64, isRelocatable: Bool,
  budget: inout WorkBudget, take: FunctionSink
) throws(ParseError) -> Int {
  let reader = FunctionReader(
    dwarf: dwarf, symbols: try SymbolMap(namingOrder: symbols, budget: &budget),
    loadAddress: loadAddress, isRelocatable: isRelocatable,
    unitLanguages: try unitLanguages(dwarf, budget: &budget))
  // lookup: membership of ranges already given
  var seenRanges: Set<[UInt64]> = []
  func give(_ function: FunctionTree, budget: inout WorkBudget) throws(ParseError) {
    try take(function, &budget)
    budget.letGo(function.held)
  }
  // where the functions lie that the DWARF describes, for those a symbol alone names
  var covered: [AddressRange] = []
  func giveDescribed(_ function: FunctionTree, budget: inout WorkBudget) throws(ParseError) {
    if !isRelocatable {
      let root = function.nodes[FunctionTree.root]
      try budget.draw(bytes: inArray(AddressRange.self))
      covered.append(AddressRange(begin: root.address, end: root.end))
    }
    try give(function, budget: &budget)
  }
  var tables: [(lines: LineTable, language: Language)] = []
  // lookup: a line program already read, found by what it is read with
  var tableIndex: [LineTable.Key: Int] = [:]
  for unit in dwarf.units {
    try budget.draw()
    var entries = dwarf.entries(of: unit)
    guard let root = try firstEntry(&entries, budget: &budget) else {
      continue
    }
    let lowPC = root.address(.lowPC) ?? 0
    if !isRelocatable && lowPC == 0 && !root.has(.ranges) {
      // lld leaves a unit it eliminated at low_pc 0 without ranges
      budget.letGo(root.held)
      continue
    }
    let language = root.constant(.language).map(Language.init(dwarf:)) ?? .unknown
    var lines: LineTable?
    if let key = LineTable.key(root: root, unit: unit) {
      if let known = tableIndex[key] {
        lines = tables[known].lines
      } else {
        do throws(ParseError) {
          lines = try LineTable(dwarf, key: key, isRelocatable: isRelocatable, budget: &budget)
        } catch {
          throw error.within("read DWARF line program")
        }
        if let lines {
          try budget.draw(
            bytes: inTable(LineTable.Key.self, Int.self) + inString(key.compDir.text.utf8.count)
              + inArray((lines: LineTable, language: Language).self))
          tableIndex[key] = tables.count
          tables.append((lines, language))
        }
      }
    }
    if root.hasChildren {
      try reader.functions(
        in: &entries, language: language, lines: lines, seenRanges: &seenRanges, budget: &budget,
        give: giveDescribed)
    }
    budget.letGo(root.held)
  }
  // an object file's sections all start at 0, so a symbol's address does not say which sequence holds it
  if !isRelocatable {
    try reader.symbolFunctions(tables, besides: covered, budget: &budget, give: give)
  }
  // the tables end here: what a function keeps of a row is its own, but for the file's name
  var heldByPaths = 0
  for (lines, _) in tables {
    try budget.draw()
    budget.letGo(lines.heldByRows)
    heldByPaths += lines.heldByPaths
  }
  budget.letGo(covered.count * inArray(AddressRange.self) + reader.symbols.held)
  return heldByPaths
}

private func unitLanguages(_ dwarf: DWARF, budget: inout WorkBudget) throws(ParseError)
  -> [Language?]
{
  var languages: [Language?] = []
  for unit in dwarf.units {
    try budget.draw()
    var entries = dwarf.entries(of: unit)
    try budget.draw(bytes: inArray(Language?.self))
    let root = try firstEntry(&entries, budget: &budget)
    languages.append(root?.constant(.language).map(Language.init(dwarf:)))
    budget.letGo(root?.held ?? 0)
  }
  return languages
}

/// A unit's root, past any null entry before it; the caller lets it go.
private func firstEntry(_ entries: inout EntryCursor, budget: inout WorkBudget) throws(ParseError)
  -> Entry?
{
  do throws(ParseError) {
    while let record = try entries.next(budget: &budget) {
      try budget.draw()
      if case .entry(let root) = record {
        return root
      }
    }
    return nil
  } catch {
    throw error.within("read DWARF unit")
  }
}

private struct OpenEntry {
  enum Kind {
    /// No code: a declaration, or a body deduplicated or eliminated; what it holds is left out.
    case noCode
    /// `builders` index the reader's builder stack, one per address range of the function.
    case function(builders: Range<Int>, language: Language)
    /// `owner` indexes the open-entry stack.
    case inlined(Inlined, owner: Int, language: Language)
  }

  struct Inlined {
    let depth: Int
    let ranges: [AddressRange]
    let name: String?
    let callFile: String?
    let callLine: UInt64?
  }

  let kind: Kind
  let entryDepth: Int

  /// What it holds while it is open; its builders are drawn as they are made and let go as they are built.
  var held: Int {
    switch kind {
    case .inlined(let inlined, _, _):
      inArray(OpenEntry.self) + inlined.ranges.count * inArray(AddressRange.self)
    case .function, .noCode: inArray(OpenEntry.self)
    }
  }
}

private let bytesPerBuilder = inArray((range: AddressRange, builder: FunctionBuilder).self)
/// A function made of a symbol, and what sorts it.
private let bytesPerMade =
  2
  * inArray(
    (range: AddressRange, name: String, language: Language, rows: ArraySlice<LineTable.Row>).self)

private struct FunctionReader {
  let dwarf: DWARF
  let symbols: SymbolMap
  let loadAddress: UInt64
  let isRelocatable: Bool
  let unitLanguages: [Language?]

  func relative(_ address: UInt64) -> UInt64 { address &- loadAddress }

  /// Gives the functions of a unit's children; `seenRanges` keeps a function the linker copied into several units once.
  // lookup: membership of ranges already given
  func functions(
    in entries: inout EntryCursor, language: Language, lines: LineTable?,
    seenRanges: inout Set<[UInt64]>, budget: inout WorkBudget, give: FunctionSink
  ) throws(ParseError) {
    var open: [OpenEntry] = []
    var builders: [(range: AddressRange, builder: FunctionBuilder)] = []
    func push(_ entry: OpenEntry) throws(ParseError) {
      try budget.draw(bytes: entry.held)
      open.append(entry)
    }
    func close(_ entry: OpenEntry) throws(ParseError) {
      budget.letGo(entry.held)
      switch entry.kind {
      case .function(let range, _):
        var held = range.count * bytesPerBuilder
        for i in range {
          try budget.draw()
          if let lines {
            for row in lines.rows(in: builders[i].range) {
              try budget.draw()
              try builders[i].builder.addLine(
                LineInfo(
                  address: relative(row.address), size: row.size, file: row.file, line: row.line),
                budget: &budget)
            }
          }
          try give(try builders[i].builder.build(budget: &budget), &budget)
          held += builders[i].builder.held
        }
        builders.removeLast(range.count)
        budget.letGo(held)
      case .inlined(let inlined, let owner, let language):
        guard case .function(let range, _) = open[owner].kind else {
          fatalError("the open DWARF entry that owns an inlined call is no function")
        }
        for callRange in inlined.ranges {
          try budget.draw()
          let i = builders[range].partitioningIndex { $0.range.end > callRange.begin }
          if i == range.upperBound || callRange.begin < builders[i].range.begin {
            continue
          }
          try builders[i].builder.addInlinee(
            Inlinee(
              depth: inlined.depth, name: inlined.name, language: language,
              address: relative(callRange.begin), size: callRange.end - callRange.begin,
              callFile: inlined.callFile, callLine: inlined.callLine), budget: &budget)
        }
      case .noCode:
        break
      }
    }
    func enter(_ e: Entry, at entryDepth: Int) throws(ParseError) {
      if e.tag == .subprogram {
        let first = builders.count
        let function = try subprogram(
          e, unitLanguage: language, seenRanges: &seenRanges, budget: &budget)
        if let made = function.builders {
          builders += made
          try push(
            OpenEntry(
              kind: .function(builders: first..<builders.count, language: function.language),
              entryDepth: entryDepth))
        } else {
          try push(OpenEntry(kind: .noCode, entryDepth: entryDepth))
        }
      } else if e.tag == .inlinedSubroutine, let parent = open.last {
        let owner: Int
        let parentLanguage: Language
        switch parent.kind {
        case .noCode:
          return
        case .function(_, let language):
          owner = open.count - 1
          parentLanguage = language
        case .inlined(_, let parentOwner, let language):
          owner = parentOwner
          parentLanguage = language
        }
        try push(
          try inlinedSubroutine(
            e, depth: open.count - (owner + 1), owner: owner, parentLanguage: parentLanguage,
            lines: lines, entryDepth: entryDepth, budget: &budget))
      }
    }
    var depth = 1
    while let record = try next(&entries, budget: &budget) {
      try budget.draw()
      let entryDepth = depth
      while let last = open.last, last.entryDepth >= entryDepth {
        try budget.draw()
        open.removeLast()
        try close(last)
      }
      guard case .entry(let e) = record else {
        depth -= 1
        if depth == 0 {
          break
        }
        continue
      }
      if e.hasChildren {
        depth += 1
      }
      try enter(e, at: entryDepth)
      budget.letGo(e.held)
    }
    while let last = open.popLast() {
      try budget.draw()
      try close(last)
    }
  }

  private func next(_ entries: inout EntryCursor, budget: inout WorkBudget) throws(ParseError)
    -> EntryRecord?
  {
    do throws(ParseError) {
      return try entries.next(budget: &budget)
    } catch {
      throw error.within("read DWARF entries")
    }
  }

  /// No builders where none of its ranges is left: no code, or code another unit already gave.
  // lookup: membership of ranges already given
  private func subprogram(
    _ e: Entry, unitLanguage: Language, seenRanges: inout Set<[UInt64]>, budget: inout WorkBudget
  ) throws(ParseError) -> (
    builders: [(range: AddressRange, builder: FunctionBuilder)]?, language: Language
  ) {
    let (ranges, _, _) = try codeRanges(e, budget: &budget)
    try budget.draw(
      bytes: ranges.count
        * (inTable([UInt64].self, Void.self) + bytesPerObject + inArray(UInt64.self)))
    // the same function in two units (link-time deduplication) is kept once
    let kept = ranges.filter {
      seenRanges.insert([relative($0.begin), $0.end &- $0.begin]).inserted
    }
    guard let first = kept.first else {
      return (nil, unitLanguage)
    }
    let language = try functionLanguage(e, budget: &budget) ?? unitLanguage
    // the symbol table's name first: debug info's can be worse
    var name = symbols.name(at: relative(first.begin))
    if name == nil {
      name = try functionName(e, budget: &budget)
    }
    try budget.draw(bytes: kept.count * bytesPerBuilder)
    let builders = kept.map {
      (
        range: $0,
        builder: FunctionBuilder(
          name: name, language: language, address: relative($0.begin), size: $0.end &- $0.begin)
      )
    }
    return (builders, language)
  }

  private func inlinedSubroutine(
    _ e: Entry, depth: Int, owner: Int, parentLanguage: Language, lines: LineTable?,
    entryDepth: Int, budget: inout WorkBudget
  ) throws(ParseError) -> OpenEntry {
    let (ranges, callFile, callLine) = try codeRanges(e, budget: &budget)
    if ranges.isEmpty {
      return OpenEntry(kind: .noCode, entryDepth: entryDepth)
    }
    let language = try functionLanguage(e, budget: &budget) ?? parentLanguage
    let inlined = OpenEntry.Inlined(
      depth: depth, ranges: ranges, name: try functionName(e, budget: &budget),
      callFile: callFile.flatMap { lines?.file($0) }, callLine: callLine)
    return OpenEntry(
      kind: .inlined(inlined, owner: owner, language: language), entryDepth: entryDepth)
  }

  /// The language of the unit an abstract origin lies in, where that is another unit with a language; following a
  /// chain of origins, the one nearest its end decides.
  private func functionLanguage(_ e: Entry, budget: inout WorkBudget) throws(ParseError)
    -> Language?
  {
    var chain = [e.offset]
    var next = e.reference(.abstractOrigin)
    // bounded: at most maxResolveFunctionDepth
    while let origin = next {
      guard chain.count <= maxResolveFunctionDepth else {
        throw ParseError(
          "read DWARF entry at 0x\(String(e.offset, radix: 16)): more than \(maxResolveFunctionDepth) abstract origins"
        )
      }
      guard let target = try dwarf.entry(at: origin, budget: &budget) else {
        break
      }
      // no entry of the chain is held while the next is read
      let offset = target.offset
      next = target.reference(.abstractOrigin)
      budget.letGo(target.held)
      guard offset != chain.last else {
        break
      }
      chain.append(offset)
    }
    // bounded: at most maxResolveFunctionDepth
    for (from, to) in zip(chain, chain.dropFirst()).reversed() {
      if let unit = dwarf.unitIndex(containing: to), unit != dwarf.unitIndex(containing: from),
        let language = unitLanguages[unit]
      {
        return language
      }
    }
    return nil
  }

  /// The linkage name, else the name, of the entry or of the one its abstract origin or specification refers to, drawn
  /// for who keeps it.
  private func functionName(_ e: Entry, budget: inout WorkBudget) throws(ParseError) -> String? {
    var last = e.offset
    var said = try nameSaid(by: e, budget: &budget)
    // bounded: at most maxResolveFunctionDepth
    for hop in 0...maxResolveFunctionDepth {
      let reference: UInt64
      switch said {
      case .name(let name): return name
      case .reference(let offset): reference = offset
      }
      guard hop < maxResolveFunctionDepth else {
        break
      }
      guard let target = try dwarf.entry(at: reference, budget: &budget) else {
        return nil
      }
      // no entry of the chain is held while the next is read
      let offset = target.offset
      said = try nameSaid(by: target, budget: &budget)
      budget.letGo(target.held)
      guard offset != last else {
        return nil
      }
      last = offset
    }
    throw ParseError(
      "read DWARF entry at 0x\(String(e.offset, radix: 16)): more than \(maxResolveFunctionDepth) references to its name"
    )
  }

  private enum NameSaid {
    /// The name, drawn for who keeps it; nil where the entry gives none and refers to no other.
    case name(String?)
    /// It is the entry's at this offset.
    case reference(UInt64)
  }

  private func nameSaid(by entry: Entry, budget: inout WorkBudget) throws(ParseError) -> NameSaid {
    func kept(_ name: AttributeValue) throws(ParseError) -> NameSaid {
      guard case .string(let name) = name else {
        return .name(nil)
      }
      try budget.draw(bytes: inString(name.utf8.count))
      return .name(name)
    }
    var name: AttributeValue?
    var reference: AttributeValue?
    for (attribute, value) in entry.attributes {
      try budget.draw()
      switch attribute {
      case .linkageName, .mipsLinkageName:
        return try kept(value)
      case .name:
        name = value
      case .abstractOrigin, .specification:
        reference = value
      default:
        break
      }
    }
    if let name {
      return try kept(name)
    }
    guard case .reference(let offset) = reference else {
      return .name(nil)
    }
    return .reference(offset)
  }

  /// What the lists it is made of take is let go; `ranges` are few but in a crafted file, and drawn by who keeps them.
  private func codeRanges(_ e: Entry, budget: inout WorkBudget) throws(ParseError) -> (
    ranges: [AddressRange], callFile: Int64?, callLine: UInt64?
  ) {
    let callFile = e.constant(.callFile)
    let callLine = e.constant(.callLine).map { UInt64(bitPattern: $0) }
    let low = e.address(.lowPC)
    var high: UInt64?
    var highRelative: UInt64?
    switch e.value(.highPC) {
    case .address(let v): high = v
    case .constant(let v): highRelative = UInt64(bitPattern: v)
    default: break
    }
    var ranges: [AddressRange] = []
    let held = budget.bytesSpent
    if e.has(.ranges) {
      do throws(ParseError) {
        ranges = try dwarf.rangeList(of: e, budget: &budget).filter {
          $0.begin > 0 || isRelocatable
        }
      } catch {
        throw error.within("read DWARF ranges at 0x\(String(e.offset, radix: 16))")
      }
    }
    if ranges.isEmpty, let low, low != 0 || isRelocatable {
      if high == nil, let highRelative {
        high = low &+ highRelative
      }
      if let high, low != high, low != .max, low != .max - 1 {
        guard low <= high else {
          throw ParseError(
            "read DWARF: inverted function range at 0x\(String(e.offset, radix: 16))")
        }
        ranges.append(AddressRange(begin: low, end: high))
      }
    }
    try budget.draw(
      bytes: ranges.count * (2 * inSort(AddressRange.self) + inArray(AddressRange.self)))
    try budget.draw(steps: comparisons(sorting: ranges.count))
    var merged: [AddressRange] = []
    for range in ranges.filter({ $0.end > $0.begin }).sorted(by: {
      ($0.begin, $0.end) < ($1.begin, $1.end)
    }) {
      try budget.draw()
      if let last = merged.last, range.begin < last.end {
        merged[merged.count - 1].end = max(last.end, range.end)
      } else {
        merged.append(range)
      }
    }
    budget.letGo(budget.bytesSpent - held)
    return (merged, callFile, callLine)
  }

  /// Assembly and a Swift macro's closures have line rows and no subprogram, and the tools answer with their lines.
  /// `given` is where the functions given before lie.
  func symbolFunctions(
    _ tables: [(lines: LineTable, language: Language)], besides given: [AddressRange],
    budget: inout WorkBudget, give: FunctionSink
  ) throws(ParseError) {
    let sorting = given.count * (inSort(AddressRange.self) + inArray(UInt64.self))
    try budget.draw(bytes: sorting)
    try budget.draw(steps: comparisons(sorting: given.count))
    let covered = given.sorted { $0.begin < $1.begin }
    var coveredEnd: [UInt64] = []
    for range in covered {
      try budget.draw()
      coveredEnd.append(max(coveredEnd.last ?? 0, range.end))
    }
    var made:
      [(range: AddressRange, name: String, language: Language, rows: ArraySlice<LineTable.Row>)] =
        []
    for (lines, language) in tables {
      try budget.draw()
      for sequence in lines.sequences {
        try budget.draw()
        let offsets = AddressRange(begin: relative(sequence.start), end: relative(sequence.end))
        for i in symbols.symbols(in: offsets) {
          try budget.draw()
          let symbol = symbols.symbol(i, endingBy: offsets.end)
          let next = covered.partitioningIndex { $0.begin > symbol.range.begin }
          if next > 0 && coveredEnd[next - 1] > symbol.range.begin {
            continue
          }
          let end =
            next < covered.count ? min(symbol.range.end, covered[next].begin) : symbol.range.end
          let rows = sequence.rows(
            in: AddressRange(begin: symbol.range.begin &+ loadAddress, end: end &+ loadAddress))
          try budget.draw(bytes: bytesPerMade)
          made.append(
            (AddressRange(begin: symbol.range.begin, end: end), symbol.name, language, rows))
        }
      }
    }
    try budget.draw(steps: comparisons(sorting: made.count))
    made.sort { $0.range.begin < $1.range.begin }
    // no function made begins below the end of the one before it
    var madeEnd: UInt64 = 0
    for function in made {
      try budget.draw()
      guard function.range.begin >= madeEnd else {
        continue
      }
      var builder = FunctionBuilder(
        name: function.name, language: function.language, address: function.range.begin,
        size: function.range.end - function.range.begin)
      for row in function.rows {
        try budget.draw()
        try builder.addLine(
          LineInfo(address: relative(row.address), size: row.size, file: row.file, line: row.line),
          budget: &budget)
      }
      try give(try builder.build(budget: &budget), &budget)
      budget.letGo(builder.held)
      madeEnd = function.range.end
    }
    budget.letGo(sorting + made.count * bytesPerMade)
  }
}
