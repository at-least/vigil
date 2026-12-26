import CZlib

/// Inputs built to make a reader do more work than their size warrants, without a budget (allocations or loops that grow
/// with the square of their bytes, or double with every few of them), or to end the process of a JSONDecoder. The readers'
/// tests, the acceptance tests and ReaderFuzz read them.
public enum Crafted {
  /// A C++ name of `levels` closures whose two parameters are each the closure before: 14 bytes a level at most, and a
  /// walk that looks into each visits 2^levels.
  public static func cxxNameOfSharedClosures(levels: Int) -> String {
    func substitution(_ n: Int) -> String {
      n == 0 ? "S_" : "S\(String(n - 1, radix: 36).uppercased())_"
    }
    return "_Z1fNUlvE_E"
      + (0..<levels).map { "NUl\(substitution($0))\(substitution($0))E_E" }.joined()
  }

  /// A C++ name of `levels` argument packs whose two arguments are each the pack before, the first of them empty: to
  /// find whether the last prints anything, 2^levels are asked, and none is printed.
  public static func cxxNameOfSharedEmptyPacks(levels: Int) -> String {
    var name = "1fIJTL\(levels - 2)__TL\(levels - 2)__EEvv"
    for level in stride(from: levels - 1, through: 1, by: -1) {
      let parameter = level == 1 ? "T_" : "TL\(level - 2)__"
      name = "1fIJ\(parameter)\(parameter)EEvZ\(name)E1x"
    }
    return "_Z1fIJEEvZ\(name)E1x"
  }

  /// A C++ name of a function whose one template argument is the character A written with `digits` leading zeros, and
  /// whose return type names it `uses` times in a char array's initializer, 2 bytes each: read for each, the literal is
  /// `digits` * `uses` digits.
  public static func cxxNameOfASharedLongLiteral(digits: Int, uses: Int) -> String {
    "_Z1fILc" + String(repeating: "0", count: digits) + "65EEvDTtlA\(uses)_c"
      + String(repeating: "T_", count: uses) + "EE"
  }

  /// A C++ name of `locals` local names, each in the function of the one before, all of which end where `digits` digits
  /// follow, which are the next name's length and no discriminator; they lie in the template arguments of `casts` cast
  /// operators, each of which reads what is in it twice.
  public static func cxxNameOfLocalNamesBeforeDigits(locals: Int, digits: Int, casts: Int) -> String
  {
    "_ZTVN1ACI1" + String(repeating: "N1AcvT_I", count: casts)
      + String(repeating: "Z1fE", count: locals) + "1x" + String(repeating: "0", count: digits)
      + "1y" + String(repeating: "EE", count: casts) + "E"
  }

  /// A Swift name of a tuple of `runs` times 2,047 elements, 6 bytes a run, taken as a function's parameters, whose
  /// labels are taken off the tuple one by one.
  public static func swiftNameOfRepeatedParameters(runs: Int) -> String {
    "_T0ySi_" + String(repeating: "S2047i", count: runs) + "tcD"
  }

  /// `length` bytes of combining marks in a row, U+0301 and U+0316 in turn, whose classes are out of order: Swift sorts such
  /// a run to hash or compare the String it is in.
  public static func oneMarkRun(length: Int) -> String {
    String(repeating: "\u{301}\u{316}", count: length / 4)
  }

  /// Some `length` bytes of letters with 30 such marks each, the longest run that is not cut.
  public static func lettersOfThirtyMarks(length: Int) -> String {
    let letter = "a" + oneMarkRun(length: 60)
    return String(repeating: letter, count: length / letter.utf8.count)
  }

  /// The GNU build id of every ELF file made here.
  public static let elfBuildID = String(repeating: "eb", count: 20)

  /// An ELF library of a function of 4 bytes for each of `names`, each where `address` puts its number,
  /// its debug info one unit that says nothing of them. A name given more than once is one string of the file.
  public static func elfFunctions(
    named names: [String], at address: (Int) -> Int = { 0x10 * ($0 + 1) }
  ) -> [UInt8] {
    // DW_TAG_compile_unit, no children, no attributes
    let abbrev: [UInt8] = [1, 0x11, 0, 0, 0, 0]
    let unit = le32(8) + le16(4) + le32(0) + [8, 1]
    var strings = StringSection()
    var symbols = [UInt8](repeating: 0, count: 24)
    for (i, name) in names.enumerated() {
      symbols += le32(strings.offset(of: name)) + [0x12, 0] + le16(1) + le64(address(i)) + le64(4)
    }
    let afterUnit = unit.count + abbrev.count
    return elf(
      [
        ElfSection(name: ".text", type: 1, flags: 0x6, offset: 0, size: unit.count),
        ElfSection(name: ".debug_info", type: 1, offset: 0, size: unit.count),
        ElfSection(name: ".debug_abbrev", type: 1, offset: unit.count, size: abbrev.count),
        ElfSection(
          name: ".symtab", type: 2, offset: afterUnit, size: symbols.count, link: 5, info: 1),
        ElfSection(
          name: ".strtab", type: 3, offset: afterUnit + symbols.count, size: strings.bytes.count),
      ], data: unit + abbrev + symbols + strings.bytes)
  }

  /// A string section, which holds each string once.
  private struct StringSection {
    private(set) var bytes: [UInt8] = [0]
    // lookup: where a string begins that the section holds already, found by its bytes
    private var offsets: [[UInt8]: Int] = [:]

    mutating func offset(of string: String) -> Int {
      let string = Array(string.utf8)
      if let known = offsets[string] {
        return known
      }
      let offset = bytes.count
      bytes += string + [0]
      offsets[string] = offset
      return offset
    }
  }

  /// A tombstone whose crashing thread stands at each of `offsets` in turn, the first where it crashed, in a library of
  /// the app's own of the build id `buildID`.
  public static func tombstone(at offsets: [Int], buildID: String) -> [UInt8] {
    var thread = Protobuf.varint(1, 7)
    for offset in offsets {
      thread += Protobuf.message(
        4,
        Protobuf.varint(1, UInt64(offset))
          + Protobuf.message(6, Array("/data/app/shop/lib/arm64/libshop.so".utf8))
          + Protobuf.message(8, Array(buildID.utf8)))
    }
    return Protobuf.varint(6, 7) + Protobuf.message(10, Protobuf.message(2, Array("SIGSEGV".utf8)))
      + Protobuf.message(16, Protobuf.varint(1, 7) + Protobuf.message(2, thread))
  }

  /// A 64-bit arm64 dSYM whose `count` function symbols all name one string of `length` bytes.
  public static func machOSymbolNames(count: Int, length: Int) -> [UInt8] {
    let uuid: [UInt8] = [
      0x3a, 0xa4, 0x44, 0x74, 0xdc, 0x71, 0x3f, 0x3c, 0xad, 0xed, 0x94, 0xc8, 0xdb, 0x9f, 0xbb,
      0xbb,
    ]
    let uuidCommand = le32(0x1b) + le32(24) + uuid
    let text =
      name16("__text") + name16("__TEXT") + le64(0x1000) + le64(0x1000) + le32(0) + le32(0)
      + le32(0) + le32(0) + le32(0x8000_0400) + le32(0) + le32(0) + le32(0)
    let textSegment =
      le32(0x19) + le32(72 + 80) + name16("__TEXT") + le64(0) + le64(0x2000) + le64(0) + le64(0)
      + le32(5) + le32(5) + le32(1) + le32(0) + text
    let info =
      name16("__debug_info") + name16("__DWARF") + le64(0) + le64(16) + le32(32) + le32(0)
      + le32(0) + le32(0) + le32(0) + le32(0) + le32(0) + le32(0)
    let dwarfSegment =
      le32(0x19) + le32(72 + 80) + name16("__DWARF") + le64(0) + le64(0) + le64(0) + le64(0)
      + le32(0) + le32(0) + le32(1) + le32(0) + info
    let commandsSize = uuidCommand.count + textSegment.count + dwarfSegment.count + 24
    let symbolsOffset = 32 + commandsSize
    let stringsOffset = symbolsOffset + count * 16
    let symtab =
      le32(0x2) + le32(24) + le32(symbolsOffset) + le32(count) + le32(stringsOffset) + le32(length)
    let header =
      le32(0xfeed_facf) + le32(0x0100_000c) + le32(0) + le32(10) + le32(4) + le32(commandsSize)
      + le32(0) + le32(0)
    var bytes = header + uuidCommand + textSegment + dwarfSegment + symtab
    bytes.reserveCapacity(stringsOffset + length)
    for i in 0..<count {
      bytes += le32(0) + [0x0f, 1] + le16(0) + le64(0x1000 + i)
    }
    return bytes + [UInt8(ascii: "_")] + [UInt8](repeating: UInt8(ascii: "A"), count: length - 1)
  }

  /// A Mach-O dSYM whose `count` sections are all `__debug_<name>` over one region of `size` bytes.
  public static func machODuplicateDebugSections(count: Int, size: Int, name: String = "line")
    -> [UInt8]
  {
    let uuid = [UInt8](repeating: 0x3a, count: 16)
    let uuidCommand = le32(0x1b) + le32(24) + uuid
    let commandsSize = 24 + 72 + 80 * (count + 1)
    let dataOffset = 32 + commandsSize
    func section(_ name: String, size: Int) -> [UInt8] {
      name16(name) + name16("__DWARF") + le64(0) + le64(size) + le32(dataOffset) + le32(0)
        + le32(0) + le32(0) + le32(0) + le32(0) + le32(0) + le32(0)
    }
    var segment =
      le32(0x19) + le32(72 + 80 * (count + 1)) + name16("__DWARF") + le64(0) + le64(0) + le64(0)
      + le64(0) + le32(0) + le32(0) + le32(count + 1) + le32(0) + section("__debug_info", size: 16)
    for _ in 0..<count {
      segment += section("__debug_\(name)", size: size)
    }
    let header =
      le32(0xfeed_facf) + le32(0x0100_000c) + le32(0) + le32(10) + le32(2) + le32(commandsSize)
      + le32(0) + le32(0)
    return header + uuidCommand + segment + [UInt8](repeating: 0, count: size)
  }

  /// An ELF file of `count` sections, every one named by the one `length`-byte name of its name table; where `debug`
  /// says so, the name starts with ".debug_" and a `.debug_info` section has the DWARF read.
  public static func elfSectionNames(count: Int, length: Int, debug: Bool = false) -> [UInt8] {
    let prefix = debug ? Array(".debug_".utf8) : []
    let info = Array(".debug_info".utf8) + [0]
    let names =
      [0] + prefix + [UInt8](repeating: UInt8(ascii: "A"), count: length - prefix.count) + [0]
      + (debug ? info : [])
    let sectionsOffset = (64 + names.count + 7) & ~7
    let total = count + (debug ? 3 : 2)
    let extended = total >= 0xff00
    var headers = sectionHeader(
      name: 0, type: 0, offset: 0, size: extended ? total : 0, link: extended ? 1 : 0)
    headers += sectionHeader(name: 1, type: 3, offset: 64, size: names.count)
    if debug {
      headers += sectionHeader(name: names.count - info.count, type: 1, offset: 64, size: 0)
    }
    for _ in 0..<count {
      headers += sectionHeader(name: 1, type: 1, offset: 64, size: 0)
    }
    return elfHeader(
      sectionsOffset: sectionsOffset, sectionCount: extended ? 0 : total, namesIndex: 1)
      + names + [UInt8](repeating: 0, count: sectionsOffset - 64 - names.count) + headers
  }

  /// An ELF library whose `count` function symbols all name one string of `length` bytes; `atOneAddress` puts them
  /// all at one address, naming the string and its suffix a byte on in turn.
  public static func elfSymbolNames(count: Int, length: Int, atOneAddress: Bool = false) -> [UInt8]
  {
    let strings = [UInt8](repeating: UInt8(ascii: "A"), count: length - 1) + [0]
    var symbols = [UInt8](repeating: 0, count: 24)
    symbols.reserveCapacity(24 * (count + 1))
    for i in 0..<count {
      let name = atOneAddress ? i % 2 : 0
      let address = atOneAddress ? 0x10 : 0x10 + i
      symbols += le32(name) + [0x12, 0] + le16(1) + le64(address) + le64(4)
    }
    return elf(
      [
        ElfSection(name: ".text", type: 1, flags: 0x6, offset: 0, size: 16),
        ElfSection(name: ".debug_info", type: 1, offset: 0, size: 16),
        ElfSection(name: ".symtab", type: 2, offset: 16, size: symbols.count, link: 4, info: 1),
        ElfSection(name: ".strtab", type: 3, offset: 16 + symbols.count, size: strings.count),
      ], data: [UInt8](repeating: 0, count: 16) + symbols + strings)
  }

  /// An ELF library of `count` function symbols at one address, whose names are the ends of one string of as many letters,
  /// one of each length: any two begin alike for as long as the shorter is.
  public static func elfSymbolNamesOfOneBeginning(count: Int) -> [UInt8] {
    var symbols = [UInt8](repeating: 0, count: 24)
    for i in 0..<count {
      symbols += le32(i) + [0x12, 0] + le16(1) + le64(0x10) + le64(4)
    }
    let strings = [UInt8](repeating: UInt8(ascii: "A"), count: count) + [0]
    return elf(
      [
        ElfSection(name: ".text", type: 1, flags: 0x6, offset: 0, size: 16),
        ElfSection(name: ".symtab", type: 2, offset: 16, size: symbols.count, link: 3, info: 1),
        ElfSection(name: ".strtab", type: 3, offset: 16 + symbols.count, size: strings.count),
      ], data: [UInt8](repeating: 0, count: 16) + symbols + strings)
  }

  /// An ELF library whose first note is a GNU build id of `length` bytes.
  public static func elfOfALongBuildID(length: Int) -> [UInt8] {
    let note =
      le32(4) + le32(length) + le32(3) + Array("GNU".utf8) + [0]
      + [UInt8](repeating: 0xeb, count: length)
    return elf(
      [
        ElfSection(name: ".note.gnu.build-id", type: 7, flags: 2, offset: 0, size: note.count),
        ElfSection(name: ".debug_info", type: 1, offset: 0, size: 16),
      ], data: note)
  }

  /// An ELF library whose line program has one file, in a directory with a name of `length` bytes.
  public static func elfFileOfALongDirectory(length: Int) -> [UInt8] {
    let directory =
      [UInt8(ascii: "/")] + [UInt8](repeating: UInt8(ascii: "d"), count: length - 1) + [0]
    return elfOfOneUnit(
      rootAttributes: (specs: [0x10, 0x17], values: le32(0)), abbreviations: [],
      children: { _ in [] }, line: lineProgram(directory: directory, rows: 0))
  }

  /// An ELF library whose line program has one file, in a directory of `count` segments of one letter.
  public static func elfFileOfManySegments(count: Int) -> [UInt8] {
    elfOfOneUnit(
      rootAttributes: (specs: [0x10, 0x17], values: le32(0)), abbreviations: [],
      children: { _ in [] },
      line: lineProgram(directory: Array(String(repeating: "/a", count: count).utf8) + [0], rows: 0)
    )
  }

  /// An ELF library whose line program has `files` files `C:a`, each in `directory`, which is of another drive or of none.
  public static func elfFilesOfAnotherDrive(files: Int, directory: String) -> [UInt8] {
    let file = Array("C:a".utf8) + [0, 1, 0, 0]
    return elfOfOneUnit(
      rootAttributes: (specs: [0x10, 0x17], values: le32(0)), abbreviations: [],
      children: { _ in [] },
      line: lineProgram(
        directory: Array(directory.utf8) + [0],
        files: Array([[UInt8]](repeating: file, count: files).joined()), rows: 0))
  }

  /// An ELF library whose DWARF 5 line program has `files` files in one directory with a name of `length` bytes, each with an
  /// empty name, or, where `areUnread`, with one that a number of a table names (`DW_FORM_strx1`): either is one byte, 0.
  public static func elfFilesOfNoName(files: Int, areUnread: Bool, directoryLength length: Int)
    -> [UInt8]
  {
    let directory = [UInt8(ascii: "/")] + [UInt8](repeating: UInt8(ascii: "d"), count: length - 1)
    // as in `lineProgram`; then the directories' form (DW_LNCT_path of DW_FORM_string) and the one directory
    var header: [UInt8] = [1, 1, 1, 0xfb, 14, 13] + [0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1]
    header += [1, 1, 0x08, 1] + directory + [0]
    // the files' form, with DW_LNCT_directory_index of DW_FORM_data1; the count is written in three bytes of LEB128
    header += [2, 1, areUnread ? 0x25 : 0x08, 2, 0x0b]
    header += [UInt8(files & 0x7f | 0x80), UInt8(files >> 7 & 0x7f | 0x80), UInt8(files >> 14)]
    header += [UInt8](repeating: 0, count: 2 * files)
    // version 5: addresses of 8 bytes, and segment selectors of none
    let body = le16(5) + [8, 0] + le32(header.count) + header
    return elfOfOneUnit(
      rootAttributes: (specs: [0x10, 0x17], values: le32(0)), abbreviations: [],
      children: { _ in [] }, line: le32(body.count) + body)
  }

  /// An ELF object of `symbols` symbols whose `.debug_info` has `count` relocation sections, all over the bytes of the
  /// symbol table. The same 24 bytes are a symbol (its name, type and section, then its value and its size) and a
  /// relocation (its offset, then its symbol's number with its type, and its addend), so each symbol but the first two is
  /// a relocation that is applied: at offset 0, by symbol 1, as R_AARCH64_ABS64. Symbol 0 names no symbol as a
  /// relocation, and symbol 1, alone in a section, lies past the section's end.
  public static func elfRelocations(count: Int, symbols: Int) -> [UInt8] {
    var table = [UInt8](repeating: 0, count: 24)
    for i in 0..<symbols {
      table += le32(0) + [0, 0] + le16(i == 0 ? 1 : 0) + le64(1 << 32 | 257) + le64(0)
    }
    var sections = [
      ElfSection(name: ".debug_info", type: 1, offset: 0, size: 64),
      ElfSection(name: ".symtab", type: 2, offset: 64, size: table.count, link: 3, info: 1),
      ElfSection(name: ".strtab", type: 3, offset: 0, size: 1),
    ]
    for _ in 0..<count {
      sections.append(
        ElfSection(
          name: ".rela.debug_info", type: 4, offset: 64, size: table.count, link: 2, info: 1))
    }
    return elf(sections, data: [UInt8](repeating: 0, count: 64) + table, type: 1)
  }

  /// An ELF object whose symbol table is zlib's stream of `claim` zeros, and `count` relocation sections of
  /// `.debug_info`.
  public static func elfCompressedRelocations(count: Int, claim: Int) -> [UInt8] {
    let symbols = le32(1) + le32(0) + le64(claim) + le64(1) + compressedZeros(claim)
    var sections = [
      ElfSection(name: ".debug_info", type: 1, offset: 0, size: 64),
      ElfSection(
        name: ".symtab", type: 2, flags: 0x800, offset: 64 + 24, size: symbols.count, link: 3,
        info: 1),
      ElfSection(name: ".strtab", type: 3, offset: 0, size: 1),
    ]
    for _ in 0..<count {
      sections.append(
        ElfSection(name: ".rela.debug_info", type: 4, offset: 64, size: 24, link: 2, info: 1))
    }
    return elf(
      sections, data: [UInt8](repeating: 0, count: 64 + 24) + symbols, type: 1)
  }

  /// An ELF library whose symbol table, compressed in a way no reader takes, has a name of `length` bytes: what refuses it
  /// quotes the name.
  public static func elfLibraryOfALongRefusedSectionName(length: Int) -> [UInt8] {
    // the compression's type, which is none of zlib's and zstd's, then its size and alignment
    let table = le32(9) + le32(0) + le64(24) + le64(1)
    return elf(
      [
        ElfSection(
          name: String(repeating: "A", count: length), type: 2, flags: 0x800, offset: 0,
          size: table.count)
      ], data: table)
  }

  /// An ELF library whose first `count` sections are notes over one region of `size` zeros, a whole number of times the 12
  /// bytes of an empty note, none of them a build id.
  public static func elfNotesOverOneRegion(count: Int, size: Int) -> [UInt8] {
    elf(
      (0..<count).map { ElfSection(name: ".note.\($0)", type: 7, offset: 0, size: size) },
      data: [UInt8](repeating: 0, count: size))
  }

  /// An ELF library whose `count` sections are all `.debug_<name>` over one region of `size` bytes.
  public static func elfDuplicateDebugSections(count: Int, size: Int, name: String = "line")
    -> [UInt8]
  {
    elf(
      [ElfSection(name: ".debug_info", type: 1, offset: 0, size: 64)]
        + [ElfSection](
          repeating: ElfSection(name: ".debug_\(name)", type: 1, offset: 0, size: size),
          count: count),
      data: [UInt8](repeating: 0, count: size))
  }

  /// An ELF library of `units` compile units that all point their DW_AT_stmt_list at one line program of `rows` rows.
  public static func elfSharedLineProgram(units: Int, rows: Int) -> [UInt8] {
    // DW_TAG_compile_unit, no children: DW_AT_low_pc (addr), DW_AT_stmt_list (sec_offset)
    let abbrev: [UInt8] = [1, 0x11, 0, 0x11, 0x01, 0x10, 0x17, 0, 0, 0]
    let unit = le32(20) + le16(4) + le32(0) + [8, 1] + le64(0x10) + le32(0)
    var info: [UInt8] = []
    info.reserveCapacity(unit.count * units)
    for _ in 0..<units {
      info += unit
    }
    // version 4: minimum instruction length 1, maximum operations 1, default_is_stmt, line base -5, line range 14,
    // opcode base 13 and its 12 lengths, no include directory, one file
    let headerRest: [UInt8] =
      [1, 1, 1, 0xfb, 14, 13] + [0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1] + [0]
      + Array("a.c".utf8) + [0, 0, 0, 0] + [0]
    // DW_LNE_set_address 0x10, then a special opcode per row, then DW_LNE_end_sequence
    let program =
      [0, 9, 2] + le64(0x10) + [UInt8](repeating: 0x20, count: rows) + [0, 1, 1]
    let body = le16(4) + le32(headerRest.count) + headerRest + program
    let line = le32(body.count) + body
    return elf(
      [
        ElfSection(name: ".text", type: 1, flags: 0x6, offset: 0, size: 16),
        ElfSection(name: ".debug_info", type: 1, offset: 0, size: info.count),
        ElfSection(name: ".debug_abbrev", type: 1, offset: info.count, size: abbrev.count),
        ElfSection(
          name: ".debug_line", type: 1, offset: info.count + abbrev.count, size: line.count),
      ], data: info + abbrev + line)
  }

  /// An ELF library of some `size` bytes and one compile unit, whose name takes half of them and whose functions, of 5
  /// bytes each, the other half: each has its code in one empty range list, whose addresses count from the unit's.
  public static func elfRangesOfALongNamedUnit(size: Int) -> [UInt8] {
    // DW_TAG_compile_unit, children: DW_AT_name (string), DW_AT_low_pc (addr); DW_TAG_subprogram, no children:
    // DW_AT_ranges (sec_offset)
    let abbrev: [UInt8] =
      [1, 0x11, 1, 0x03, 0x08, 0x11, 0x01, 0, 0] + [2, 0x2e, 0, 0x55, 0x17, 0, 0] + [0]
    let root =
      [1] + [UInt8](repeating: UInt8(ascii: "a"), count: size / 2) + [0] + le64(0x10)
    let functions = [[UInt8]](repeating: [2] + le32(0), count: size / 10).joined()
    let body = le16(4) + le32(0) + [8] + root + functions + [0]
    let info = le32(body.count) + body
    return elf(
      [
        ElfSection(name: ".text", type: 1, flags: 0x6, offset: 0, size: 16),
        ElfSection(name: ".debug_info", type: 1, offset: 0, size: info.count),
        ElfSection(name: ".debug_abbrev", type: 1, offset: info.count, size: abbrev.count),
        ElfSection(
          name: ".debug_ranges", type: 1, offset: info.count + abbrev.count, size: 16),
      ], data: info + abbrev + [UInt8](repeating: 0, count: 16))
  }

  /// An ELF library whose debug entries make far more than their bytes: a function that names a second entry as its
  /// abstract origin, which names a third, both of them with three strings, each the one string of `length` bytes that
  /// are no UTF-8, which a string holds as three bytes each.
  public static func elfOriginsWithStringsOfNoUTF8(length: Int) -> [UInt8] {
    let strings: [UInt8] = [0x25, 0x0e, 0x1b, 0x0e, 0x5a, 0x0e]
    return elfOfOneUnit(
      abbreviations: [
        [0x2e, 0, 0x11, 0x01, 0x12, 0x06, 0x31, 0x13], [0x34, 0] + strings + [0x31, 0x13],
        [0x34, 0] + strings,
      ],
      children: { first in
        let noOffset = [UInt8](repeating: 0, count: 12)
        let function: [UInt8] = [2] + le64(0x10) + le32(0x10) + le32(first + 17)
        let second: [UInt8] = [3] + noOffset + le32(first + 34)
        return function + second + [4] + noOffset
      }, strings: [UInt8](repeating: 0xff, count: length) + [0])
  }

  /// An ELF library of a function and two entries, each the abstract origin of the one before, all of one abbreviation
  /// of `count` attributes that take no byte of an entry, and 2 of the abbreviation. `size` is the file's at the least,
  /// what fills it read by nothing.
  public static func elfOriginsOfManyAttributes(count: Int, size: Int = 0) -> [UInt8] {
    let flags = [[UInt8]](repeating: [0x3f, 0x19], count: count).joined()
    return elfOfOneUnit(
      abbreviations: [[0x2e, 0, 0x11, 0x01, 0x12, 0x06, 0x31, 0x13] + flags],
      children: { first in
        var entries: [UInt8] = []
        for origin in [first + 17, first + 34, first + 34] {
          entries += [2] + le64(0x10) + le32(0x10) + le32(origin)
        }
        return entries
      }, padding: max(0, size - flags.count))
  }

  /// An ELF library of a function and as many calls inlined into it at one address as there are `lengths`, theirs in
  /// bytes. `size` is the file's at the least, what fills it read by nothing.
  public static func elfOverlappingInlinedCalls(lengths: [Int], size: Int = 0) -> [UInt8] {
    var calls: [UInt8] = []
    for length in lengths {
      calls += [3] + le64(0x1000) + le32(length)
    }
    let place: [UInt8] = [0x11, 0x01, 0x12, 0x06]
    return elfOfOneUnit(
      abbreviations: [[0x2e, 1] + place, [0x1d, 0] + place],
      children: { _ in [2] + le64(0x1000) + le32(0x4000_0000) + calls + [0] },
      padding: max(0, size - calls.count))
  }

  /// An ELF library of a function and `calls` calls inlined into it, of 2 bytes each, which all name one chain of
  /// abstract origins `hops` entries long, the last of which has the name. They lie outside the function, so nothing of
  /// one is held once it is read.
  public static func elfInlinedCallsOfAChain(calls: Int, hops: Int) -> [UInt8] {
    // the call's range list is at 0 for all of them, an implicit constant of the abbreviation
    let call: [UInt8] = [0x1d, 0, 0x55, 0x21, 0, 0x31, 0x11]
    return elfOfOneUnit(
      abbreviations: [
        [0x34, 0, 0x31, 0x11], [0x34, 0, 0x03, 0x08], [0x2e, 1, 0x11, 0x01, 0x12, 0x06], call,
      ],
      children: { first in
        var entries: [UInt8] = []
        for hop in 1..<hops {
          entries += [2, UInt8(first + 2 * hop)]
        }
        entries += [3, UInt8(ascii: "f"), 0, 4] + le64(0x1000) + le32(0x10)
        entries += [[UInt8]](repeating: [5, UInt8(first)], count: calls).joined()
        return entries + [0]
      }, ranges: le64(0x10) + le64(0x20) + le64(0) + le64(0))
  }

  /// An ELF library with a symbol and a function at 0x1000, 0x10 bytes long, into which one call is inlined at 0x1004: the
  /// function's name, the call's and that of their file's directory have `length` bytes each.
  public static func elfInlinedCallOfLongNames(length: Int) -> [UInt8] {
    func name(_ letter: Unicode.Scalar) -> [UInt8] {
      [UInt8](repeating: UInt8(ascii: letter), count: length) + [0]
    }
    // the root's name of the line program; low_pc, high_pc, a name, and the call's file and line
    let place: [UInt8] = [0x11, 0x01, 0x12, 0x06, 0x03, 0x08]
    let function: [UInt8] = [2] + le64(0x1000) + le32(0x10) + name("f")
    let call: [UInt8] = [3] + le64(0x1004) + le32(4) + name("g") + [1, 7]
    return elfOfOneUnit(
      rootAttributes: (specs: [0x10, 0x17], values: le32(0)),
      abbreviations: [[0x2e, 1] + place, [0x1d, 0] + place + [0x58, 0x0b, 0x59, 0x0b]],
      children: { _ in function + call + [0] },
      line: lineProgram(directory: [UInt8(ascii: "/")] + name("d"), rows: 0x10),
      symbols: [(name: "next", address: 0x2000)])
  }

  /// An ELF library of a function named `name` into which `calls` calls are inlined one after another, each of 4 bytes and
  /// with a line row of its function's before it.
  public static func elfInlinedCalls(_ calls: Int, into name: String) -> [UInt8] {
    let place: [UInt8] = [0x11, 0x01, 0x12, 0x06]
    let function: [UInt8] =
      [2] + le64(0x1000) + le32(8 * calls) + Array(name.utf8) + [0]
    let inlined = (0..<calls).flatMap { (call: Int) -> [UInt8] in
      [3] + le64(0x1000 + 8 * call + 4) + le32(4)
    }
    return elfOfOneUnit(
      rootAttributes: (specs: [0x10, 0x17], values: le32(0)),
      abbreviations: [[0x2e, 1] + place + [0x03, 0x08], [0x1d, 0] + place],
      children: { _ in function + inlined + [0] },
      line: lineProgram(directory: Array("/src".utf8) + [0], rows: 8 * calls))
  }

  /// An ELF library of `count` functions of 4 bytes each, from 0x1000 on, which have a symbol and line rows and which its
  /// debug info does not describe, as it does none of an assembly file's.
  public static func elfFunctionsOfSymbolsAlone(
    count: Int, named name: (Int) -> String = { "f\($0)" }
  ) -> [UInt8] {
    elfOfOneUnit(
      rootAttributes: (specs: [0x10, 0x17], values: le32(0)), abbreviations: [],
      children: { _ in [] },
      line: lineProgram(directory: Array("/src".utf8) + [0], rows: 4 * count),
      symbols: (0..<count).map { (name: name($0), address: 0x1000 + 4 * $0) })
  }

  /// A DWARF 4 line program of `files`, each its name with a NUL, its directory's number, its time and its length, with a
  /// row of the first for each of `rows` bytes from 0x1000 on. Directory 1 is `directory`, which ends with a NUL.
  private static func lineProgram(
    directory: [UInt8], files: [UInt8] = Array("a.c".utf8) + [0, 1, 0, 0], rows: Int
  ) -> [UInt8] {
    // version 4: minimum instruction length 1, maximum operations 1, default_is_stmt, line base -5, line range 14,
    // opcode base 13 and its 12 lengths, one include directory, the files
    let header: [UInt8] =
      [1, 1, 1, 0xfb, 14, 13] + [0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1] + directory + [0]
      + files + [0]
    // DW_LNE_set_address, a special opcode a row, which goes on one byte before it, then DW_LNE_end_sequence
    let program: [UInt8] =
      rows == 0
      ? [] : [0, 9, 2] + le64(0xfff) + [UInt8](repeating: 0x20, count: rows) + [0, 1, 1]
    let body = le16(4) + le32(header.count) + header + program
    return le32(body.count) + body
  }

  /// An ELF library of one DWARF 4 unit: its root, of abbreviation 1, at address 0x10 and with `rootAttributes`, then
  /// `children`, which are given the offset of the first of them. Each of `abbreviations`, from 2 on, is its tag, whether
  /// it has children and its attributes.
  private static func elfOfOneUnit(
    rootAttributes: (specs: [UInt8], values: [UInt8]) = ([], []), abbreviations: [[UInt8]],
    children: (Int) -> [UInt8], strings: [UInt8] = [], ranges: [UInt8] = [], line: [UInt8] = [],
    symbols: [(name: String, address: Int)] = [], padding: Int = 0
  ) -> [UInt8] {
    var abbrev: [UInt8] = [1, 0x11, 1, 0x11, 0x01] + rootAttributes.specs + [0, 0]
    for (i, abbreviation) in abbreviations.enumerated() {
      abbrev += [UInt8(i + 2)] + abbreviation + [0, 0]
    }
    abbrev += [0]
    let header = le16(4) + le32(0) + [8]
    let root = [1] + le64(0x10) + rootAttributes.values
    let body = header + root + children(4 + header.count + root.count) + [0]
    let info = le32(body.count) + body
    var data = info
    var sections = [ElfSection(name: ".text", type: 1, flags: 0x6, offset: 0, size: 16)]
    sections.append(ElfSection(name: ".debug_info", type: 1, offset: 0, size: info.count))
    for (name, bytes) in [
      (".debug_abbrev", abbrev), (".debug_str", strings), (".debug_ranges", ranges),
      (".debug_line", line),
    ] where !bytes.isEmpty {
      sections.append(ElfSection(name: name, type: 1, offset: data.count, size: bytes.count))
      data += bytes
    }
    if !symbols.isEmpty {
      var table = [UInt8](repeating: 0, count: 24)
      var names = StringSection()
      for symbol in symbols {
        table +=
          le32(names.offset(of: symbol.name)) + [0x12, 0] + le16(1) + le64(symbol.address) + le64(4)
      }
      sections += [
        ElfSection(
          name: ".symtab", type: 2, offset: data.count, size: table.count,
          link: UInt32(sections.count + 2), info: 1),
        ElfSection(
          name: ".strtab", type: 3, offset: data.count + table.count, size: names.bytes.count),
      ]
      data += table + names.bytes
    }
    return elf(sections, data: data + [UInt8](repeating: 0, count: padding))
  }

  /// An R8 mapping (`# pg_map_id: mapID`) whose class `a` has `count` methods all obfuscated to `a`, with no line.
  public static func mappingOfOneName(count: Int, mapID: String) -> [UInt8] {
    var text = "# pg_map_id: \(mapID)\ncom.example.Main -> a:\n"
    for i in 0..<count {
      text += "    void m\(i)() -> a\n"
    }
    return Array(text.utf8)
  }

  /// An R8 mapping (`# pg_map_id: mapID`) of one class `a` with a name of `length` bytes, whose method `a` stands at line 1
  /// for 1,024 calls inlined into one another: a frame of it becomes as many, each with the class's name and a file's made
  /// of it.
  public static func mappingOfLongName(length: Int, mapID: String) -> [UInt8] {
    Array("# pg_map_id: \(mapID)\n".utf8) + [UInt8](repeating: UInt8(ascii: "A"), count: length)
      + Array(" -> a:\n".utf8)
      + Array(String(repeating: "    1:1:void m():1:1 -> a\n", count: 1_024).utf8)
  }

  /// An R8 mapping (`# pg_map_id: mapID`) of one class `a` with a name of `length` bytes and `methods` methods, each of
  /// which is told apart by its class's name.
  public static func mappingOfLongNameAndMethods(length: Int, methods: Int, mapID: String)
    -> [UInt8]
  {
    var text = "# pg_map_id: \(mapID)\n" + String(repeating: "A", count: length) + " -> a:\n"
    for i in 0..<methods {
      text += " v m\(i)() -> a\n"
    }
    return Array(text.utf8)
  }

  /// An R8 mapping (`# pg_map_id: mapID`) of one class with one method and `lines` lines of white space after it.
  public static func mappingOfBlankLines(lines: Int, mapID: String) -> [UInt8] {
    Array("# pg_map_id: \(mapID)\nA -> a:\n    void m() -> a\n".utf8)
      + Array(String(repeating: " \n", count: lines).utf8)
  }

  /// An R8 mapping (`# pg_map_id: mapID`) of one class and `count` headers after it, of the 3 bytes and a newline that a
  /// decoder of JSON is made for: from some 250,000 on it takes more steps than a mapping of its size may.
  public static func mappingOfEmptyHeaders(count: Int, mapID: String) -> [UInt8] {
    Array("# pg_map_id: \(mapID)\nA -> a:\n".utf8)
      + Array(String(repeating: "#{}\n", count: count).utf8)
  }

  /// A number at which Foundation's JSONDecoder ends the process, with no error to catch, where an integer of 64 bits
  /// goes: 138 characters, whose Double is 2^53.
  public static let numberThatEndsADecoder =
    "0." + String(repeating: "0", count: 115) + "9007199254740993e131"

  /// An R8 mapping (`# pg_map_id: mapID`) of one method whose header gives an outline's position this number for its line.
  public static func mappingOfAnOutlinesLine(_ line: String, mapID: String) -> [UInt8] {
    Array(
      ("# pg_map_id: \(mapID)\nA -> a:\n    1:1:void m():7:7 -> a\n"
        + "# {\"id\":\"com.android.tools.r8.outlineCallsite\",\"positions\":{\"1\":\(line)}}\n")
        .utf8)
  }

  /// A MetricKit payload of one crash, whose attributed thread is `frames` frames, each the one before's only subFrame, with
  /// these numbers as the payload spells them. JSONDecoder reads one of 253 frames, 512 levels of JSON, and none deeper.
  public static func metricKitPayload(
    frames: Int, offset: String = "1", exceptionType: String = "1", signal: String = "11"
  ) -> String {
    let frame = #"{"binaryName":"App","offsetIntoBinaryTextSegment":\#(offset)"#
    return
      #"{"crashDiagnostics":[{"diagnosticMetaData":{"exceptionType":\#(exceptionType),"signal":\#(signal)},"#
      + #""callStackTree":{"callStacks":[{"threadAttributed":true,"callStackRootFrames":["#
      + String(repeating: frame + #","subFrames":["#, count: frames - 1) + frame + "}"
      + String(repeating: "]}", count: frames - 1) + "]}]}}]}"
  }

  /// An R8 mapping (`# pg_map_id: mapID`) of `classes` classes with `members` members each.
  public static func largeMapping(classes: Int, members: Int, mapID: String) -> [UInt8] {
    var text = "# pg_map_id: \(mapID)\n"
    for c in 0..<classes {
      text += "com.example.VeryLongOuterClassNameForTheTest\(c)$Inner -> c\(c):\n"
      for m in 0..<members {
        text +=
          "    \(m + 1):\(m + 1):void method\(m)(int,java.lang.String):\(m + 5):\(m + 5) -> a\n"
      }
    }
    return Array(text.utf8)
  }

  /// printStackTrace's text of an exception and `causes` causes, each one frame of class `a` in the mapping `mapID`.
  public static func stackOfCauses(_ causes: Int, mapID: String) -> String {
    let frame = "\tat a.a(r8-map-id-\(mapID):1)\n"
    var text = "java.lang.Error: x\n" + frame
    for i in 0..<causes {
      text += "Caused by: java.lang.Error: c\(i)\n" + frame
    }
    return text
  }

  /// A tombstone whose crashing thread has `frames` frames and whose process has `mappings` mappings with a build id,
  /// none of them the frames'.
  public static func tombstone(frames: Int, mappings: Int) -> [UInt8] {
    var thread = Protobuf.varint(1, 7)
    for i in 0..<frames {
      thread += Protobuf.message(
        4,
        Protobuf.varint(1, UInt64(i)) + Protobuf.message(6, Array("libx.so".utf8))
          + Protobuf.message(8, Array("aa".utf8)))
    }
    var mapped: [UInt8] = []
    for i in 0..<mappings {
      mapped += Protobuf.message(
        17, Protobuf.message(8, Array("b\(i)".utf8)) + Protobuf.varint(9, 0x1000))
    }
    return Protobuf.varint(6, 7) + Protobuf.message(10, Protobuf.message(2, Array("SIGSEGV".utf8)))
      + Protobuf.message(16, Protobuf.varint(1, 7) + Protobuf.message(2, thread)) + mapped
  }
}

/// A section of an ELF file `elf(_:data:)` writes; `offset` counts from the start of its data.
public struct ElfSection: Sendable {
  var name: String
  var type: UInt32
  var flags: UInt64 = 0
  var offset: Int
  var size: Int
  var link: UInt32 = 0
  var info: UInt32 = 0
}

/// A 64-bit little-endian arm64 ELF file (a library, or an object for `type` 1): its header, `data`, a GNU build-id
/// note, the section name table, then the section headers.
private func elf(_ sections: [ElfSection], data: [UInt8], type: UInt16 = 3) -> [UInt8] {
  let note =
    le32(4) + le32(20) + le32(3) + Array("GNU".utf8) + [0]
    + [UInt8](repeating: 0xeb, count: 20)
  let all =
    sections + [
      ElfSection(
        name: ".note.gnu.build-id", type: 7, flags: 2, offset: data.count, size: note.count),
      ElfSection(name: ".shstrtab", type: 3, offset: 0, size: 0),
    ]
  var names: [UInt8] = [0]
  var nameOffsets: [Int] = []
  for section in all {
    nameOffsets.append(names.count)
    names += Array(section.name.utf8) + [0]
  }
  let namesOffset = 64 + data.count + note.count
  let sectionsOffset = (namesOffset + names.count + 7) & ~7
  let total = all.count + 1
  let extended = total >= 0xff00
  let namesIndex = all.count
  var headers = sectionHeader(
    name: 0, type: 0, offset: 0, size: extended ? total : 0,
    link: extended ? UInt32(namesIndex) : 0)
  headers.reserveCapacity(64 * total)
  for (i, section) in all.enumerated() {
    let isNames = i == all.count - 1
    headers += sectionHeader(
      name: nameOffsets[i], type: section.type, flags: section.flags,
      offset: isNames ? namesOffset : 64 + section.offset,
      size: isNames ? names.count : section.size,
      link: section.link, info: section.info)
  }
  return elfHeader(
    type: type, sectionsOffset: sectionsOffset, sectionCount: extended ? 0 : total,
    namesIndex: extended ? 0xffff : namesIndex)
    + data + note + names + [UInt8](repeating: 0, count: sectionsOffset - namesOffset - names.count)
    + headers
}

private func elfHeader(type: UInt16 = 3, sectionsOffset: Int, sectionCount: Int, namesIndex: Int)
  -> [UInt8]
{
  [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1] + [UInt8](repeating: 0, count: 9) + le16(Int(type))
    + le16(183) + le32(1) + le64(0) + le64(0) + le64(sectionsOffset) + le32(0) + le16(64) + le16(0)
    + le16(0) + le16(64) + le16(sectionCount) + le16(namesIndex)
}

private func sectionHeader(
  name: Int, type: UInt32, flags: UInt64 = 0, offset: Int, size: Int, link: UInt32 = 0,
  info: UInt32 = 0
) -> [UInt8] {
  le32(name) + le32(Int(type)) + le64(Int(flags)) + le64(0) + le64(offset) + le64(size)
    + le32(Int(link)) + le32(Int(info)) + le64(1) + le64(type == 2 || type == 4 ? 24 : 0)
}

private func name16(_ name: String) -> [UInt8] {
  Array(name.utf8) + [UInt8](repeating: 0, count: 16 - name.utf8.count)
}

private func le16(_ value: Int) -> [UInt8] { littleEndian(UInt16(truncatingIfNeeded: value)) }
private func le32(_ value: Int) -> [UInt8] { littleEndian(UInt32(truncatingIfNeeded: value)) }
private func le64(_ value: Int) -> [UInt8] { littleEndian(UInt64(truncatingIfNeeded: value)) }

private func littleEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
  withUnsafeBytes(of: value.littleEndian) { unsafe Array($0) }
}

/// zlib's stream of `count` zeros, deflated a chunk at a time so the zeros are never held at once.
private func compressedZeros(_ count: Int) -> [UInt8] {
  var stream = unsafe z_stream()
  guard
    unsafe deflateInit_(
      &stream, Z_BEST_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
      == Z_OK
  else { fatalError("zlib's deflate did not start") }
  defer { unsafe deflateEnd(&stream) }
  var zeros = [UInt8](repeating: 0, count: 1 << 20)
  var chunk = [UInt8](repeating: 0, count: 1 << 16)
  var out: [UInt8] = []
  var left = count
  var status = Z_OK
  while status != Z_STREAM_END {
    let take = min(left, zeros.count)
    left -= take
    zeros.withUnsafeMutableBufferPointer { source in
      unsafe stream.next_in = source.baseAddress
      unsafe stream.avail_in = UInt32(take)
      repeat {
        chunk.withUnsafeMutableBufferPointer { target in
          unsafe stream.next_out = target.baseAddress
          unsafe stream.avail_out = UInt32(target.count)
          status = unsafe deflate(&stream, left == 0 ? Z_FINISH : Z_NO_FLUSH)
        }
        unsafe out += chunk[..<(chunk.count - Int(stream.avail_out))]
      } while unsafe stream.avail_out == 0
    }
    guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
      fatalError("zlib's deflate ended with \(status)")
    }
  }
  return out
}

/// Protobuf's wire format (protobuf.dev/programming-guides/encoding), as a crafted tombstone is written: written
/// here apart from the Tombstone target's own writer, so a test's bytes do not come from the code it tests.
public enum Protobuf {
  /// A protobuf varint field: its tag, then its value.
  public static func varint(_ field: UInt64, _ value: UInt64) -> [UInt8] {
    encodeVarint(field << 3) + encodeVarint(value)
  }

  /// A protobuf length-delimited field (a string, bytes or a message): its tag, its length, then its body.
  public static func message(_ field: UInt64, _ body: [UInt8]) -> [UInt8] {
    encodeVarint(field << 3 | 2) + encodeVarint(UInt64(body.count)) + body
  }

  /// A protobuf varint's bytes, 7 bits each, low first.
  public static func encodeVarint(_ value: UInt64) -> [UInt8] {
    var value = value
    var bytes: [UInt8] = []
    while value >= 0x80 {
      bytes.append(UInt8(value & 0x7f) | 0x80)
      value >>= 7
    }
    return bytes + [UInt8(value)]
  }
}
