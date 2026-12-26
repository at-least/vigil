import Budget
import CraftedInputs
import MarkRuns
import Testing

@testable import DebugInfo

func openAndLookUp(_ bytes: [UInt8], _ fixture: Fixture) {
  var budget = WorkBudget(reading: bytes.count)
  guard let table = try? SymbolTable(reading: bytes, debugID: fixture.debugID, budget: &budget)
  else {
    return
  }
  var lookups = WorkBudget(reading: 0)
  _ = try? table.locations(at: 0x1000, budget: &lookups)
  _ = try? table.locations(ofCallReturningTo: 0x5370, budget: &lookups)
}

@Test(arguments: fixtures)
func aFileCutShortOpensOrIsRefused(_ fixture: Fixture) throws {
  let data = try read(fixture.file)
  for length in Array(0..<min(512, data.count)) + Array(stride(from: 512, to: data.count, by: 211))
  {
    openAndLookUp(Array(data.prefix(length)), fixture)
  }
}

@Test(arguments: fixtures)
func aCorruptFileOpensOrIsRefused(_ fixture: Fixture) throws {
  let data = try read(fixture.file)
  let offsets =
    Array(0..<min(128, data.count)) + Array(stride(from: 128, to: data.count, by: data.count / 150))
  for (i, offset) in offsets.enumerated() {
    var corrupt = data
    corrupt[offset] = i.isMultiple(of: 2) ? 0xff : 0x80
    openAndLookUp(corrupt, fixture)
  }
}

func littleEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
  withUnsafeBytes(of: value.littleEndian) { unsafe Array($0) }
}

/// The functions of one DWARF 4 unit holding `entries`, read as an object file's.
func functions(abbrev: [UInt8], entries: [UInt8], addressSize: UInt8 = 8) throws
  -> [FunctionTree]
{
  var sections = DWARFSections()
  sections.abbrev = abbrev
  // 32-bit length, version 4, abbreviation offset 0, address size
  sections.info =
    littleEndian(UInt32(2 + 4 + 1 + entries.count)) + [4, 0, 0, 0, 0, 0, addressSize] + entries
  var budget = WorkBudget(reading: abbrev.count + entries.count)
  var functions: [FunctionTree] = []
  try dwarfFunctions(
    DWARF(sections, budget: &budget), symbols: [], loadAddress: 0, isRelocatable: true,
    budget: &budget
  ) { function, _ in functions.append(function) }
  return functions
}

/// The map of functions alone.
func locationMap(of functions: [FunctionBuilder], budget: inout WorkBudget) throws(ParseError)
  -> LocationMap
{
  var writer = LocationMap.Writer()
  for function in functions {
    try writer.add(try function.build(budget: &budget), budget: &budget)
  }
  return try LocationMap(writer, budget: &budget)
}

@Test func deeplyNestedEntriesAreReadWithoutRecursing() throws {
  // abbreviation 1: DW_TAG_compile_unit with children and no attribute
  let abbrev: [UInt8] = [1, 0x11, 1, 0, 0, 0]
  let entries = [UInt8](repeating: 1, count: 1_000_000)
  #expect(try functions(abbrev: abbrev, entries: entries).isEmpty)
}

/// A range list's base address selector is the address size's all-ones value, which no size past 8 has.
@Test func anAddressSizeNoMachineHasIsRefused() {
  #expect(throws: ParseError.self) {
    try functions(abbrev: [1, 0x11, 1, 0, 0, 0], entries: [1, 0], addressSize: 9)
  }
}

/// Extended numbering takes the section count from section 0's size, which the file may set to anything.
@Test func aSectionCountPastTheFileIsRefused() {
  // a 64-bit little-endian ELF header with no program headers, no section count and its section headers at 64
  var bytes: [UInt8] = [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1] + [UInt8](repeating: 0, count: 9)
  bytes += littleEndian(UInt16(3)) + littleEndian(UInt16(183)) + littleEndian(UInt32(1))
  bytes += littleEndian(UInt64(0)) + littleEndian(UInt64(0)) + littleEndian(UInt64(64))
  bytes += littleEndian(UInt32(0)) + littleEndian(UInt16(64)) + littleEndian(UInt16(56))
  bytes += littleEndian(UInt16(0)) + littleEndian(UInt16(64)) + littleEndian(UInt16(0))
  bytes += littleEndian(UInt16(0))
  // section 0: name, type 0, flags, address, offset, then its size, the section count
  bytes += [UInt8](repeating: 0, count: 32) + littleEndian(UInt64(Int.max))
  bytes += [UInt8](repeating: 0, count: 24)
  #expect(throws: SymbolFileError.self) { try open(bytes, debugID: "") }
}

/// The header's string table index is checked against the header's count, which extended numbering replaces.
@Test func aStringTableIndexPastTheExtendedCountIsRefused() {
  var bytes: [UInt8] = [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1] + [UInt8](repeating: 0, count: 9)
  bytes += littleEndian(UInt16(3)) + littleEndian(UInt16(183)) + littleEndian(UInt32(1))
  bytes += littleEndian(UInt64(0)) + littleEndian(UInt64(0)) + littleEndian(UInt64(64))
  bytes += littleEndian(UInt32(0)) + littleEndian(UInt16(64)) + littleEndian(UInt16(56))
  bytes += littleEndian(UInt16(0)) + littleEndian(UInt16(64)) + littleEndian(UInt16(0))
  bytes += littleEndian(UInt16(0xff10))
  // section 0 gives 0xff00 sections, all of them there and empty
  bytes += [UInt8](repeating: 0, count: 32) + littleEndian(UInt64(0xff00))
  bytes += [UInt8](repeating: 0, count: 24 + 64 * (0xff00 - 1))
  #expect(throws: SymbolFileError.self) { try open(bytes, debugID: "") }
}

/// A 64-bit unit length is read whole: cut to 32 bits, 2^32 + 12 is the 12 bytes that are there.
@Test func a64BitUnitLengthPastTheSectionIsRefused() throws {
  var sections = DWARFSections()
  sections.abbrev = [1, 0x11, 0, 0, 0, 0]
  // version 4, the abbreviations' offset, the address size and the root's abbreviation
  let unit: [UInt8] = [4, 0] + [UInt8](repeating: 0, count: 8) + [8, 1]
  for (length, isRead) in [(UInt64(12), true), (1 << 32 + 12, false), (.max, false)] {
    sections.info = littleEndian(UInt32.max) + littleEndian(length) + unit
    var budget = WorkBudget(reading: 100)
    do {
      let read = try DWARF(sections, budget: &budget)
      #expect(isRead, "\(length) was read")
      #expect(read.units.count == 1, "\(length)")
    } catch {
      #expect(!isRead, "\(length): \(error)")
      #expect("\(error)".contains("a unit of \(length) bytes"), "\(error)")
    }
  }
}

/// A line table of `version` whose header, after its length, is `header`, then `program`; `headerLength` where the file
/// says another length than the header's own.
private func lineTable(
  version: UInt16, compDir: String = "/src/app", header: [UInt8], program: [UInt8] = [],
  headerLength: UInt32? = nil
) throws -> LineTable? {
  // version 5 has the address and segment selector sizes before the header's length
  let body =
    littleEndian(version) + (version >= 5 ? [8, 0] : [])
    + littleEndian(headerLength ?? UInt32(header.count)) + header + program
  var sections = DWARFSections()
  sections.line = littleEndian(UInt32(body.count)) + body
  // one empty compile unit, as a file with no unit is refused
  sections.abbrev = [1, 0x11, 0, 0, 0, 0]
  sections.info = littleEndian(UInt32(8)) + [4, 0, 0, 0, 0, 0, 8, 1]
  var budget = WorkBudget(reading: body.count)
  return try LineTable(
    DWARF(sections, budget: &budget),
    key: LineTable.Key(offset: 0, compDir: TextByItsBytes(compDir), addressSize: 8),
    isRelocatable: true,
    budget: &budget)
}

/// Minimum instruction length 1, one operation, default_is_stmt, line base -5, line range 14, and opcode base 13 with
/// its 12 lengths.
private let lineHeader: [UInt8] =
  [1, 1, 1, 0xfb, 14, 13] + [0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1]

/// The header starts at byte 10, so a length of 2^32 - 10 ends it at 2^32: cut to 32 bits that is 0, and the bytes from
/// the table's own start would be run as its program.
@Test func aLineTablesHeaderPastItsEndIsRefused() throws {
  // no include directory, no file
  let header = lineHeader + [0, 0]
  #expect(try lineTable(version: 4, header: header) != nil)
  let wanted = "a header of 4294967286 bytes"
  let came = Result { try lineTable(version: 4, header: header, headerLength: 0xffff_fff6) }
  // the bytes run as a program are refused too, for what they happen to hold
  guard case .failure(ParseError.malformed(let reason)) = came else {
    Issue.record("came: \(came), wanted: a refusal as malformed, which names \(wanted)")
    return
  }
  #expect(reason.contains(wanted), "\(reason)")
}

/// DWARF 5 names a file by its path and its directory's index, and an absolute path is whole without the directory.
@Test func anAbsolutePathOfALineTablesFileIsNotPutUnderItsDirectory() throws {
  let path: [UInt8] = [1, 0x08]
  let directoryIndex: [UInt8] = [2, 0x0b]
  let header =
    lineHeader + [1] + path + [1] + Array("/src/app".utf8) + [0]
    + [2] + path + directoryIndex + [2]
    + Array("/usr/include/stdio.h".utf8) + [0, 0] + Array("main.c".utf8) + [0, 0]
  let table = try #require(try lineTable(version: 5, header: header))
  #expect(table.file(0) == "/usr/include/stdio.h")
  #expect(table.file(1) == "/src/app/main.c")
}

/// A file with an empty name, or with one in a form that is not read, as `DW_FORM_strx1` is, has no path, so that a row of it
/// names no folder as its source file.
@Test(arguments: [0x08, 0x25] as [UInt8])
func aFileOfALineTableWithNoNameHasNoPath(form: UInt8) throws {
  let directory: [UInt8] = [1, 1, 0x08, 1] + Array("/src/app".utf8) + [0]
  // one byte is the name in either form, an empty text or a number
  let nameless: [UInt8] = lineHeader + directory + [2, 1, form, 2, 0x0b, 1, 0, 0]
  // DW_LNE_set_address, DW_LNS_set_file 0, a row, DW_LNS_advance_pc 4, DW_LNE_end_sequence
  let program: [UInt8] =
    [0, 9, 2] + littleEndian(UInt64(0x1000)) + [4, 0, 1, 2, 4, 0, 1, 1]
  let table = try #require(try lineTable(version: 5, header: nameless, program: program))
  #expect(table.file(0) == nil)
  let rows = table.rows(in: AddressRange(begin: 0x1000, end: 0x1004))
  #expect(rows.map(\.address) == [0x1000])
  #expect(rows.map(\.file) == [nil])
}

/// One file of a DWARF 5 line table in a directory of its own, and what a frame shows of its path.
@Test(arguments: [
  ("/src", "/foo/../../b.c", "/b.c"), ("/foo", "../../b.c", "/b.c"),
  ("/src/", "./a//b.c", "/src/a/b.c"),
  ("src", "../../b.c", "../b.c"), ("src", "../a/./b.c", "a/b.c"),
  ("/", "<compiler-generated>", "<compiler-generated>"),
  // a build at the root of a container, or one whose compiler was told to write its folder as "/"
  ("/", "src/app/main.c", "/src/app/main.c"),
  ("//src", "b.c", "/src/b.c"), (#"C:\src"#, #"..\..\b.c"#, #"C:\b.c"#),
  (#"C:/src/"#, "a/b.c", #"C:\src\a\b.c"#),
  (#"C:\src"#, #"D:\b.c"#, #"D:\b.c"#), (#"\\host\share\src"#, #"..\..\b.c"#, #"\\host\share\b.c"#),
  (#"src\a"#, #"..\b.c"#, #"src\b.c"#),
  // two slashes are the root's one, and a host with its share only where one text holds both and a path behind them
  ("//src", "app/main.c", "/src/app/main.c"), ("//", "src/app/main.c", "/src/app/main.c"),
  ("///src", "app/main.c", "/src/app/main.c"), ("//src/app", "main.c", "/src/app/main.c"),
  ("/", "//src/main.c", "/src/main.c"), ("/", "//host/share/a.c", #"\\host\share\a.c"#),
  ("//host/share/", "foo/b.c", #"\\host\share\foo\b.c"#),
  // two backslashes begin a host
  (#"\\host"#, #"share\b.c"#, #"\\host\share\b.c"#),
  (#"\\host\share"#, "b.c", #"\\host\share\b.c"#),
  (#"\\host\share\"#, "b.c", #"\\host\share\b.c"#), ("/", #"\\host\share"#, #"\\host\share"#),
  ("/", #"\\host/share"#, #"\\host\share"#), (#"\\host\share"#, #"..\b.c"#, #"\\host\share\b.c"#),
  // an empty share is none, so nothing is left of it, nor of an empty host
  ("/", #"\\a\\b.c"#, #"\a\b.c"#), ("/", "//a//b.c", "/a/b.c"), ("//a/", "/b.c", "/b.c"),
  ("/", #"\\\a\b\c.c"#, #"\a\b\c.c"#),
  // from where a drive stands, and from its root
  ("/", "C:a/b.c", #"C:a\b.c"#), ("C:", "a/b.c", #"C:a\b.c"#), ("C:", "c:b.c", "C:b.c"),
  ("C:a", "b.c", #"C:a\b.c"#), ("C:a/", "../b.c", "C:b.c"), ("C:/", "a/b.c", #"C:\a\b.c"#),
  ("C:/a", "c:b.c", #"C:\a\b.c"#), ("", "C:a/b.c", #"C:a\b.c"#), (#"C:\a"#, "D:b.c", "D:b.c"),
])
func aPathIsOneTextHoweverItsLineTableHoldsIt(directory: String, name: String, path: String) throws
{
  let text: [UInt8] = [1, 0x08]
  let directoryIndex: [UInt8] = [2, 0x0b]
  let header =
    lineHeader + [1] + text + [1] + Array(directory.utf8) + [0]
    + [2] + text + directoryIndex + [1] + Array(name.utf8) + [0, 0]
  #expect(try #require(try lineTable(version: 5, header: header)).file(0) == path)
}

/// A directory of a line table is put under the compilation's, and a file under that: neither join puts a second separator
/// after a directory that ends with one, which would make the first two names of the path a host and its share.
@Test func aFileUnderAnIncludeDirectoryOfTheRootIsFromTheRoot() throws {
  let four: [UInt8] =
    lineHeader + Array("src/app".utf8) + [0, 0] + Array("main.c".utf8) + [0, 1, 0, 0] + [0]
  #expect(
    try #require(try lineTable(version: 4, compDir: "/", header: four)).file(1)
      == "/src/app/main.c")
  let text: [UInt8] = [1, 0x08]
  let directoryIndex: [UInt8] = [2, 0x0b]
  let five =
    lineHeader + [1] + text + [2] + Array("/".utf8) + [0] + Array("src/app".utf8) + [0]
    + [2] + text + directoryIndex + [1] + Array("main.c".utf8) + [0, 1]
  #expect(try #require(try lineTable(version: 5, header: five)).file(0) == "/src/app/main.c")
}

/// A line that 32 bits do not hold is no line a tool writes, and none is shown: cut to them it would be another line.
@Test func aLinePast32BitsIsNoLine() throws {
  var budget = WorkBudget(reading: 1_000)
  var function = FunctionBuilder(name: "f", language: .unmangled, address: 0, size: 8)
  let lines: [UInt64] = [UInt64(UInt32.max), 1 << 32 + 7]
  for (i, line) in lines.enumerated() {
    try function.addLine(
      LineInfo(address: UInt64(4 * i), size: 4, file: "a.c", line: line), budget: &budget)
  }
  let map = try locationMap(of: [function], budget: &budget)
  #expect(try map.locations(at: 0, budget: &budget).map(\.line) == [UInt32.max])
  #expect(try map.locations(at: 4, budget: &budget).map(\.line) == [nil])
}

/// Of calls inlined at one address and one depth, the one that the debug info lists first is shown, however many there are
/// and though another call comes before them.
@Test func ofInlinedCallsAtOnePlaceTheFirstIsShown() throws {
  for count in 2...9 {
    var budget = WorkBudget(reading: 1_000)
    var function = FunctionBuilder(name: "f", language: .unmangled, address: 0, size: 8)
    try function.addLine(
      LineInfo(address: 0, size: 8, file: "a.c", line: 1), budget: &budget)
    try function.addInlinee(
      Inlinee(depth: 0, name: "before", language: .unmangled, address: 0, size: 4), budget: &budget)
    for i in 0..<count {
      try function.addInlinee(
        Inlinee(depth: 0, name: "g\(i)", language: .unmangled, address: 4, size: 4), budget: &budget
      )
    }
    let map = try locationMap(of: [function], budget: &budget)
    #expect(try map.locations(at: 4, budget: &budget).map(\.function.name) == ["g0", "f"])
  }
}

/// Addresses past 4 GiB are not looked up, and a function that ends there has no end in the map: cut to 32 bits its end
/// would fall inside a function at the file's start and cut that one short.
@Test func aFunctionThatEndsPast4GiBCutsNoOther() throws {
  var budget = WorkBudget(reading: 1_000)
  var first = FunctionBuilder(name: "first", language: .unmangled, address: 0, size: 0x100)
  try first.addLine(
    LineInfo(address: 0, size: 0x100, file: "a.c", line: 1), budget: &budget)
  // ends at 0x1_0000_0010
  let long = FunctionBuilder(name: "long", language: .unmangled, address: 0x1000, size: 0xffff_f010)
  let map = try locationMap(of: [first, long], budget: &budget)
  #expect(try map.locations(at: 0x20, budget: &budget).map(\.function.name) == ["first"])
  #expect(try map.locations(at: 0x2000, budget: &budget).map(\.function.name) == ["long"])
}

/// An object file's relocations lie past its segment's sections, so the file's end bounds them and the segment's size
/// does not: neither a segment smaller than them nor one that claims to be vast changes the answer.
@Test func relocationsAreBoundByTheFileAndNotByTheirSegment() throws {
  let bytes = Crafted.machODuplicateDebugSections(count: 1, size: 64)
  // the header and the UUID command, then in the segment command its file size, and in its first section the
  // relocations' offset and count
  let segment = 32 + 24
  let (fileSize, relocations) = (segment + 48, segment + 72 + 56)
  func opens(segmentFileSize: UInt64, relocationsAt offset: Int) throws {
    var crafted = bytes
    crafted.replaceSubrange(fileSize..<(fileSize + 8), with: littleEndian(segmentFileSize))
    crafted.replaceSubrange(
      relocations..<(relocations + 8),
      with: littleEndian(UInt32(offset)) + littleEndian(UInt32(1)))
    _ = try open(crafted, debugID: "")
  }
  try opens(segmentFileSize: 0, relocationsAt: bytes.count - 8)
  for segmentFileSize in [0, UInt64(Int64.max)] {
    #expect(throws: SymbolFileError.self) {
      try opens(segmentFileSize: segmentFileSize, relocationsAt: bytes.count - 7)
    }
  }
}

/// The steps are those of a file of as many bytes as there are calls, so the work grows no faster than their depth: one
/// step for each pair of them would be 5 * 10^9.
@Test func deeplyInlinedCallsAreBuiltAndLookedUpWithoutRecursing() throws {
  let depth = 100_000
  var budget = WorkBudget(bytes: maxBytes, steps: WorkBudget(reading: depth).stepsLimit)
  var builder = FunctionBuilder(
    name: "f", language: .unmangled, address: 0x1000, size: UInt64(2 * depth + 2))
  // each call starts a byte after its caller and ends a byte before it
  for d in 0..<depth {
    try builder.addInlinee(
      Inlinee(
        depth: d, name: "g\(d)", language: .unmangled, address: 0x1001 + UInt64(d),
        size: UInt64(2 * (depth - d)), callFile: "a.c", callLine: UInt64(d)), budget: &budget)
  }
  try builder.addLine(
    LineInfo(address: 0x1000 + UInt64(depth), size: 1, file: "a.c", line: 1), budget: &budget)
  let map = try locationMap(of: [builder], budget: &budget)
  let names = try map.locations(at: 0x1000 + UInt64(depth), budget: &budget).map(\.function.name)
  #expect(names.count == depth + 1)
  #expect(names.first == "g\(depth - 1)")
  #expect(names.last == "f")
}

/// Which reference the chain is made of, and so which bound it meets.
enum ReferenceChain: CaseIterable, Sendable {
  /// DW_AT_specification, which only the name follows: the name is at the chain's end.
  case specification
  /// DW_AT_abstract_origin, which the language follows past the name: the name is at the first link.
  case abstractOrigin
}

/// A function whose chain is `links` references long, `maxResolveFunctionDepth` accepted and one more refused.
@Test(
  arguments: ReferenceChain.allCases, [maxResolveFunctionDepth, maxResolveFunctionDepth + 1])
func aChainOfReferencesPastItsBoundIsRefused(_ chain: ReferenceChain, _ links: Int) throws {
  let reference: UInt8 = chain == .specification ? 0x47 : 0x31
  let abbrev: [UInt8] = [
    // 1: DW_TAG_compile_unit with children
    1, 0x11, 1, 0, 0,
    // 2: DW_TAG_subprogram: DW_AT_low_pc (addr), DW_AT_high_pc (data4), the reference (ref4)
    2, 0x2e, 0, 0x11, 0x01, 0x12, 0x06, reference, 0x13, 0, 0,
    // 3: DW_TAG_subprogram: the reference (ref4)
    3, 0x2e, 0, reference, 0x13, 0, 0,
    // 4: DW_TAG_subprogram: DW_AT_name (string)
    4, 0x2e, 0, 0x03, 0x08, 0, 0,
    // 5: DW_TAG_subprogram: DW_AT_name (string), the reference (ref4)
    5, 0x2e, 0, 0x03, 0x08, reference, 0x13, 0, 0,
    0,
  ]
  let name = Array("f".utf8) + [0]
  // the function refers to the first link, each link to the next, the last link to an entry with the name
  let linkAbbreviations: [UInt8] = (1..<links).map { $0 == 1 && chain == .abstractOrigin ? 5 : 3 }
  // the unit's header takes 11 bytes, its root 1, the function 17
  var offsets: [UInt32] = []
  var offset = UInt32(11 + 1 + 17)
  for abbreviation in linkAbbreviations {
    offsets.append(offset)
    offset += abbreviation == 5 ? UInt32(1 + name.count + 4) : 5
  }
  offsets.append(offset)
  var entries: [UInt8] = [1, 2] + littleEndian(UInt64(0x1000)) + littleEndian(UInt32(0x10))
  entries += littleEndian(offsets[0])
  for (abbreviation, next) in zip(linkAbbreviations, offsets.dropFirst()) {
    entries += [abbreviation] + (abbreviation == 5 ? name : []) + littleEndian(next)
  }
  entries += [4] + name + [0]
  if links > maxResolveFunctionDepth {
    #expect(throws: ParseError.self) { try functions(abbrev: abbrev, entries: entries) }
  } else {
    let named = try functions(abbrev: abbrev, entries: entries)
    #expect(named.map { $0.nodes[FunctionTree.root].name } == ["f"])
  }
}

/// Slices that share their bytes would each be copied out: a few MB could ask for GBs.
@Test func universalSlicesAreFewAndApart() throws {
  func universal(_ slices: [(start: UInt32, size: UInt32)], bytes: Int) -> [UInt8] {
    var data =
      littleEndian(UInt32(0xcafe_babe).byteSwapped)
      + littleEndian(UInt32(slices.count).byteSwapped)
    for slice in slices {
      data +=
        [UInt8](repeating: 0, count: 8) + littleEndian(slice.start.byteSwapped)
        + littleEndian(slice.size.byteSwapped) + [0, 0, 0, 0]
    }
    return data + [UInt8](repeating: 0, count: bytes)
  }
  var budget = WorkBudget(reading: 0)
  #expect(throws: SymbolFileError.self) {
    try universalSlices(
      universal(Array(repeating: (4_096, 16), count: 65), bytes: 8_192), budget: &budget)
  }
  let shared = universal([(4_096, 64), (4_096, 64), (4_160, 64)], bytes: 8_192)
  let reasons = try universalSlices(shared, budget: &budget).map { slice -> String in
    guard case .failure(let error) = slice else { return "parsed" }
    return error.description
  }
  #expect(reasons.count == 3)
  #expect(!reasons[0].contains("overlaps"))
  #expect(reasons[1].contains("overlaps"))
  #expect(!reasons[2].contains("overlaps"))
}

/// Each compressed section is held to the bound before it is inflated, and so are a file's together.
@Test func compressedSectionsAreBoundTogether() throws {
  func elf(claiming sizes: [UInt64]) -> [UInt8] {
    let count = sizes.count + 1
    var bytes: [UInt8] = [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1] + [UInt8](repeating: 0, count: 9)
    bytes += littleEndian(UInt16(1)) + littleEndian(UInt16(183)) + littleEndian(UInt32(1))
    bytes += littleEndian(UInt64(0)) + littleEndian(UInt64(0)) + littleEndian(UInt64(64))
    bytes += littleEndian(UInt32(0)) + littleEndian(UInt16(64)) + littleEndian(UInt16(56))
    bytes += littleEndian(UInt16(0)) + littleEndian(UInt16(64)) + littleEndian(UInt16(count))
    bytes += littleEndian(UInt16(0))
    bytes += [UInt8](repeating: 0, count: 64)
    let headers = 64 + 64 * count
    for index in sizes.indices {
      // name, PROGBITS, SHF_COMPRESSED, address, offset, size, link, info, alignment, entry size
      bytes += littleEndian(UInt32(0)) + littleEndian(UInt32(1)) + littleEndian(UInt64(0x800))
      bytes += littleEndian(UInt64(0)) + littleEndian(UInt64(headers + 24 * index))
      bytes += littleEndian(UInt64(24)) + [UInt8](repeating: 0, count: 24)
    }
    for size in sizes {
      // ELFCOMPRESS_ZSTD, reserved, the inflated size, alignment
      bytes +=
        littleEndian(UInt32(2)) + littleEndian(UInt32(0)) + littleEndian(size)
        + littleEndian(UInt64(1))
    }
    return bytes
  }
  var budget = WorkBudget(bytes: .max, steps: .max)
  #expect(throws: Never.self) { try ELFFile(elf(claiming: [600 << 20]), budget: &budget) }
  #expect(throws: ParseError.self) {
    try ELFFile(elf(claiming: [600 << 20, 600 << 20]), budget: &budget)
  }
}

/// Units pointing into one another's abbreviation tables would each read to the section's end.
@Test func abbreviationTablesAreReadOnce() throws {
  func unit(abbreviationOffset: UInt32) -> [UInt8] {
    littleEndian(UInt32(2 + 4 + 1 + 1)) + [4, 0] + littleEndian(abbreviationOffset) + [8, 0]
  }
  var sections = DWARFSections()
  // abbreviations 1 and 2, then the end; the second table starts at abbreviation 2
  sections.abbrev = [1, 0x11, 0, 0, 0, 2, 0x11, 0, 0, 0, 0]
  sections.info = unit(abbreviationOffset: 0) + unit(abbreviationOffset: 0)
  var budget = WorkBudget(reading: 0)
  #expect(throws: Never.self) { try DWARF(sections, budget: &budget) }
  sections.info = unit(abbreviationOffset: 0) + unit(abbreviationOffset: 5)
  #expect(throws: ParseError.self) { try DWARF(sections, budget: &budget) }
}
