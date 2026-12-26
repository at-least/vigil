import Budget
import CraftedInputs
import Foundation
import Testing
import VigilHarness

@testable import DebugInfo

/// The worker's read of a symbol file.
func readTable(_ bytes: [UInt8], budget: inout WorkBudget) throws(SymbolFileError) {
  _ = try SymbolTable(reading: bytes, debugID: "", budget: &budget)
}

/// The storage a string's bytes are in: names shared rather than copied are in one.
func storage(_ name: String) -> UnsafeRawPointer? {
  var name = name
  return name.withUTF8 { unsafe UnsafeRawPointer($0.baseAddress) }
}

/// 100,000 symbols name one 100,000-byte string: one copy each would be 10 GB.
@Test func aNameManySymbolsShareIsDecodedOnce() throws {
  for bytes in [
    Crafted.machOSymbolNames(count: 100_000, length: 100_000),
    Crafted.elfSymbolNames(count: 100_000, length: 100_000),
  ] {
    var budget = WorkBudget(reading: bytes.count)
    let symbols = try SymbolFile(bytes, debugID: "", budget: &budget).object.symbols
    #expect(symbols.count == 100_000)
    unsafe #expect(storage(symbols[0].name) == storage(symbols[99_999].name))
    // the file's tables and the symbols made of them
    #expect(budget.bytesSpent < 10 * bytes.count)
  }
}

/// 100,000 sections are named by one 100,000-byte name.
@Test func aNameManySectionsShareIsDecodedOnce() throws {
  let bytes = Crafted.elfSectionNames(count: 100_000, length: 100_000)
  var budget = WorkBudget(reading: bytes.count)
  #expect(try SymbolFile.slices(of: bytes, budget: &budget)?.count == 1)
  #expect(budget.bytesSpent < 4 * bytes.count)
}

/// 20,000 units share one line program of 50,000 rows.
@Test func aLineProgramUnitsShareIsReadOnce() throws {
  let bytes = Crafted.elfSharedLineProgram(units: 20_000, rows: 50_000)
  var budget = WorkBudget(reading: bytes.count)
  try readTable(bytes, budget: &budget)
  #expect(budget.stepsSpent < 2_000_000)
}

/// 10,000 functions of a unit whose name has 50,000 bytes each have a range list, whose addresses count from the unit's:
/// its root is read a few times and not for each of them.
@Test func aUnitsRootIsNotReadForEachRangeList() throws {
  let bytes = Crafted.elfRangesOfALongNamedUnit(size: 100_000)
  var budget = WorkBudget(reading: bytes.count)
  try readTable(bytes, budget: &budget)
  #expect(budget.stepsSpent < 500_000)
}

/// The bytes of a string are given back once it is let go, so its scan is drawn in steps, which never are.
@Test func theScanOfAStringIsDrawnInSteps() throws {
  let text = [UInt8](repeating: UInt8(ascii: "a"), count: 1_000) + [0]
  var budget = WorkBudget(reading: 0)
  var cursor = ByteCursor(text, order: .little, name: "test")
  #expect(try cursor.readCString(budget: &budget).utf8.count == 1_000)
  #expect(budget.stepsSpent >= 1_000)
  var strings = StringTable(text[...], unterminated: .refused)
  let before = budget.stepsSpent
  #expect(try strings.string(at: 0, budget: &budget)?.utf8.count == 1_000)
  #expect(budget.stepsSpent - before >= 1_000)
}

/// A 1 MB file whose compressed symbol table claims 960 MB.
@Test func aCompressedSectionPastTheBudgetIsRefused() {
  let bytes = Crafted.elfCompressedRelocations(count: 1, claim: 960_000_000)
  var budget = WorkBudget(reading: bytes.count)
  #expect {
    try readTable(bytes, budget: &budget)
  } throws: { error in
    if case .tooMuchWork(let spent) = error as? SymbolFileError {
      spent.resource == .bytes
    } else {
      false
    }
  }
  #expect(budget.bytesSpent < 1 << 20)
}

/// 2,000 relocation sections over one compressed symbol table of 12 MB.
@Test func theRelocationSymbolsAreReadOnce() {
  let bytes = Crafted.elfCompressedRelocations(count: 2_000, claim: 12_000_000)
  var budget = WorkBudget(reading: bytes.count)
  // .debug_info holds no unit, so the DWARF is malformed once the relocations are applied
  #expect {
    try readTable(bytes, budget: &budget)
  } throws: { error in
    if case .malformed = error as? SymbolFileError { true } else { false }
  }
  #expect(budget.bytesSpent < 3 * 12_000_000)
}

/// 100 relocation sections over the bytes of a symbol table of 24 KB: each one's copy is let go once it is applied, and
/// so is the table of the symbols.
@Test func whatRelocatesASectionIsGivenBack() {
  let bytes = Crafted.elfRelocations(count: 100, symbols: 1_000)
  var budget = WorkBudget(reading: bytes.count)
  // the relocations write over the zeros .debug_info begins with what reads as a unit of version 1, so the DWARF is
  // malformed once they are applied
  #expect {
    try readTable(bytes, budget: &budget)
  } throws: { error in
    if case .malformed = error as? SymbolFileError { true } else { false }
  }
  // each section's header, and the symbols, whose name is empty
  #expect(budget.bytesSpent < 200_000)
}

/// 100 relocation sections of 1,001 relocations each, the first of which names no symbol.
@Test func aRelocationIsDrawnForWhatReadingItCosts() {
  let bytes = Crafted.elfRelocations(count: 100, symbols: 1_000)
  var budget = WorkBudget(reading: bytes.count)
  // each that is applied writes its symbol's value over the zeros .debug_info begins with, which reads as a unit of
  // version 1
  #expect {
    try readTable(bytes, budget: &budget)
  } throws: { error in
    "\(error)".contains("unsupported DWARF version 1")
  }
  #expect(budget.stepsSpent >= 100 * 1_001 * stepsPerRelocation)
}

/// Relocation sections over the symbol table's bytes make work the square of the file's size: the budget is what a file's
/// bytes give it, without the base that lets a small file's square pass.
@Test func relocationsSharingTheirBytesAreRefused() {
  let bytes = Crafted.elfRelocations(count: 2_000, symbols: 2_000)
  var budget = WorkBudget(bytes: maxBytes, steps: stepsPerByteRead * bytes.count)
  #expect {
    try readTable(bytes, budget: &budget)
  } throws: { error in
    if case .tooMuchWork = error as? SymbolFileError { true } else { false }
  }
}

/// 20,000 debug sections of one name over one 8 MB region.
@Test func debugSectionsOfOneNameAreReadOnce() {
  for bytes in [
    Crafted.elfDuplicateDebugSections(count: 20_000, size: 8_000_000),
    Crafted.machODuplicateDebugSections(count: 20_000, size: 8_000_000),
  ] {
    var budget = WorkBudget(reading: bytes.count)
    // the region holds no unit: the DWARF is malformed once its one copy is read
    #expect {
      try readTable(bytes, budget: &budget)
    } throws: { error in
      if case .malformed = error as? SymbolFileError { true } else { false }
    }
    // the copy, and what is kept of each section's header
    #expect(budget.bytesSpent < 3 * 8_000_000)
  }
}

/// A section of 8 MB that no code here reads, as the places of variables and the unwinding of a stack are, costs nothing.
@Test(arguments: ["loc", "loclists", "names", "frame"])
func aDebugSectionThatIsNotReadIsNotCopied(_ name: String) {
  for bytes in [
    Crafted.elfDuplicateDebugSections(count: 1, size: 8_000_000, name: name),
    Crafted.machODuplicateDebugSections(count: 1, size: 8_000_000, name: name),
  ] {
    var budget = WorkBudget(reading: bytes.count)
    // the region holds no unit: the DWARF is malformed once its sections are kept
    #expect {
      try readTable(bytes, budget: &budget)
    } throws: { error in
      if case .malformed = error as? SymbolFileError { true } else { false }
    }
    #expect(budget.bytesSpent < 100_000)
  }
}

/// What a reader makes of a file outgrows its bytes: a line's row takes one byte of it, a unit 24 and a symbol some 60.
enum Dense: CaseIterable, Sendable {
  case rows, units, symbols

  var file: [UInt8] {
    switch self {
    case .rows: Crafted.elfSharedLineProgram(units: 1, rows: 100_000)
    case .units: Crafted.elfSharedLineProgram(units: 20_000, rows: 1)
    case .symbols: Crafted.elfFunctions(named: (0..<20_000).map { "a_function_\(100_000 + $0)" })
    }
  }
}

/// Within a budget of twice their bytes and more, which holds the file's sections and none of what is made of them.
@Test(arguments: Dense.allCases)
func whatIsMadeOfAFileIsDrawnAsBytesHeld(_ dense: Dense) {
  let bytes = dense.file
  let limit = 3 * bytes.count
  var budget = WorkBudget(bytes: limit, steps: .max)
  #expect(throws: SymbolFileError.tooMuchWork(TooMuchWork(resource: .bytes, limit: limit))) {
    try readTable(bytes, budget: &budget)
  }
  var own = WorkBudget(reading: bytes.count)
  #expect(throws: Never.self) { try readTable(bytes, budget: &own) }
}

/// The copies of the symbol and string tables, and what sorts the symbols, are let go before the next step draws, so a
/// file is held to what it holds at once.
@Test func whatIsHeldNoLongerIsGivenBack() throws {
  let bytes = Dense.symbols.file
  var budget = WorkBudget(reading: bytes.count)
  let count = try SymbolFile(bytes, debugID: "", budget: &budget).object.symbols.count
  // the symbols and their names, and beside them the file's few sections
  let kept = count * (inArray(Symbol.self) + inString("a_function_100000".utf8.count)) + 4_096
  #expect(budget.bytesSpent < kept)

  var small = WorkBudget(bytes: 100, steps: 100)
  try small.allocate(80)
  small.letGo(50)
  try small.allocate(70)
  #expect(small.bytesSpent == 100)
}

/// Of 10,000 functions read one after another, each is let go once it has been taken, so what is held of them grows by
/// less than half of what their trees take.
@Test func aFunctionIsLetGoOnceItIsTaken() throws {
  // DW_TAG_compile_unit with children, then DW_TAG_subprogram: DW_AT_low_pc (addr), DW_AT_high_pc (data4)
  let abbreviations: [[UInt8]] = [
    [1, 0x11, 1, 0, 0], [2, 0x2e, 0, 0x11, 0x01, 0x12, 0x06, 0, 0], [0],
  ]
  var sections = DWARFSections()
  sections.abbrev = Array(abbreviations.joined())
  let count = 10_000
  var entries: [UInt8] = [1]
  for i in 0..<count {
    entries += [2] + littleEndian(UInt64(0x1000 + 8 * i)) + littleEndian(UInt32(8))
  }
  let unit = [4, 0, 0, 0, 0, 0, 8] + entries + [0]
  sections.info = littleEndian(UInt32(unit.count)) + unit
  var budget = WorkBudget(reading: unit.count)
  var spent: [Int] = []
  var trees = 0
  try dwarfFunctions(
    DWARF(sections, budget: &budget), symbols: [], loadAddress: 0, isRelocatable: true,
    budget: &budget
  ) { function, budget in
    spent.append(budget.bytesSpent)
    trees += function.held
  }
  #expect(spent.count == count)
  #expect(try #require(spent.last) - #require(spent.first) < trees / 2)
}

/// Entries that hold more than the bytes they are read from.
enum Heavy: CaseIterable, Sendable {
  /// Strings of no UTF-8, repaired to three bytes for each.
  case repairedStrings
  /// Attributes that take no byte of the entry.
  case manyAttributes

  var file: [UInt8] {
    switch self {
    case .repairedStrings: Crafted.elfOriginsWithStringsOfNoUTF8(length: 100_000)
    case .manyAttributes: Crafted.elfOriginsOfManyAttributes(count: 100_000)
    }
  }
}

@Test(arguments: Heavy.allCases)
func anEntryIsDrawnForItsStringsAndItsListAsTheyAreHeld(_ heavy: Heavy) throws {
  let bytes = heavy.file
  var budget = WorkBudget(reading: bytes.count)
  let sections = try ELFFile(bytes, budget: &budget).dwarfSections(budget: &budget)
  let dwarf = try DWARF(sections, budget: &budget)
  var entries = dwarf.entries(of: try #require(dwarf.units.first))
  var most = 0
  while true {
    let before = budget.bytesSpent
    guard case .entry(let entry)? = try entries.next(budget: &budget) else {
      break
    }
    let strings = entry.attributes.reduce(0) { sum, attribute in
      guard case .string(let text) = attribute.value else { return sum }
      return sum + text.utf8.count
    }
    // not the list's capacity, which is all of the piece the allocator gave it: macOS's gives a larger one than was asked
    let holds = strings + entry.attributes.count * bytesPerAttribute
    #expect(budget.bytesSpent - before >= holds)
    #expect(entry.held == budget.bytesSpent - before)
    most = max(most, holds)
    budget.letGo(entry.held)
  }
  // three strings of 100,000 bytes each and more, or as many attributes of 32
  #expect(most >= 900_000)
}

/// A string that is no UTF-8 is repaired in a string with room for four bytes for each of its own, made again without the
/// room; and any string may be copied twice more as its runs of marks are cut. All are drawn while they are held, and what the
/// last one holds stays drawn.
@Test func aRepairIsDrawnForAllThatItHolds() throws {
  let count = 100_000
  let ofRepairing = 4 * count + inString(3 * count)
  let marks = Array(String(repeating: "\u{301}", count: count / 2).utf8)
  for (bytes, whole, kept) in [
    ([UInt8](repeating: 0xff, count: count), 3 * count, 3 * count),
    // a byte in ten, which is three once repaired
    ((0..<count).map { $0 % 10 == 0 ? 0xff : 0x61 }, count / 10 * 12, count / 10 * 12),
    ([UInt8](repeating: 0x61, count: count), count, count),
    // one run of marks, of which 30 stay, 2 bytes each
    (marks, count, 60), ([0xff] + marks.dropLast(2) + [0x61], count + 2, 3 + 60 + 1),
  ] {
    let isRepaired = bytes.contains(0xff)
    // the string and its two copies, where the repair held no more
    let most = max(isRepaired ? ofRepairing : 0, 3 * inString(whole))
    var small = WorkBudget(bytes: most - 1, steps: .max)
    do {
      _ = try string(decoding: bytes[...], budget: &small)
      Issue.record("a string whose making holds \(most) bytes was made within one less")
    } catch {
      guard case .tooMuchWork(let spent) = error else { throw error }
      #expect(spent == TooMuchWork(resource: .bytes, limit: most - 1))
    }
    var budget = WorkBudget(bytes: most, steps: .max)
    #expect(try string(decoding: bytes[...], budget: &budget).utf8.count == kept)
    #expect(budget.bytesSpent == inString(kept))
  }
}

/// Where a function lies is kept for the functions made of symbols, and nothing is of those: as each of 1,000 is taken, no
/// more is held than as the first was.
@Test func aFunctionMadeOfASymbolLeavesNothingHeld() throws {
  let bytes = Crafted.elfFunctionsOfSymbolsAlone(count: 1_000)
  var budget = WorkBudget(reading: bytes.count)
  let object = try SymbolFile(bytes, debugID: "", budget: &budget).object
  var spent: [Int] = []
  try object.functions(budget: &budget) { _, budget in spent.append(budget.bytesSpent) }
  #expect(spent.count == 1_000)
  #expect(try #require(spent.max()) == #require(spent.first))
}

/// 10,000 types with names of 100 bytes: an entry's strings go with it, and none of these is a function's.
@Test func theStringsOfAnEntryAreLetGoWithIt() throws {
  // DW_TAG_compile_unit with children, then DW_TAG_base_type: DW_AT_name (string)
  let abbreviations: [[UInt8]] = [[1, 0x11, 1, 0, 0], [2, 0x24, 0, 0x03, 0x08, 0, 0], [0]]
  var sections = DWARFSections()
  sections.abbrev = Array(abbreviations.joined())
  let type = [2] + [UInt8](repeating: UInt8(ascii: "t"), count: 100) + [0]
  let types = [[UInt8]](repeating: type, count: 10_000).joined()
  let unit = [4, 0, 0, 0, 0, 0, 8] + [1] + types + [0]
  sections.info = littleEndian(UInt32(unit.count)) + unit
  var budget = WorkBudget(reading: unit.count)
  try dwarfFunctions(
    DWARF(sections, budget: &budget), symbols: [], loadAddress: 0, isRelocatable: true,
    budget: &budget
  ) { _, _ in }
  #expect(budget.bytesSpent < 10_000)
}

/// A table holds the names of its functions and of the calls inlined into them, and the paths of their files, once the
/// file and the lists they were read into are gone.
@Test func whatATableHoldsStaysDrawnOnceItIsRead() throws {
  let length = 100_000
  let bytes = Crafted.elfInlinedCallOfLongNames(length: length)
  var budget = WorkBudget(reading: bytes.count)
  let table = try SymbolTable(reading: bytes, debugID: "", budget: &budget)
  var lookups = WorkBudget(reading: 0)
  let locations = try table.map.locations(at: 0x1004, budget: &lookups)
  // the call and its function, each of a name of its own, in one file
  try #require(locations.compactMap(\.function.name?.utf8.count) == [length, length])
  let path = try #require(locations.last?.file?.utf8.count)
  #expect(path > length)
  #expect(budget.bytesSpent == table.map.held)
  #expect(table.map.held >= 2 * length + path)
  // and little else: not the sections, nor what was made of them
  #expect(budget.bytesSpent < 4 * length)
}

/// 5,000 functions of one name of 20,000 bytes, which is one string of the file and of its table, in a file of 140 KB.
@Test func aNameThatManyFunctionsShareIsCountedOnce() throws {
  let name = String(repeating: "f", count: 20_000)
  let bytes = Crafted.elfFunctionsOfSymbolsAlone(count: 5_000) { _ in name }
  var budget = WorkBudget(reading: bytes.count)
  let table = try SymbolTable(reading: bytes, debugID: "", budget: &budget)
  var lookups = WorkBudget(reading: 0)
  #expect(
    try table.map.locations(at: 0x1000 + 4 * 4_999, budget: &lookups).map(\.function.name) == [name]
  )
  #expect(budget.bytesSpent == table.map.held)
  // its name, and beside it less than 512 bytes a function
  #expect((name.utf8.count...name.utf8.count + 512 * 5_000).contains(table.map.held))
}

/// Two symbols at one address, of which the table names the one whose name is least: the other's name goes with the file.
@Test func aNameThatATableDoesNotKeepIsNotCounted() throws {
  let long = String(repeating: "g", count: 100_000)
  let bytes = Crafted.elfFunctions(named: ["f", long], at: { _ in 0x10 })
  var budget = WorkBudget(reading: bytes.count)
  let table = try SymbolTable(reading: bytes, debugID: "", budget: &budget)
  var lookups = WorkBudget(reading: 0)
  #expect(try table.map.locations(at: 0x10, budget: &lookups).map(\.function.name) == ["f"])
  #expect(budget.bytesSpent < long.utf8.count)
}

/// Each of the 4 rows of each of 10 calls inlined into a function has its call site looked for by its whole location, the
/// function's name in it, which costs what the name's bytes do, whatever they write: as much for letters with 30 marks each as for letters alone, and four
/// times as much for four times the bytes.
@Test func aCallSiteIsLookedForInTheTimeOfItsNamesBytes() throws {
  func time(_ name: String) throws -> Duration {
    let bytes = Crafted.elfInlinedCalls(10, into: name)
    return try processorTime {
      var budget = WorkBudget(reading: bytes.count)
      let table = try SymbolTable(reading: bytes, debugID: "", budget: &budget)
      var lookups = WorkBudget(reading: 0)
      let last = try table.map.locations(at: 0x1000 + 8 * 9 + 4, budget: &lookups)
      #expect(last.map(\.function.name) == [nil, name])
    }
  }
  let (short, long) = (
    try time(Crafted.lettersOfThirtyMarks(length: 64 << 10)),
    try time(Crafted.lettersOfThirtyMarks(length: 256 << 10))
  )
  #expect(long < short * 8, "\(short), then \(long) for four times the bytes")
  let ofLetters = try time(String(repeating: "a", count: 256 << 10))
  #expect(long < ofLetters * 5, "\(long) with marks, \(ofLetters) with none")
}

/// Two inlined calls whose functions' names Unicode takes for one, `é` in one scalar and in two: what is inlined into each is
/// shown in the one it is in.
@Test func callSitesOfNamesOfOtherBytesStayApart() throws {
  var budget = WorkBudget(reading: 1 << 20)
  var function = FunctionBuilder(name: "f", language: .unmangled, address: 0, size: 0x20)
  let names = ["\u{e9}", "e\u{301}"]
  for (i, name) in names.enumerated() {
    let start = UInt64(0x10 * i)
    for (depth, name, address) in [(0, name, start), (1, "inner", start + 4)] {
      try function.addInlinee(
        Inlinee(
          depth: depth, name: name, language: .unmangled, address: address,
          size: depth == 0 ? 0x10 : 4,
          callFile: "/src/a.c", callLine: 7), budget: &budget)
    }
    try function.addLine(
      LineInfo(address: start, size: 0x10, file: "/src/a.c", line: 3), budget: &budget)
  }
  let map = try locationMap(of: [function], budget: &budget)
  for (i, name) in names.enumerated() {
    let found = try map.locations(at: UInt64(0x10 * i + 4), budget: &budget)
      .map { $0.function.name.map { Array($0.utf8) } }
    #expect(found == ["inner", name, "f"].map { Array($0.utf8) })
  }
}

/// Two units of one line program whose directories Unicode takes for one, `é` in one scalar and in two: the paths of each
/// are in its own.
@Test func unitsOfDirectoriesOfOtherBytesReadTheirOwnPaths() throws {
  let directories = ["/\u{e9}", "/e\u{301}"]
  var sections = DWARFSections()
  // a unit has a line program and a directory, and a function an address and a length
  sections.abbrev =
    [1, 0x11, 1, 0x10, 0x17, 0x1b, 0x08, 0, 0] + [2, 0x2e, 0, 0x11, 0x01, 0x12, 0x06, 0, 0, 0]
  sections.info = directories.enumerated().flatMap { i, directory in
    let entries: [UInt8] =
      [1, 0, 0, 0, 0] + Array(directory.utf8) + [0, 2] + littleEndian(UInt64(0x1000 + 2 * i))
      + littleEndian(UInt32(2)) + [0]
    return littleEndian(UInt32(7 + entries.count)) + [4, 0, 0, 0, 0, 0, 8] + entries
  }
  // one file "a.c" in the unit's directory, and two rows of 2 bytes
  let header: [UInt8] =
    [1, 1, 1, 0xfb, 14, 13] + [0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1] + [0] + Array("a.c".utf8)
    + [0, 0, 0, 0, 0]
  let program: [UInt8] =
    [0, 9, 2] + littleEndian(UInt64(0x1000)) + [1, 2, 2, 1, 2, 2, 0, 1, 1]
  let line = [4, 0] + littleEndian(UInt32(header.count)) + header + program
  sections.line = littleEndian(UInt32(line.count)) + line
  var budget = WorkBudget(reading: 1 << 10)
  var files: [[UInt8]?] = []
  try dwarfFunctions(
    DWARF(sections, budget: &budget), symbols: [], loadAddress: 0, isRelocatable: true,
    budget: &budget
  ) { function, _ in
    files += function.nodes[FunctionTree.root].lines.map { $0.file.map { Array($0.utf8) } }
  }
  #expect(files == directories.map { Array("\($0)/a.c".utf8) })
}

/// The addresses alone are sorted, so finishing a map holds the map and little beside it: 80 bytes an address, 68 of them
/// the map's own.
@Test func anAddressMapIsFinishedWithinWhatItHolds() throws {
  var budget = WorkBudget(reading: 10_000_000)
  var writer = LocationMap.Writer()
  let count = 10_000
  for i in 0..<count {
    try writer.add(
      Symbol(name: "f", nameKey: 0, address: UInt64(i), size: nil, isExternal: true),
      budget: &budget)
  }
  let added = budget.bytesSpent
  _ = try LocationMap(writer, budget: &budget)
  #expect(budget.bytesSpent - added < 80 * count)
}

@Test func aLEB128PastItsBoundIsRefused() {
  let padded = [UInt8](repeating: 0x80, count: maxLEB128Bytes - 1) + [0x01]
  var accepted = ByteCursor(padded, order: .little, name: "test")
  #expect(throws: Never.self) { try accepted.readULEB128() }
  var refused = ByteCursor([0x80] + padded, order: .little, name: "test")
  #expect(throws: ParseError.self) { try refused.readULEB128() }
}

/// 20,000 symbols at one address name one 100,000-byte string and its suffix a byte on, in turn: a sort comparing
/// their bytes for each pair takes hours.
@Test(.timeLimit(.minutes(10)))
func symbolsSharingANameAreSortedWithoutComparingItForEach() throws {
  let bytes = Crafted.elfSymbolNames(count: 20_000, length: 100_000, atOneAddress: true)
  var budget = WorkBudget(reading: bytes.count)
  let symbols = try SymbolFile(bytes, debugID: "", budget: &budget).object.symbols
  #expect(symbols.count == 20_000)
  #expect(symbols.first?.name.utf8.count == 99_998)
  #expect(symbols.last?.name.utf8.count == 99_999)
}

/// 1,024 calls inlined one after another: each is sorted, and moves by a pop and a push at most, as far as the heap that
/// orders them is deep, 10 at its fullest.
@Test func anInlinedCallIsDrawnForTheDepthItMovesInTheHeap() throws {
  var builder = FunctionBuilder(name: "f", language: .unmangled, address: 0, size: 4_096)
  var budget = WorkBudget(reading: 1 << 20)
  var depths = 0
  for i in 0..<1_024 {
    depths += Int.bitWidth - i.leadingZeroBitCount
    try builder.addInlinee(
      Inlinee(depth: 0, name: nil, language: .unmangled, address: UInt64(4 * i), size: 4),
      budget: &budget)
  }
  #expect(try builder.build(budget: &budget).nodes.count == 1_025)
  #expect(budget.stepsSpent >= 3 * depths)
}

/// Each of 1,000 calls of two attributes walks a chain of 32 entries for its language and again for its name.
@Test func findingAnEntryIsDrawnForMoreThanItsAttributes() throws {
  let bytes = Crafted.elfInlinedCallsOfAChain(calls: 1_000, hops: 32)
  var budget = WorkBudget(reading: bytes.count)
  try readTable(bytes, budget: &budget)
  // found, then read
  #expect(budget.stepsSpent >= 1_000 * 2 * 32 * 2 * stepsPerEntry)
}

/// 1,000 entries that each name the one empty string of the string section.
@Test func aStringNamedByItsOffsetIsDrawnForFindingIt() throws {
  // DW_TAG_compile_unit with children, then DW_TAG_variable: DW_AT_producer (strp)
  let abbreviations: [[UInt8]] = [[1, 0x11, 1, 0, 0], [2, 0x34, 0, 0x25, 0x0e, 0, 0], [0]]
  var sections = DWARFSections()
  sections.abbrev = Array(abbreviations.joined())
  sections.str = [0]
  let variables = [[UInt8]](repeating: [2, 0, 0, 0, 0], count: 1_000).joined()
  let unit = [4, 0, 0, 0, 0, 0, 8] + [1] + variables + [0]
  sections.info = littleEndian(UInt32(unit.count)) + unit
  var budget = WorkBudget(reading: unit.count)
  try dwarfFunctions(
    DWARF(sections, budget: &budget), symbols: [], loadAddress: 0, isRelocatable: true,
    budget: &budget
  ) { _, _ in }
  #expect(budget.stepsSpent >= 1_000 * (stepsPerEntry + 1 + stepsPerLookup))
}

/// 2,000 names of which any two begin alike for as long as the shorter is: their bytes are drawn as they are scanned, and
/// again as they are compared.
@Test func namesThatBeginAlikeAreDrawnAsTheyAreSorted() throws {
  let count = 2_000
  let bytes = Crafted.elfSymbolNamesOfOneBeginning(count: count)
  var budget = WorkBudget(reading: bytes.count)
  let symbols = try SymbolFile(bytes, debugID: "", budget: &budget).object.symbols
  #expect(symbols.map(\.name.utf8.count) == Array(1...count))
  #expect(budget.stepsSpent >= 2 * symbols.reduce(0) { $0 + $1.name.utf8.count })
}

/// A path is cleaned in one buffer, however many segments it has: the buffer is drawn before it is made and given back, and
/// so much stays drawn as a new string holds, nothing where the path is clean already.
@Test func aPathIsCleanedInOneBufferThatIsDrawn() throws {
  let clean = String(repeating: "/a", count: 1_000)
  for (path, cleaned) in [
    (clean, clean), (clean + "/../b/./", clean.dropLast(2) + "/b"),
    ("\(clean)\(String(repeating: "/..", count: 1_001))/b", "/b"),
  ] {
    let buffer = path.utf8.count + bytesPerObject
    let new = path == cleaned ? 0 : inString(cleaned.utf8.count)
    var budget = WorkBudget(bytes: buffer + new, steps: 0)
    let got = try cleanPath(path, budget: &budget)
    #expect(got == cleaned)
    #expect(budget.bytesSpent == new)
    unsafe #expect((storage(got) == storage(path)) == (path == cleaned))
    var small = WorkBudget(bytes: buffer + new - 1, steps: 0)
    #expect(throws: ParseError.self) { try cleanPath(path, budget: &small) }
  }
}

/// Each of 5,000 files is of a drive, and its directory of none, which is known once the 50,000 bytes of `//aaaa…` are read to
/// their end, where `/aaaa…` shows it by its second byte: they are read once, and not for each file.
@Test func aDirectorysDriveIsFoundOnceForAllItsFiles() throws {
  func time(_ root: String) throws -> Duration {
    let bytes = Crafted.elfFilesOfAnotherDrive(
      files: 5_000, directory: root + String(repeating: "a", count: 50_000))
    return try processorTime {
      var budget = WorkBudget(reading: bytes.count)
      try readTable(bytes, budget: &budget)
    }
  }
  let (ofAHost, ofTheRoot) = (try time("//"), try time("/"))
  #expect(ofAHost < ofTheRoot * 3, "\(ofAHost) for //, \(ofTheRoot) for /")
}

/// The most memory that this process held at once until now: getrusage counts it in KiB on Linux and in bytes on macOS.
private func peakMemory() -> Int {
  var usage = rusage()
  #if os(Linux)
    unsafe getrusage(Int32(RUSAGE_SELF.rawValue), &usage)
    return usage.ru_maxrss * 1_024
  #else
    unsafe getrusage(RUSAGE_SELF, &usage)
    return usage.ru_maxrss
  #endif
}

/// Each of 6,000 files has no name, or one that is not read, in one directory with a name of 200,000 bytes: a copy of that for
/// each would be 1,200 MB of which nothing is drawn. The table is read in a process of its own, whose memory no other test's
/// adds to.
@Test func filesOfNoNameHoldNoCopyOfTheirDirectory() async throws {
  await #expect(processExitsWith: .success) {
    for areUnread in [false, true] {
      let bytes = Crafted.elfFilesOfNoName(
        files: 6_000, areUnread: areUnread, directoryLength: 200_000)
      let before = peakMemory()
      var budget = WorkBudget(reading: bytes.count)
      try readTable(bytes, budget: &budget)
      let grown = peakMemory() - before
      precondition(grown < 64 << 20, "\(grown) bytes for a file of \(bytes.count)")
    }
  }
}

/// A path that is put under an empty directory, or an empty one under a directory, is the other as it is: one storage, and
/// nothing drawn. Any other join is a copy that is drawn before it is made.
@Test func aPathJoinedWithAnEmptyOneIsNotCopied() throws {
  let (long, file) = (
    "/" + String(repeating: "d", count: 1_000), String(repeating: "f", count: 1_000)
  )
  var room = WorkBudget(reading: 0)
  let (named, empty) = (
    try LineTableDirectory(long, under: nil, budget: &room),
    try LineTableDirectory("", under: nil, budget: &room)
  )
  var none = WorkBudget(bytes: 0, steps: 0)
  unsafe #expect(storage(try named.joined(with: "", budget: &none)) == storage(long))
  unsafe #expect(storage(try empty.joined(with: file, budget: &none)) == storage(file))
  #expect(throws: ParseError.self) { try named.joined(with: file, budget: &none) }
  // `//src` is made `/src`, a copy too
  var little = WorkBudget(bytes: inString(long.utf8.count) - 1, steps: 10_000)
  #expect(throws: ParseError.self) {
    try LineTableDirectory("/" + long, under: nil, budget: &little)
  }
}

/// An id is kept as text, each byte of it once a string of its own.
@Test func aBuildIDLongerThanAnyHashIsRefusedWithItsFix() throws {
  for (length, isRead) in [(20, true), (64, true), (65, false)] {
    let bytes = Crafted.elfOfALongBuildID(length: length)
    var budget = WorkBudget(reading: bytes.count)
    do {
      let slices = try SymbolFile.slices(of: bytes, budget: &budget)
      #expect(isRead, "an id of \(length) bytes was read")
      #expect(slices?.first?.debugID == String(repeating: "eb", count: length))
    } catch {
      #expect(!isRead, "\(length): \(error)")
      #expect(
        "\(error)".hasSuffix(
          "a GNU build id of \(length) bytes, past the 64 read: link it with --build-id=sha1"),
        "\(error)")
    }
  }
}

@Test func anInputsStepsAreBoundWhateverItsSize() {
  #expect(WorkBudget(reading: 0).stepsLimit == baseSteps)
  #expect(WorkBudget(reading: 1 << 20).stepsLimit == baseSteps + stepsPerByteRead << 20)
  #expect(WorkBudget(reading: 500 << 20).stepsLimit == maxSteps)
  #expect(WorkBudget(reading: .max).stepsLimit == maxSteps)
}

@Test func anInputsBytesAreBoundWhateverItsSize() {
  #expect(WorkBudget(reading: 0).bytesLimit == baseBytes)
  #expect(WorkBudget(reading: 1 << 20).bytesLimit == baseBytes + bytesPerByteRead << 20)
  #expect(WorkBudget(reading: 500 << 20).bytesLimit == maxBytes)
  // a body held beside its reading takes its own bytes of the most there are
  #expect(
    WorkBudget(readingHeld: 1 << 20, sharing: maxBytes).bytesLimit
      == WorkBudget(reading: 1 << 20).bytesLimit)
  #expect(WorkBudget(readingHeld: 500 << 20, sharing: maxBytes).bytesLimit == maxBytes - 500 << 20)
  #expect(WorkBudget(readingHeld: maxBytes + 1, sharing: maxBytes).bytesLimit == 0)
}

/// 100,000 sections share one 2 MB name that starts as a debug section's: a copy of it for each would draw its
/// bytes 100,000 times.
@Test func aLongSectionNameIsNotCopiedForEachSection() throws {
  let bytes = Crafted.elfSectionNames(count: 100_000, length: 2_000_000, debug: true)
  var budget = WorkBudget(reading: bytes.count)
  _ = try? readTable(bytes, budget: &budget)
  #expect(budget.bytesSpent < 4 * bytes.count)
}

/// No two names keep their bytes in one place, and every place has a name.
@Test func eachKeptDWARFSectionIsStored() {
  var sections = DWARFSections()
  for (index, section) in DWARFSections.kept.enumerated() {
    sections.store([UInt8(index)], as: section.name)
  }
  for (index, section) in DWARFSections.kept.enumerated() {
    #expect(sections[keyPath: section.data] == [UInt8(index)], "\(section.name)")
  }
  #expect(Mirror(reflecting: sections).children.count == DWARFSections.kept.count)
}
