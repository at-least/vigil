// Copyright 2009 and 2015 The Go Authors. All rights reserved. BSD-3-Clause (THIRD_PARTY_NOTICES.md).
// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; MIT (THIRD_PARTY_NOTICES.md).

import Budget
import MarkRuns

struct AddressRange: Hashable {
  var begin: UInt64
  var end: UInt64
}

struct LineTable {
  struct Row {
    var address: UInt64
    var file: String?
    var line: UInt64
    /// Nil for a sequence's last row, which no next row ends.
    var size: UInt64?
  }

  struct Sequence {
    let start: UInt64
    let end: UInt64
    let rows: [Row]

    /// The row covering `range.begin`, then every row starting before `range.end`.
    func rows(in range: AddressRange) -> ArraySlice<Row> {
      var from = rows.partitioningIndex { $0.address >= range.begin }
      if from == rows.count || rows[from].address != range.begin, from > 0 {
        from -= 1
      }
      let rest = rows[from...]
      return rest[..<rest.partitioningIndex { $0.address >= range.end }]
    }
  }

  /// What a unit's line program is read with: units that share a program and these read the same table.
  struct Key: Hashable {
    let offset: UInt64
    /// Of any length: a look for the table reads its bytes, for each of which the read of the unit's root drew a step.
    let compDir: TextByItsBytes
    let addressSize: Int
  }

  let sequences: [Sequence]
  /// The greatest end of the sequences up to each, by start: a range's sequence is found without a scan of those before.
  private let endsSoFar: [UInt64]
  /// Each file's path as a row and a frame show it: the line program's, cleaned, with a "<compiler-generated>" name undone.
  private let files: [String?]

  /// Nil for a unit with no line program.
  static func key(root: Entry, unit: Unit) -> Key? {
    root.sectionOffset(.stmtList).map {
      Key(
        offset: $0, compDir: TextByItsBytes(root.string(.compDir) ?? ""),
        addressSize: unit.addressSize)
    }
  }

  init?(_ dwarf: DWARF, key: Key, isRelocatable: Bool, budget: inout WorkBudget)
    throws(ParseError)
  {
    guard let section = dwarf.sections.line else {
      return nil
    }
    guard key.offset <= section.count else {
      throw ParseError("AttrStmtList value out of range")
    }
    var r = dwarf.cursor(over: section, name: "decoding dwarf section line", from: Int(key.offset))
    let header = try LineTableHeader.read(
      &r, dwarf: dwarf, compDir: key.compDir.text, unitAddressSize: key.addressSize, budget: &budget
    )
    let program = dwarf.cursor(
      over: section, name: "decoding dwarf section line", from: header.programStart,
      to: header.programEnd)
    let (entries, files) = try lineEntries(of: program, header: header, budget: &budget)
    var paths: [String?] = []
    for file in files {
      try budget.draw(steps: 1 + (file?.utf8.count ?? 0))
      try budget.draw(bytes: inArray(String?.self))
      guard let file else {
        paths.append(nil)
        continue
      }
      let path = try cleanPath(try lineFilePath(file, budget: &budget), budget: &budget)
      paths.append(path.isEmpty ? nil : path)
    }
    sequences = try sequencesOfRows(
      entries, files: paths, isRelocatable: isRelocatable, budget: &budget)
    budget.letGo(entries.count * inArray(LineEntry.self))
    var endsSoFar: [UInt64] = []
    for sequence in sequences {
      try budget.draw()
      try budget.draw(bytes: inArray(UInt64.self))
      endsSoFar.append(max(endsSoFar.last ?? 0, sequence.end))
    }
    self.endsSoFar = endsSoFar
    self.files = paths
  }

  /// What was drawn for the rows alone.
  var heldByRows: Int {
    // bounded: a turn a sequence, each drawn as it was made
    sequences.reduce(0) { $0 + $1.rows.count } * inArray(Row.self)
  }

  /// The rows of the first sequence by start that ends after `range.begin`, if it starts before `range.end`.
  func rows(in range: AddressRange) -> ArraySlice<Row> {
    let i = endsSoFar.partitioningIndex { $0 > range.begin }
    guard i < sequences.count, sequences[i].start < range.end else {
      return []
    }
    return sequences[i].rows(in: range)
  }

  func file(_ index: Int64) -> String? {
    guard index >= 0, index < files.count else {
      return nil
    }
    return files[Int(index)]
  }
}

private struct LineEntry {
  var address: UInt64 = 0
  var opIndex = 0
  /// An index into the table's files, nil where the row's file number named none when the row was written.
  var file: Int?
  var line = 1
  var endsSequence = false
}

private func sequencesOfRows(
  _ entries: [LineEntry], files: [String?], isRelocatable: Bool, budget: inout WorkBudget
) throws(ParseError) -> [LineTable.Sequence] {
  var rows: [LineTable.Row] = []
  var previousAddress: UInt64 = 0
  var sequences: [LineTable.Sequence] = []
  for entry in entries {
    try budget.draw()
    let address = entry.address
    // rustc once wrote a sequence over all of a WASM program from 0; an object file's code starts there
    if address == 0 && !isRelocatable {
      continue
    }
    if let last = rows.last, address >= last.address {
      rows[rows.count - 1].size = address - last.address
    }
    if entry.endsSequence {
      if let first = rows.first {
        let end = address < previousAddress ? previousAddress &+ 1 : address
        try budget.draw(bytes: inArray(LineTable.Sequence.self) + bytesPerObject)
        sequences.append(LineTable.Sequence(start: first.address, end: end, rows: rows))
        rows = []
      }
      previousAddress = 0
    } else if address >= previousAddress {
      // a row whose address goes back within a sequence is dropped
      let file = entry.file.flatMap { files[$0] }
      let line = UInt64(max(entry.line, 0))
      if let last = rows.last, last.address == address {
        rows[rows.count - 1].file = file
        rows[rows.count - 1].line = line
      } else {
        try budget.draw(bytes: inArray(LineTable.Row.self))
        rows.append(LineTable.Row(address: address, file: file, line: line))
      }
      previousAddress = address
    }
  }
  if let first = rows.first {
    try budget.draw(bytes: inArray(LineTable.Sequence.self) + bytesPerObject)
    sequences.append(
      LineTable.Sequence(start: first.address, end: previousAddress &+ 1, rows: rows))
  }
  let sorting = sequences.count * 2 * inSort((offset: Int, element: LineTable.Sequence).self)
  try budget.draw(bytes: sorting)
  try budget.draw(steps: comparisons(sorting: sequences.count))
  // stable: equal starts keep their order
  let sorted = sequences.enumerated().sorted {
    ($0.element.start, $0.offset) < ($1.element.start, $1.offset)
  }.map(\.element)
  budget.letGo(sorting)
  return sorted
}

/// Undoes the join for a name like "<compiler-generated>" (Swift, directory "/"); the line program does not keep the
/// name apart, so a name holding "/" before such a last component is cut too.
private func lineFilePath(_ path: String, budget: inout WorkBudget) throws(ParseError) -> String {
  guard path.utf8.last == UInt8(ascii: ">"),
    let slash = path.utf8.lastIndex(of: UInt8(ascii: "/"))
  else {
    return path
  }
  let last = path[path.utf8.index(after: slash)...]
  guard last.utf8.first == UInt8(ascii: "<") else {
    return path
  }
  try budget.draw(bytes: inString(last.utf8.count))
  return String(last)
}

extension RandomAccessCollection {
  /// `predicate` is false and then true along the collection.
  func partitioningIndex(where predicate: (Element) -> Bool) -> Index {
    var low = startIndex
    var count = self.count
    // bounded: halves the count, at most 64 turns
    while count > 0 {
      let half = count / 2
      let mid = index(low, offsetBy: half)
      if predicate(self[mid]) {
        count = half
      } else {
        low = index(after: mid)
        count -= half + 1
      }
    }
    return low
  }
}

private struct LineTableHeader {
  let addressSize: Int
  let offsetWidth: OffsetWidth
  let minimumInstructionLength: Int
  let maximumOperationsPerInstruction: Int
  let lineBase: Int
  let lineRange: Int
  let opcodeBase: Int
  let opcodeLengths: [Int]
  /// DWARF 2 to 4: the include directories, the compilation directory first; DW_LNE_define_file names one.
  let directories: [LineTableDirectory]
  /// File numbering starts at 1 before DWARF 5, at 0 from it.
  let files: [String?]
  let programStart: Int
  let programEnd: Int

  static func read(
    _ r: inout ByteCursor, dwarf: DWARF, compDir: String, unitAddressSize: Int,
    budget: inout WorkBudget
  ) throws(ParseError) -> LineTableHeader {
    let headerOffset = r.offset
    let (length, width) = try DWARF.readUnitLength(&r)
    let end = r.offset + length
    let at = "decoding dwarf section line at offset 0x\(String(headerOffset, radix: 16))"
    guard end <= r.end else {
      throw ParseError("\(at): line table end \(end) exceeds section size \(r.end)")
    }
    let version = try r.readUInt16()
    guard (2...5).contains(version) else {
      throw ParseError("\(at): unknown line table version \(version)")
    }
    var addressSize = unitAddressSize
    if version >= 5 {
      addressSize = Int(try r.readUInt8())
      // the segment selector's size
      try r.skip(1)
    }
    let headerLength = try r.readOffset(width)
    guard r.offset <= end, headerLength <= UInt64(end - r.offset) else {
      throw ParseError(
        "\(at): malformed line table: a header of \(headerLength) bytes at \(r.offset) exceeds end offset \(end)"
      )
    }
    let programStart = r.offset + Int(headerLength)
    let minimumInstructionLength = Int(try r.readUInt8())
    let maximumOperationsPerInstruction = version >= 4 ? Int(try r.readUInt8()) : 1
    // default_is_stmt
    try r.skip(1)
    let lineBase = Int(Int8(bitPattern: try r.readUInt8()))
    let lineRange = Int(try r.readUInt8())
    guard maximumOperationsPerInstruction != 0 else {
      throw r.error("invalid maximum operations per instruction: 0")
    }
    guard lineRange != 0 else {
      throw r.error("invalid line range: 0")
    }
    let opcodeBase = Int(try r.readUInt8())
    var opcodeLengths = Array(repeating: 0, count: opcodeBase)
    // bounded: at most 255 opcodes
    for i in opcodeLengths.indices.dropFirst() {
      opcodeLengths[i] = Int(try r.readUInt8())
    }
    // bounded: at most 255 opcodes
    for (i, length) in opcodeLengths.enumerated() {
      if let want = StandardOpcode(rawValue: i)?.operandCount, want != length {
        throw r.error("opcode \(i) expected to have length \(want), but has length \(length)")
      }
    }
    let directories: [LineTableDirectory]
    let files: [String?]
    if version < 5 {
      directories = try readIncludeDirectories(&r, compDir: compDir, budget: &budget)
      var names: [String?] = [nil]
      while let file = try readFileEntry(&r, directories: directories, budget: &budget) {
        try budget.draw()
        try budget.draw(bytes: inArray(String?.self))
        names.append(file)
      }
      files = names
    } else {
      let directoryFormat = try readEntryFormat(&r)
      let list = try readEntries(
        &r, format: directoryFormat, width: width, dwarf: dwarf, directories: [], budget: &budget)
      // DWARF 5: directory 0 is the compilation directory as written, relative or not, and the others are relative
      // to it
      var read: [LineTableDirectory] = []
      for path in list {
        try budget.draw()
        try budget.draw(bytes: inArray(LineTableDirectory.self))
        read.append(try LineTableDirectory(path ?? "", under: read.first, budget: &budget))
      }
      directories = read
      let fileFormat = try readEntryFormat(&r)
      files = try readEntries(
        &r, format: fileFormat, width: width, dwarf: dwarf, directories: directories,
        budget: &budget)
    }
    return LineTableHeader(
      addressSize: addressSize, offsetWidth: width,
      minimumInstructionLength: minimumInstructionLength,
      maximumOperationsPerInstruction: maximumOperationsPerInstruction, lineBase: lineBase,
      lineRange: lineRange, opcodeBase: opcodeBase, opcodeLengths: opcodeLengths,
      directories: directories, files: files, programStart: programStart, programEnd: end)
  }

  private static func readIncludeDirectories(
    _ r: inout ByteCursor, compDir: String, budget: inout WorkBudget
  ) throws(ParseError) -> [LineTableDirectory] {
    let compilation = try LineTableDirectory(compDir, under: nil, budget: &budget)
    var directories = [compilation]
    while true {
      try budget.draw()
      let directory = try r.readCString(budget: &budget)
      if directory.isEmpty {
        return directories
      }
      try budget.draw(bytes: inArray(LineTableDirectory.self))
      directories.append(
        try LineTableDirectory(directory, under: compilation, budget: &budget))
    }
  }

  /// Nil at the list's end, an empty name.
  static func readFileEntry(
    _ r: inout ByteCursor, directories: [LineTableDirectory], budget: inout WorkBudget
  ) throws(ParseError) -> String? {
    var name = try r.readCString(budget: &budget)
    if name.isEmpty {
      return nil
    }
    let directoryIndex = try r.readULEB128()
    if !isAbsolute(name) {
      guard directoryIndex < directories.count else {
        throw r.error("directory index too large")
      }
      name = try directories[Int(directoryIndex)].joined(with: name, budget: &budget)
    }
    // the modification time and the length
    _ = try r.readULEB128()
    _ = try r.readULEB128()
    return name
  }

  private static func readEntryFormat(_ r: inout ByteCursor) throws(ParseError) -> [(
    contentType: UInt64, form: UInt64
  )] {
    var format: [(contentType: UInt64, form: UInt64)] = []
    // bounded: at most 255 fields
    for _ in 0..<(try r.readUInt8()) {
      format.append((try r.readULEB128(), try r.readULEB128()))
    }
    return format
  }

  /// A count no entry could fill is refused before anything is allocated for it.
  private static func readEntries(
    _ r: inout ByteCursor, format: [(contentType: UInt64, form: UInt64)], width: OffsetWidth,
    dwarf: DWARF, directories: [LineTableDirectory], budget: inout WorkBudget
  ) throws(ParseError) -> [String?] {
    let count = try r.readULEB128()
    guard count <= r.remaining || format.isEmpty && count <= 1 << 16 else {
      throw r.error("underflow")
    }
    var entries: [String?] = []
    try budget.draw(bytes: Int(count) * MemoryLayout<String?>.stride)
    entries.reserveCapacity(Int(count))
    for _ in 0..<count {
      try budget.draw(steps: 1 + format.count)
      entries.append(
        try readEntry(
          &r, format: format, width: width, dwarf: dwarf, directories: directories,
          budget: &budget))
    }
    return entries
  }

  /// Nil for an entry with no name, or with one in a form whose text is not read (`DW_FORM_strx1`): under its directory it
  /// would be that directory's path, and a folder is no source file. An unknown form reads no bytes.
  private static func readEntry(
    _ r: inout ByteCursor, format: [(contentType: UInt64, form: UInt64)], width: OffsetWidth,
    dwarf: DWARF, directories: [LineTableDirectory], budget: inout WorkBudget
  ) throws(ParseError) -> String? {
    var path = ""
    var directory: LineTableDirectory?
    // bounded: at most 255 fields, drawn by the caller
    for (contentType, formCode) in format {
      var text = ""
      var value: UInt64 = 0
      switch Form(rawValue: formCode) {
      case .string:
        text = try r.readCString(budget: &budget)
      case .strp, .lineStrp:
        let offset = try r.readOffset(width)
        let isStrp = formCode == Form.strp.rawValue
        var strings = dwarf.cursor(
          over: isStrp ? dwarf.sections.str : dwarf.sections.lineStr,
          name: isStrp ? "decoding dwarf section str" : "decoding dwarf section line_str")
        guard offset <= Int.max else {
          throw r.error("strp/line_strp offset out of range")
        }
        do throws(ParseError) {
          try strings.skip(Int(offset))
          text = try strings.readCString(budget: &budget)
        } catch {
          switch error {
          case .malformed(let reason): throw r.error(reason)
          case .tooMuchWork: throw error
          }
        }
      case .strpSup:
        _ = try r.readOffset(width)
      case .strx: _ = try r.readULEB128()
      case .strx1: try r.skip(1)
      case .strx2: try r.skip(2)
      case .strx3: try r.skip(3)
      case .strx4: try r.skip(4)
      case .data1: value = UInt64(try r.readUInt8())
      case .data2: value = UInt64(try r.readUInt16())
      case .data4: value = UInt64(try r.readUInt32())
      case .data8: value = try r.readUInt64()
      case .data16: try r.skip(16)
      case .block: try r.skip(Int(truncatingIfNeeded: try r.readULEB128()))
      case .udata: value = try r.readULEB128()
      default: break
      }
      switch LineContentType(rawValue: contentType) {
      case .path:
        path = text
      case .directoryIndex:
        guard value < directories.count else {
          throw r.error("directory index out of range")
        }
        directory = directories[Int(value)]
      case nil:
        break
      }
    }
    if path.isEmpty {
      return nil
    }
    if let directory, !isAbsolute(path) {
      path = try directory.joined(with: path, budget: &budget)
    }
    return path
  }
}

private enum StandardOpcode: Int {
  case copy = 1
  case advancePC = 2
  case advanceLine = 3
  case setFile = 4
  case setColumn = 5
  case negateStmt = 6
  case setBasicBlock = 7
  case constAddPC = 8
  case fixedAdvancePC = 9
  case setPrologueEnd = 10
  case setEpilogueBegin = 11
  case setISA = 12

  /// The LEB128 operands the header must declare; nil for DW_LNS_fixed_advance_pc, whose operand is no LEB128.
  var operandCount: Int? {
    switch self {
    case .advancePC, .advanceLine, .setFile, .setColumn, .setISA: 1
    case .copy, .negateStmt, .setBasicBlock, .constAddPC, .setPrologueEnd, .setEpilogueBegin: 0
    case .fixedAdvancePC: nil
    }
  }
}

private enum ExtendedOpcode: UInt8 {
  case endSequence = 1
  case setAddress = 2
  case defineFile = 3
  case setDiscriminator = 4
}

private enum LineContentType: UInt64 {
  case path = 1
  case directoryIndex = 2
}

/// The rows, each drawn, and the files with those DW_LNE_define_file adds.
private func lineEntries(of program: ByteCursor, header: LineTableHeader, budget: inout WorkBudget)
  throws(ParseError) -> ([LineEntry], [String?])
{
  var r = program
  var files = header.files
  var fileIndex = 1
  var state = LineEntry(file: files.count > 1 ? 1 : nil)
  var rows: [LineEntry] = []
  func addRow() throws(ParseError) {
    try budget.draw(bytes: inArray(LineEntry.self))
    rows.append(state)
  }
  func advance(_ operations: Int) {
    let opIndex = state.opIndex &+ operations
    state.address &+= UInt64(
      bitPattern: Int64(
        header.minimumInstructionLength &* (opIndex / header.maximumOperationsPerInstruction)))
    state.opIndex = opIndex % header.maximumOperationsPerInstruction
  }
  func selectFile(_ index: Int) {
    fileIndex = index
    state.file = index >= 0 && index < files.count ? index : nil
  }
  while r.remaining > 0 {
    try budget.draw()
    let opcode = Int(try r.readUInt8())
    if opcode >= header.opcodeBase {
      let adjusted = opcode - header.opcodeBase
      advance(adjusted / header.lineRange)
      state.line &+= header.lineBase + adjusted % header.lineRange
      try addRow()
      continue
    }
    if opcode == 0 {
      let length = UInt32(truncatingIfNeeded: try r.readULEB128())
      let start = UInt32(truncatingIfNeeded: r.offset)
      switch ExtendedOpcode(rawValue: try r.readUInt8()) {
      case .endSequence:
        state.endsSequence = true
        try addRow()
        state = LineEntry()
        selectFile(1)
      case .setAddress:
        state.address = try r.readAddress(size: header.addressSize)
      case .defineFile:
        guard
          let file = try LineTableHeader.readFileEntry(
            &r, directories: header.directories, budget: &budget)
        else {
          throw ParseError(
            "decoding dwarf section line at offset 0x\(String(start, radix: 16)): malformed DW_LNE_define_file operation"
          )
        }
        try budget.draw(bytes: inArray(String?.self))
        files.append(file)
        selectFile(fileIndex)
      case .setDiscriminator:
        _ = try r.readULEB128()
      case nil:
        break
      }
      try r.skip(Int(start &+ length &- UInt32(truncatingIfNeeded: r.offset)))
      continue
    }
    switch StandardOpcode(rawValue: opcode) {
    case .copy:
      try addRow()
    case .advancePC:
      advance(Int(truncatingIfNeeded: try r.readULEB128()))
    case .advanceLine:
      state.line &+= Int(truncatingIfNeeded: try r.readSLEB128())
    case .setFile:
      selectFile(Int(truncatingIfNeeded: try r.readULEB128()))
    case .setColumn, .setISA:
      _ = try r.readULEB128()
    case .negateStmt, .setBasicBlock, .setPrologueEnd, .setEpilogueBegin:
      break
    case .constAddPC:
      advance((255 - header.opcodeBase) / header.lineRange)
    case .fixedAdvancePC:
      state.address &+= UInt64(try r.readUInt16())
    case nil:
      // bounded: at most 255 operands
      for _ in 0..<header.opcodeLengths[opcode] {
        _ = try r.readULEB128()
      }
    }
  }
  return (rows, files)
}

/// A directory of a line table. Any number of files are joined to one, so its drive is found once: that may read all of it.
struct LineTableDirectory {
  private let path: String
  /// How many of the path's bytes its drive has.
  private let driveBytes: Int

  /// `path`, under `parent` where it is relative. Draws a step for each byte that is read.
  init(_ path: String, under parent: LineTableDirectory?, budget: inout WorkBudget)
    throws(ParseError)
  {
    var path = path
    if let parent, !isAbsolute(path) {
      path = try parent.joined(with: path, budget: &budget)
    }
    try budget.draw(steps: path.utf8.count)
    driveBytes = driveLength(of: path.utf8Span.span)
    // `//src` is `/src`: a file's path behind it would make it a host, and what follows the share
    if driveBytes == 0, path.utf8.starts(with: "//".utf8) {
      let relative = path.utf8.drop { $0 == UInt8(ascii: "/") }
      let count = 1 + relative.count
      try budget.draw(bytes: inString(count))
      var rooted = ""
      rooted.reserveCapacity(count)
      rooted += "/"
      rooted += path[relative.startIndex...]
      path = rooted
    }
    self.path = path
  }

  /// The relative `file` under it, cleaned by who keeps it. Draws the bytes of the joined path, which is made in place; where
  /// one of the two is empty the other is given as it is, and nothing is copied: `+` would copy it, empty as the other is.
  func joined(with file: String, budget: inout WorkBudget) throws(ParseError) -> String {
    if path.isEmpty {
      return file
    }
    if file.isEmpty {
      return path
    }
    let drive = file.utf8.prefix(driveLength(of: file.utf8Span.span))
    // a file of another drive has no use for the directory
    guard
      drive.isEmpty
        || path.utf8.prefix(driveBytes).elementsEqual(
          drive, by: { lowercased($0) == lowercased($1) })
    else {
      return file
    }
    let rest = file[drive.endIndex...]
    // `C:` alone is where that drive stands, which a separator would make its root
    let isDriveAlone = driveBytes == 2 && path.utf8.count == 2
    let endsWithSeparator = path.utf8.last.map(isPathSeparator) == true
    let separator = isDriveAlone || endsWithSeparator ? "" : "/"
    let count = path.utf8.count + separator.utf8.count + rest.utf8.count
    try budget.draw(bytes: inString(count))
    var joined = ""
    joined.reserveCapacity(count)
    joined += path
    joined += separator
    joined += rest
    return joined
  }
}
