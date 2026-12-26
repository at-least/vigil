// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; MIT (THIRD_PARTY_NOTICES.md).

import Budget
import MarkRuns

// Which function wins an address where several overlap follows from the order of these steps.

struct FunctionRecord {
  var name: String?
  /// Nil for an inlined call.
  var entryAddress: UInt32?
  var language: Language
}

struct SourceLocation {
  var file: String?
  /// Nil where no line row covers the address, a function's or a symbol's start alone, and where the row's line is past
  /// what 32 bits hold, which no tool writes.
  var line: UInt32?
  var function: FunctionRecord
  /// The call site this location's function was inlined at, an index into the map's call locations.
  var inlinedInto: Int?
}

/// All of a call site's location, its two texts by their bytes, which nothing bounds: a look for it draws a step for each.
private struct CallSiteKey: Hashable {
  let file: TextByItsBytes?
  let line: UInt32?
  let function: TextByItsBytes?
  let entryAddress: UInt32?
  let language: Language
  let inlinedInto: Int?

  init(_ location: SourceLocation) {
    file = location.file.map(TextByItsBytes.init)
    line = location.line
    function = location.function.name.map(TextByItsBytes.init)
    entryAddress = location.function.entryAddress
    language = location.function.language
    inlinedInto = location.inlinedInto
  }
}

/// The source locations of a file's code, by address: the innermost location, then each call site it was inlined at.
struct LocationMap {
  fileprivate enum Slot {
    case location(SourceLocation)
    /// A function's or a symbol's end, where no other starts.
    case end
  }

  /// The addresses from the image's base, sorted. They are 32 bits wide as a Mach-O or ELF image is below 4 GiB, its code
  /// reached by offsets of 32 bits; a table holds an address for each line row of a build, and half of what 64 would
  /// take. What lies past them in a crafted file is left out.
  private let starts: [UInt32]
  private let slots: [Slot]
  private let callLocations: [SourceLocation]

  /// What the map holds beside the bytes of the names and paths in it.
  var held: Int {
    starts.count * MemoryLayout<UInt32>.stride + slots.count * MemoryLayout<Slot>.stride
      + callLocations.count * inArray(SourceLocation.self)
  }

  /// The addresses alone are sorted, and each one's slot taken out in their order.
  init(_ writer: Writer, budget: inout WorkBudget) throws(ParseError) {
    let count = writer.slots.count
    try budget.draw(bytes: count * inSort(UInt32.self))
    try budget.draw(steps: comparisons(sorting: count))
    starts = writer.slots.keys.sorted()
    try budget.draw(bytes: count * MemoryLayout<Slot>.stride)
    var slots: [Slot] = []
    slots.reserveCapacity(count)
    for start in starts {
      try budget.draw()
      guard let slot = writer.slots[start] else {
        fatalError("an address of the map has no slot, though the addresses are the slots' own")
      }
      slots.append(slot)
    }
    self.slots = slots
    callLocations = writer.callLocations
  }

  func locations(at address: UInt64, budget: inout WorkBudget) throws(TooMuchWork)
    -> [SourceLocation]
  {
    guard address <= UInt32.max else {
      return []
    }
    let i = starts.partitioningIndex { $0 > UInt32(address) } - 1
    guard i >= 0, case .location(let location) = slots[i] else {
      return []
    }
    var out = [location]
    var next = location.inlinedInto
    while let n = next {
      try budget.step()
      out.append(callLocations[n])
      next = callLocations[n].inlinedInto
    }
    return out
  }

  fileprivate struct CallSite {
    var address: UInt32
    var location: Int?
  }

  /// The map as its functions, then its symbols, are added.
  struct Writer {
    fileprivate var callLocations: [SourceLocation] = []
    // lookup: read by location
    private var callLocationIndex: [CallSiteKey: Int] = [:]
    // lookup: read by address, and its addresses sorted before it is kept
    fileprivate var slots: [UInt32: Slot] = [:]
    /// What the names of the functions added hold, a name that is a symbol's among them.
    private(set) var heldByNames = 0

    /// Draws what a new address takes in the table.
    private mutating func set(_ slot: Slot, at address: UInt32, budget: inout WorkBudget)
      throws(ParseError)
    {
      if slots.updateValue(slot, forKey: address) == nil {
        try budget.draw(bytes: inTable(UInt32.self, Slot.self))
      }
    }

    /// The end of a range counts as vacant.
    private mutating func insertIfVacant(
      _ location: SourceLocation, at address: UInt32, budget: inout WorkBudget
    ) throws(ParseError) {
      switch slots[address] {
      case .location: break
      case .end, nil: try set(.location(location), at: address, budget: &budget)
      }
    }

    private mutating func indexOfCallLocation(
      _ location: SourceLocation, budget: inout WorkBudget
    ) throws(ParseError) -> Int {
      // drawn here for the look and, where it is new, for its place in the table
      let key = CallSiteKey(location)
      try budget.draw(
        steps: 1 + (location.function.name?.utf8.count ?? 0) + (location.file?.utf8.count ?? 0))
      if let i = callLocationIndex[key] {
        return i
      }
      try budget.draw(
        bytes: inArray(SourceLocation.self) + inTable(CallSiteKey.self, Int.self))
      callLocations.append(location)
      callLocationIndex[key] = callLocations.count - 1
      return callLocations.count - 1
    }

    mutating func add(_ tree: FunctionTree, budget: inout WorkBudget) throws(ParseError) {
      // what the walk holds of the tree, given back at its end: a call site and a call of each inlinee, a step each
      var held = 0
      var pending = [(node: FunctionTree.root, calls: [CallSite(address: 0, location: nil)])]
      while let (index, calls) = pending.popLast() {
        try budget.draw()
        let f = tree.nodes[index]
        let isInline = index != FunctionTree.root
        guard f.size != 0, f.address <= UInt32.max else {
          continue
        }
        let record = FunctionRecord(
          name: f.name, entryAddress: isInline ? nil : UInt32(f.address), language: f.language)
        heldByNames += inString(f.name?.utf8.count ?? 0)

        // stable: equal starts keep their order
        var ranges = 0
        for inlinee in f.inlinees {
          try budget.draw()
          ranges += tree.nodes[inlinee].lines.count
        }
        let sorting =
          ranges
          * (inSort((offset: Int, element: (UInt32, UInt32)).self) + inArray((UInt32, UInt32).self))
        try budget.draw(bytes: sorting)
        try budget.draw(steps: comparisons(sorting: ranges))
        let inlineeRanges = f.inlinees.flatMap { tree.nodes[$0].lines.map(lineBoundaries) }
          .enumerated().sorted {
            ($0.element.start, $0.offset) < ($1.element.start, $1.offset)
          }.map(\.element)

        var current = calls[0]
        var callIndex = 1
        var inlineeIndex = 0
        var callees: [CallSite] = []
        var lineIndex = 0
        while lineIndex < f.lines.count {
          try budget.draw()
          let line = f.lines[lineIndex]
          let (start, end) = lineBoundaries(line)
          while callIndex < calls.count, calls[callIndex].address <= start {
            try budget.draw()
            current = calls[callIndex]
            callIndex += 1
          }
          let location = SourceLocation(
            file: line.file, line: line.line.flatMap { UInt32(exactly: $0) },
            function: record,
            inlinedInto: current.location)
          var address = start
          while address < end {
            try budget.draw()
            if inlineeIndex == inlineeRanges.count || inlineeRanges[inlineeIndex].start > address {
              try set(.location(location), at: address, budget: &budget)
            }
            if inlineeIndex < inlineeRanges.count, inlineeRanges[inlineeIndex].start < end {
              try budget.draw(bytes: inArray(CallSite.self))
              held += inArray(CallSite.self)
              callees.append(
                CallSite(
                  address: inlineeRanges[inlineeIndex].start,
                  location: try indexOfCallLocation(location, budget: &budget)))
              address = inlineeRanges[inlineeIndex].end
              inlineeIndex += 1
            } else {
              address = end
            }
          }
          lineIndex += 1
          while lineIndex < f.lines.count,
            f.lines[lineIndex].address < UInt64(address)
          {
            try budget.draw()
            lineIndex += 1
          }
        }
        budget.letGo(sorting)
        if let entryAddress = record.entryAddress {
          try insertIfVacant(
            SourceLocation(file: nil, line: nil, function: record, inlinedInto: nil),
            at: entryAddress, budget: &budget)
        }
        if !callees.isEmpty {
          for inlinee in f.inlinees.reversed() {
            try budget.draw()
            try budget.draw(bytes: inArray((node: Int, calls: [CallSite]).self))
            held += inArray((node: Int, calls: [CallSite]).self)
            pending.append((inlinee, callees))
          }
        }
        if f.end <= UInt32.max, slots[UInt32(f.end)] == nil {
          try set(.end, at: UInt32(f.end), budget: &budget)
        }
      }
      budget.letGo(held)
    }

    mutating func add(_ symbol: Symbol, budget: inout WorkBudget) throws(ParseError) {
      guard symbol.address <= UInt32.max else {
        return
      }
      let address = UInt32(symbol.address)
      try insertIfVacant(
        SourceLocation(
          file: nil, line: nil,
          function: FunctionRecord(name: symbol.name, entryAddress: address, language: .unknown),
          inlinedInto: nil),
        at: address, budget: &budget)
      guard let size = symbol.size, size > 0 else {
        return
      }
      let (end, overflow) = symbol.address.addingReportingOverflow(size)
      if !overflow, end <= UInt32.max, slots[UInt32(end)] == nil {
        try set(.end, at: UInt32(end), budget: &budget)
      }
    }
  }
}

/// A line without a size covers one byte.
private func lineBoundaries(_ line: LineInfo) -> (start: UInt32, end: UInt32) {
  let start = UInt32(min(line.address, UInt64(UInt32.max)))
  let size = line.size ?? 1
  return (start, UInt32(min(UInt64(start) + min(size, UInt64(UInt32.max)), UInt64(UInt32.max))))
}
