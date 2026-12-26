import Budget
import CraftedInputs
import Domain
import Foundation
import Retrace
import Testing

@testable import Symbolicate

let testdata = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().appending(path: "testdata")

func read(_ path: String) throws -> [UInt8] {
  Array(try Data(contentsOf: testdata.appending(path: path)))
}

/// `identify` as the upload reads a body.
func identified(_ data: [UInt8]) throws(UploadRefusal) -> [DebugID] {
  try identify(data, sharing: maxBytes)
}

let mapID = "5cb7076925f9237da96d422c5ca8b86b05a41c0103bed12bbbb794f42b022cf5"

@Test func eachKindIsFoundByTheIDInside() throws {
  let mapping =
    Array("# compiler: R8\n# pg_map_id: \(mapID)\n".utf8) + (try read("symbolicate/mapping.txt"))
  #expect(try identified(mapping) == [DebugID(kind: .r8Mapping, id: mapID)])
  #expect(
    try identified(read("symbolicate/libcrasher.so")) == [
      DebugID(kind: .elf, id: "ebd996d6f8168c0919d9d8c41867b9bf28f72a65")
    ])
  #expect(
    try identified(read("ios/MXProbe.dwarf")) == [
      DebugID(kind: .machO, id: "3aa44474-dc71-3f3c-aded-94c8db9fbbbb")
    ])
  #expect(
    try identified(read("debuginfo/names.dSYM")).map(\.id) == [
      "11f321a8-6fcc-3320-9dc6-537298528d52", "7810f301-da4e-3100-8220-8b0b7c9a51d0",
    ])
}

@Test func aFileNothingInAnAppWouldNameIsRefused() throws {
  #expect(throws: UploadRefusal.noMapID) { try identified(read("symbolicate/mapping.txt")) }
  #expect(throws: UploadRefusal.noMapID) { try identified([]) }
  #expect(throws: UploadRefusal.noBuildID) { try identified(read("debuginfo/relocated-x86.o")) }
  #expect(
    throws: UploadRefusal.strippedMachO(uuid: "591ffc3f-d090-3dbd-84b3-6b0fd9dbbb11")
  ) { try identified(read("debuginfo/SwiftAppNoDebug")) }
  #expect {
    try identified(Array(try read("symbolicate/libcrasher.so").prefix(64)))
  } throws: { error in
    if case .malformed = error as? UploadRefusal { true } else { false }
  }
}

/// A universal header naming no slice answers for no id: storing it would answer 200 for a file that names nothing.
@Test func aUniversalFileOfNoSliceIsRefused() throws {
  #expect {
    try identified([0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x00])
  } throws: { error in
    if case .malformed = error as? UploadRefusal { true } else { false }
  }
}

@Test func aStrippedLibraryIsRefused() throws {
  var library = try read("symbolicate/libcrasher.so")
  let name = Array(".debug_info".utf8)
  let at = try #require(
    library.indices.first { library[$0...].starts(with: name) },
    "libcrasher.so names no .debug_info")
  library[at + 1] = UInt8(ascii: "x")
  #expect(throws: UploadRefusal.strippedELF(buildID: "ebd996d6f8168c0919d9d8c41867b9bf28f72a65")) {
    try identified(library)
  }
}

@Test func anUploadIsReadWithinWhatItsBodyLeaves() throws {
  for file in ["symbolicate/libcrasher.so", "ios/MXProbe.dwarf"] {
    let bytes = try read(file)
    #expect(throws: UploadRefusal.tooLarge(bytes: bytes.count, sharing: bytes.count), "\(file)") {
      try identify(bytes, sharing: bytes.count)
    }
  }
}

@Test func anUploadTooLargeForTheServerIsToldApartFromACraftedOne() {
  let count = 400 << 20
  let left = TooMuchWork(resource: .bytes, limit: maxBytes - count)
  #expect(
    UploadRefusal(left, reading: count, sharing: maxBytes)
      == .tooLarge(bytes: count, sharing: maxBytes))
  // the bound its own size gives it, of either kind, is one that no build's file passes
  let small = 1 << 20
  let own = WorkBudget(reading: small)
  for spent in [
    TooMuchWork(resource: .bytes, limit: own.bytesLimit),
    TooMuchWork(resource: .steps, limit: own.stepsLimit),
  ] {
    #expect(UploadRefusal(spent, reading: small, sharing: maxBytes) == .tooMuchWork(spent))
  }
}

/// A file whose reading passes the budget that its size gives it is refused by `identify` itself.
@Test func aFileThatCostsMoreToReadThanItsSizeIsRefused() throws {
  let library = Crafted.elfNotesOverOneRegion(count: 100, size: 1_200_000)
  let limit = WorkBudget(reading: library.count).bytesLimit
  #expect(throws: UploadRefusal.tooMuchWork(TooMuchWork(resource: .bytes, limit: limit))) {
    try identified(library)
  }
}

/// A mapping's id is drawn before it is made, as is all that an upload's reading makes: one that its body leaves no room
/// for is refused.
@Test func aMappingIsReadWithinWhatItsBodyLeaves() throws {
  let mapping = Array("# pg_map_id: \(mapID)\nA -> a:\n".utf8)
  let room = mapping.count + mapID.utf8.count
  #expect(try identify(mapping, sharing: room) == [DebugID(kind: .r8Mapping, id: mapID)])
  #expect(throws: UploadRefusal.tooLarge(bytes: mapping.count, sharing: room - 1)) {
    try identify(mapping, sharing: room - 1)
  }
}

/// A mapping that has its id, whose every line is looked at.
@Test func aBrokenMappingIsRefusedWithItsLine() throws {
  func refused(_ lines: String) throws -> BrokenLine? {
    do throws(UploadRefusal) {
      _ = try identified(Array("# pg_map_id: \(mapID)\n\(lines)".utf8))
      return nil
    } catch {
      guard case .brokenMapping(let line) = error else {
        throw error
      }
      return line
    }
  }
  let cut = try #require(try refused("A -> a:\n    void m() -> a\nB -> \n"))
  #expect((cut.number, cut.fault) == (4, .noClass))
  #expect(cut.start == "B -> ")
  let member = try #require(try refused("    void m() -> a\nA -> a:\n"))
  #expect((member.number, member.fault) == (2, .memberBeforeAnyClass))
  // what R8 may write one day, and what a report reads nothing of
  #expect(try refused("# a comment\n# {\"id\":\"later\"}\n\n#\nA -> a:\n#{\n") == nil)
}

/// The file is on the disk already, from before an upload was looked at, or its text was changed there: the report's frames
/// are unreadable, and the journal says the line.
@Test func aStoredMappingThatIsBrokenLeavesItsFramesUnreadable() throws {
  let file = DebugID(kind: .r8Mapping, id: mapID)
  var budget = WorkBudget(reading: 0)
  let read = try symbolicate(
    try readReport(
      .androidExit,
      body: exitBody(
        reason: 4, javaStackTrace: "java.lang.Error: x\n\tat a.a(r8-map-id-\(mapID):1)\n")),
    files: [file: Array("A -> a:\n    void m() -> a\nnot a line\n".utf8)], budget: &budget,
    sharing: WorkBudget(bytes: maxBytes, steps: maxSteps))
  #expect(
    read.resolved.exceptions.flatMap(\.frames).map(\.naming) == [.unreadable(file, why: .malformed)]
  )
  #expect(
    read.unreadableFiles.map(\.reason) == [
      "malformed symbol file: line 3 is not indented, and is no class: `original -> obfuscated:`: not a line"
    ])
}

/// The words of what is wrong, the longest of them too, take nothing of the bound of the line that the journal quotes.
@Test func aBrokenLineIsQuotedToItsOwnBoundWhateverTheWordsBeforeIt() throws {
  let file = DebugID(kind: .r8Mapping, id: mapID)
  func reason(_ line: String) throws -> String? {
    var budget = WorkBudget(reading: 0)
    return try symbolicate(
      try readReport(
        .androidExit,
        body: exitBody(
          reason: 4, javaStackTrace: "java.lang.Error: x\n\tat a.a(r8-map-id-\(mapID):1)\n")),
      files: [file: Array("A -> a:\n\(line)\n".utf8)], budget: &budget,
      sharing: WorkBudget(bytes: maxBytes, steps: maxSteps)
    ).unreadableFiles.first?.reason
  }
  let words =
    "malformed symbol file: line 2 is indented, and is neither a field nor a method of a class: "
    + "`type name -> obfuscated`, or `start:end:type name(arguments):start:end -> obfuscated`: "
  let whole = " " + String(repeating: "x", count: maxQuotedBytes - 1)
  #expect(try reason(whole) == words + whole)
  #expect(try reason(whole + "x") == words + whole.dropLast(3) + "…")
}

/// An upload's bytes are each drawn once as its id is looked for and once as its lines are looked at, so no mapping is
/// refused for the work, one of `symbolFileLimitBytes` neither (`theLargestMappingIsWithinTheStepsOfItsLook`).
@Test func aMappingsLookTakesAtMostTwoStepsForEachByte() throws {
  let header = "# pg_map_id: \(mapID)\n"
  for lines in [
    String(repeating: "\n", count: 10_000), String(repeating: "#\r\n", count: 10_000),
    String(repeating: "A -> a:\n v m() -> a\n", count: 10_000),
  ] {
    let mapping = Array((lines.first == "#" ? lines + header : header + lines).utf8)
    var budget = WorkBudget(bytes: 64, steps: 2 * mapping.count)
    _ = try MapID(mapping: mapping, budget: &budget)
    #expect(budget.stepsSpent > 0)
    try look(atMapping: mapping, budget: &budget)
  }
}
