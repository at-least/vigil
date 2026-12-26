import Budget
import CraftedInputs
import DebugInfo
import Domain
import Foundation
import Reports
import Retrace
import Testing
import VigilHarness

@testable import Symbolicate

let craftedID = String(repeating: "ab", count: 32)
/// What the worker gives a report's symbol files.
let allThereIs = WorkBudget(bytes: maxBytes, steps: maxSteps)

/// A stack's frames each name 1,024 calls inlined into one another.
@Test func anExceptionsFramesAreRetracedUpToItsBound() throws {
  let stack =
    "java.lang.Error: x\n"
    + String(repeating: "\tat a.a(r8-map-id-\(craftedID):1)\n", count: maxFramesPerException)
  let report = try readReport(.androidExit, body: exitBody(reason: 4, javaStackTrace: stack))
  let mapping = Crafted.mappingOfLongName(length: 10, mapID: craftedID)
  let resolved = try resolve(report, files: [DebugID(kind: .r8Mapping, id: craftedID): mapping])
  #expect(resolved.exceptions.map(\.frames.count) == [maxFramesPerException])
  #expect(resolved.framesLeftOut == maxFramesPerException - 1)
}

/// What a stack overflow brings: `maxFramesPerException` frames of one obfuscated name, each at the line that `line` gives it.
private func overflow(line: (Int) -> Int?) throws -> SentReport {
  let frames = (1...maxFramesPerException).map {
    "\tat a.a(r8-map-id-\(craftedID)\(line($0).map { ":\($0)" } ?? ""))\n"
  }
  return try readReport(
    .androidExit,
    body: exitBody(
      reason: 4, javaStackTrace: "java.lang.StackOverflowError: x\n" + frames.joined()))
}

/// Every method of a class may have the one obfuscated name, thousands of them: what is only worked with for a frame is
/// given back, and no frame of a stack overflow is past the budget.
@Test func aStackOverflowInANameOfManyMethodsIsNamedWhole() throws {
  let methods = (1...4_500).map {
    "    \($0):\($0):void onCheckoutStep\($0)(int):\($0):\($0) -> a\n"
  }
  let mapping = Array("# pg_map_id: \(craftedID)\nshop.Cart -> a:\n\(methods.joined())".utf8)
  // no two frames are at one line, so no answer is another's
  let report = try overflow { $0 }
  let resolved = try resolve(report, files: [craftedMapping: mapping])
  #expect(
    resolved.exceptions.map(\.frames) == [
      (1...maxFramesPerException).map {
        .java(
          JavaFrame(
            className: "shop.Cart", method: "onCheckoutStep\($0)", file: "Cart.java", line: $0,
            naming: .named(by: craftedMapping)))
      }
    ])
}

/// The frames of a stack overflow with no line are each one of all the methods of their name.
@Test func aStackOverflowWithNoLinesIsNamedWhole() throws {
  let methods = (0..<600).map { "    void onCheckoutStep\($0)(int) -> a\n" }
  let mapping = Array("# pg_map_id: \(craftedID)\nshop.Cart -> a:\n\(methods.joined())".utf8)
  let resolved = try resolve(try overflow { _ in nil }, files: [craftedMapping: mapping])
  let choice = JavaChoice(
    methods: [0, 1, 10, 100].map {
      JavaChoice.Method(
        className: "shop.Cart", method: "onCheckoutStep\($0)", file: "Cart.java", lines: [],
        linesLeftOut: 0)
    }, methodsLeftOut: 596, mayBeNone: false, naming: .named(by: craftedMapping))
  #expect(
    resolved.exceptions.map(\.frames) == [
      Array(repeating: .javaChoice(choice), count: maxFramesPerException)
    ])
}

/// 64 causes name one mapping, whose parse is nearly all the work: a parse of it for each would take 65 times the one
/// measured here, on a slow machine as on a fast one.
@Test func aMappingIsParsedOnceForAReport() throws {
  let stack = Crafted.stackOfCauses(64, mapID: craftedID)
  let report = try readReport(.androidExit, body: exitBody(reason: 4, javaStackTrace: stack))
  let mapping = Crafted.largeMapping(classes: 5, members: 4_000, mapID: craftedID)
  let oneParse = try processorTime {
    var budget = WorkBudget(reading: mapping.count)
    _ = try Mapping(parsing: mapping, budget: &budget)
  }
  let whole = try processorTime {
    let resolved = try resolve(report, files: [DebugID(kind: .r8Mapping, id: craftedID): mapping])
    #expect(resolved.exceptions.count == 65)
  }
  #expect(whole < oneParse * 10, "\(whole) for the report, \(oneParse) for one parse")
}

private let craftedLibrary = DebugID(kind: .elf, id: Crafted.elfBuildID)
private let craftedMapping = DebugID(kind: .r8Mapping, id: craftedID)

private func crash(at offsets: [Int]) throws -> SentReport {
  try readReport(
    .androidExit,
    body: exitBody(
      reason: 5, trace: Crafted.tombstone(at: offsets, buildID: Crafted.elfBuildID)))
}

private func javaCrash(frames: [String]) throws -> SentReport {
  try readReport(
    .androidExit,
    body: exitBody(
      reason: 4,
      javaStackTrace: "java.lang.Error: x\n"
        + frames.map { "\tat \($0)(r8-map-id-\(craftedID):1)\n" }.joined()))
}

/// A tombstone's thread may stand deeper than what is kept of it, as a Java stack may.
@Test func aTombstonesFramesPastTheMostThatAreKeptAreCounted() throws {
  let report = try readReport(
    .androidExit,
    body: exitBody(
      reason: 5, trace: Crafted.tombstone(frames: maxFramesPerException + 5, mappings: 0)))
  let resolved = try resolve(report, files: [:])
  #expect(resolved.exceptions.map(\.frames.count) == [maxFramesPerException])
  #expect(resolved.framesLeftOut == 5)
}

/// A file that does not parse is said once with its reason, however many frames name it.
@Test func anUnreadableFileIsSaidOnceWithItsReason() throws {
  var budget = WorkBudget(reading: 0)
  let read = try symbolicate(
    try crash(at: [0x10, 0x20]), files: [craftedLibrary: Array("no ELF".utf8)], budget: &budget,
    sharing: allThereIs)
  #expect(Namings(read.resolved).unreadable == 2)
  #expect(
    nativeFrames(read.resolved).allSatisfy {
      $0.naming == .unreadable(craftedLibrary, why: .malformed)
    })
  #expect(read.unreadableFiles.map(\.file) == [craftedLibrary])
  #expect(read.unreadableFiles.first?.reason.hasPrefix("malformed symbol file: ") == true)
}

/// A universal Mach-O file with no slice at all parses, and is not the file of the id it was found by.
@Test func aFileWithNoSliceOfItsIDIsToldFromAMalformedOne() throws {
  var budget = WorkBudget(reading: 0)
  let universal: [UInt8] = [0xca, 0xfe, 0xba, 0xbe] + [UInt8](repeating: 0, count: 12)
  let read = try symbolicate(
    try crash(at: [0x10]), files: [craftedLibrary: universal], budget: &budget, sharing: allThereIs)
  #expect(
    nativeFrames(read.resolved).map(\.naming) == [
      .unreadable(craftedLibrary, why: .noSliceOfItsID)
    ])
  #expect(read.unreadableFiles.map(\.reason) == ["no slice with the debug id"])
}

/// An ELF file quotes the name of a section it refuses, here one of a megabyte: the reason is cut, whole characters alone.
@Test func aReasonThatQuotesTheFileIsCutForTheJournal() throws {
  var budget = WorkBudget(reading: 0)
  let library = Crafted.elfLibraryOfALongRefusedSectionName(length: 1_000_000)
  let read = try symbolicate(
    try crash(at: [0x10]), files: [craftedLibrary: library], budget: &budget, sharing: allThereIs)
  let reason = try #require(read.unreadableFiles.first?.reason)
  #expect(reason.hasPrefix("malformed symbol file: "), "\(reason)")
  #expect(reason.hasSuffix("AAA…"), "\(reason)")
  #expect(reason.utf8.count == maxQuotedBytes)

  let wide = UnreadableFile(file: craftedLibrary, reason: String(repeating: "é", count: 101))
  #expect(wide.reason == String(repeating: "é", count: 98) + "…")
  let whole = String(repeating: "é", count: 100)
  #expect(UnreadableFile(file: craftedLibrary, reason: whole).reason == whole)
}

/// A mapping whose parse passes its budget is unreadable, with which of the two it passed and the limit.
@Test func aFilePastItsBudgetIsSaidWithTheBudgetItPassed() throws {
  let mapping = Crafted.mappingOfEmptyHeaders(count: 300_000, mapID: craftedID)
  let steps = WorkBudget(reading: mapping.count).stepsLimit
  var budget = WorkBudget(reading: 0)
  let read = try symbolicate(
    try javaCrash(frames: ["a.a"]), files: [craftedMapping: mapping], budget: &budget,
    sharing: allThereIs)
  #expect(Namings(read.resolved).unreadable == 1)
  #expect(
    read.unreadableFiles == [
      UnreadableFile(
        file: craftedMapping,
        reason:
          "past its budget: reading it takes more than \(steps) steps, more than an input of its size needs"
      )
    ])
}

/// Of a library with two names past their budget, one in two frames, the first is said, cut, with why and how many there
/// are; the library is read, and a name that is no mangled one is none of them.
@Test func theNamesOfAFileThatWereRefusedAreCountedAndTheFirstIsSaid() throws {
  let costly = Crafted.cxxNameOfSharedClosures(levels: 28)
  let library = Crafted.elfFunctions(
    named: ["main", costly, Crafted.cxxNameOfSharedClosures(levels: 27), "_Z4nextv"])
  var budget = WorkBudget(reading: 0)
  let read = try symbolicate(
    try crash(at: [0x10, 0x20, 0x30, 0x20, 0x40]), files: [craftedLibrary: library],
    budget: &budget, sharing: allThereIs)
  #expect(Namings(read.resolved).named == 5)
  #expect(read.unreadableFiles == [])
  let refused = try #require(read.refusedNames.first)
  #expect(read.refusedNames.count == 1)
  #expect(refused.file == craftedLibrary)
  #expect(refused.count == 2)
  #expect(refused.first == costly.prefix(maxQuotedBytes - 3) + "…")
  #expect(refused.why == "takes more work than a name's budget")
}

/// A name that begins as a C++ one's does.
private func refusedName(ofMarks marks: String) -> String { "_Z" + marks }

/// What a report of `frames` frames, all in the one function of `craftedLibrary`, which is named `name`, is read as.
private func reading(_ frames: Int, of name: String) throws -> SymbolicatedReport {
  let library = Crafted.elfFunctions(named: [name])
  var budget = WorkBudget(reading: library.count)
  return try symbolicate(
    try crash(at: [Int](repeating: 0x10, count: frames)), files: [craftedLibrary: library],
    budget: &budget, sharing: allThereIs)
}

/// One run of marks, of any length, is a name of 30 once it is read: its reading costs what its bytes do.
@Test func aLibrarysNameOfOneMarkRunIsReadInTheTimeOfItsBytes() throws {
  func time(_ length: Int) throws -> Duration {
    let name = refusedName(ofMarks: Crafted.oneMarkRun(length: length))
    return try processorTime {
      let read = try reading(1, of: name)
      #expect(read.refusedNames.isEmpty)
      #expect(
        nativeFrames(read.resolved).map(\.function) == [String(name.unicodeScalars.prefix(32))])
    }
  }
  let (short, long) = (try time(64 << 10), try time(256 << 10))
  #expect(long < short * 8, "\(short), then \(long) for four times the bytes")
}

/// Each frame looks whether its name was counted already, which costs what the name's bytes do, whatever they write: as much
/// for letters with 30 marks each as for letters alone, and four times as much for four times the bytes.
@Test func aRefusedNameIsLookedForInTheTimeOfItsBytes() throws {
  func time(_ marks: String) throws -> Duration {
    let name = refusedName(ofMarks: marks)
    return try processorTime {
      let read = try reading(50, of: name)
      #expect(read.refusedNames.map(\.count) == [1])
      #expect(read.refusedNames.map(\.why) == ["longer than 8192 bytes"])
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

/// Two names that Unicode takes for one are two of the file's.
@Test func namesOfOtherBytesAreCountedApart() throws {
  let rest = String(repeating: "a", count: 8_192)
  var budget = WorkBudget(reading: 0)
  let read = try symbolicate(
    try crash(at: [0x10, 0x20]),
    files: [craftedLibrary: Crafted.elfFunctions(named: ["_Z\u{e9}" + rest, "_Ze\u{301}" + rest])],
    budget: &budget, sharing: allThereIs)
  #expect(read.refusedNames.map(\.count) == [2])
}

/// A symbol's name is a String that tables and sets hash, so its run of combining marks is cut as it is read (MarkRuns).
@Test func aSymbolsRunOfCombiningMarksIsCut() throws {
  func named(_ marks: Int) -> String { "next" + String(repeating: "\u{301}", count: marks) }
  var budget = WorkBudget(reading: 0)
  let read = try symbolicate(
    try crash(at: [0x10]), files: [craftedLibrary: Crafted.elfFunctions(named: [named(31)])],
    budget: &budget, sharing: allThereIs)
  let functions = read.resolved.exceptions.flatMap(\.frames).map { frame -> String? in
    if case .native(let native) = frame { native.function } else { nil }
  }
  #expect(functions == [named(30)])
}

/// A C++ name prints a char array's literals, each a number in the mangled name, as the bytes of a string, and a vendor's
/// operator right after its operand; a Swift name prints an identifier right after another, and the same again for each
/// substitution: their marks stand in a row in the demangled name alone.
@Test func aRunOfCombiningMarksMadeByDemanglingIsCut() throws {
  func marks(_ count: Int) -> String { String(repeating: "\u{301}", count: count) }
  func source(_ name: String) -> String { "\(name.utf8.count)\(name)" }
  let bytes = "x\(marks(31))".utf8.map { "Lc\($0)E" }.joined()
  let names = [
    "_Z1fIXtlA63_c\(bytes)EEEvv",
    "_Z1fIXv2\(source("o\(marks(20))"))L_Z\(source("a\(marks(20))"))EL_Z\(source("b"))EEEvv",
    "_Z1fIXv2\(source(marks(20)))L_Z\(source("a\(marks(20))"))EL_Z\(source("b"))EEEvv",
    "$s\(source(marks(30)))\(source(String(repeating: "\u{316}", count: 30)))A33a33B",
  ]
  var budget = WorkBudget(reading: 0)
  let read = try symbolicate(
    try crash(at: [0x10, 0x20, 0x30, 0x40]),
    files: [craftedLibrary: Crafted.elfFunctions(named: names)],
    budget: &budget, sharing: allThereIs)
  #expect(
    nativeFrames(read.resolved).map(\.function) == [
      "f<\"x\(marks(30))\">()", "f<a\(marks(20))o\(marks(20))b>()",
      "f<a\(marks(30))b>()", marks(30),
    ])
}

/// Each of a library's functions has a name past its budget: the frames whose names the report's lookups still held are
/// given raw, the next leaves the file unreadable, and the report is answered whole.
@Test func aLibraryWhoseLookupsPassTheReportsBudgetIsUnreadableFromThere() throws {
  let costly = Crafted.cxxNameOfSharedClosures(levels: 28)
  let library = Crafted.elfFunctions(named: [String](repeating: costly, count: 5))
  let ofTwoNames = 5 * WorkBudget.ofAName.stepsLimit / 2
  var budget = WorkBudget(bytes: 1 << 20, steps: ofTwoNames)
  let read = try symbolicate(
    try crash(at: [0x10, 0x20, 0x30, 0x40, 0x50]), files: [craftedLibrary: library],
    budget: &budget, sharing: allThereIs)
  let frames = nativeFrames(read.resolved)
  #expect(frames.prefix(2).allSatisfy { $0.function == costly })
  #expect(
    frames.map(\.naming) == [.named(by: craftedLibrary), .named(by: craftedLibrary)]
      + [Naming](repeating: .unreadable(craftedLibrary, why: .pastItsBudget), count: 3))
  #expect(
    read.unreadableFiles == [
      UnreadableFile(
        file: craftedLibrary,
        reason:
          "past its budget: looking up the report's frames takes more than \(ofTwoNames) steps, more than a report of its size needs"
      )
    ])
}

/// A mapping whose one method becomes more than the report's lookups may hold is unreadable from the frame that asked, and
/// what was named before stays.
@Test func aMappingWhoseLookupsPassTheReportsBudgetIsUnreadableFromThere() throws {
  let mapping =
    Crafted.mappingOfLongName(length: 100_000, mapID: craftedID)
    + Array("com.example.Cart -> b:\n    void load() -> c\n".utf8)
  var budget = WorkBudget(bytes: 1 << 20, steps: 1 << 20)
  let read = try symbolicate(
    try javaCrash(frames: ["b.c", "a.a", "b.c"]), files: [craftedMapping: mapping], budget: &budget,
    sharing: allThereIs)
  let frames = read.resolved.exceptions.flatMap(\.frames)
  #expect(
    frames.map(\.naming) == [
      .named(by: craftedMapping), .unreadable(craftedMapping, why: .pastItsBudget),
      .unreadable(craftedMapping, why: .pastItsBudget),
    ])
  #expect(
    read.unreadableFiles.map(\.reason) == [
      "past its budget: looking up the report's frames takes more than \(1 << 20) bytes, more than the lookups of any report may hold"
    ])
}

/// A report whose size gives it more than `baseBytes` has no more than that for its lookups, as serve holds them beside the
/// files that a report may name: here a frame becomes 1,024, whose names together are some 100 MB.
@Test func aReportsLookupsHoldNoMoreThanAnyReportsMay() throws {
  let mapping = Crafted.mappingOfLongName(length: 100_000, mapID: craftedID)
  var budget = WorkBudget(bytes: 4 * baseBytes, steps: maxSteps)
  let read = try symbolicate(
    try javaCrash(frames: ["a.a"]), files: [craftedMapping: mapping], budget: &budget,
    sharing: allThereIs)
  #expect(
    read.resolved.exceptions.flatMap(\.frames).map(\.naming) == [
      .unreadable(craftedMapping, why: .pastItsBudget)
    ])
  #expect(
    read.unreadableFiles.map(\.reason) == [
      "past its budget: looking up the report's frames takes more than \(baseBytes) bytes, more than the lookups of any report may hold"
    ])
}

/// The files of one report share the steps of one file as large as all of them, so a report naming many small files, each
/// built to spend a small file's budget, takes no longer than one.
@Test func aReportsSymbolFilesShareTheStepsOfTheirParsing() throws {
  let ids = (0..<6).map { String(repeating: "\($0)", count: 64) }
  let report = try readReport(
    .androidExit,
    body: exitBody(
      reason: 4,
      javaStackTrace: "java.lang.Error: x\n"
        + ids.map { "\tat a.a(r8-map-id-\($0):1)\n" }.joined()))
  // each takes some 6 million steps of the 28 million that a file as large as all of them may
  let files = Dictionary(
    uniqueKeysWithValues: ids.map {
      (DebugID(kind: .r8Mapping, id: $0), Crafted.mappingOfEmptyHeaders(count: 60_000, mapID: $0))
    })
  var budget = WorkBudget(reading: 0)
  let read = try symbolicate(report, files: files, budget: &budget, sharing: allThereIs)
  #expect(read.unreadableFiles.map(\.file.id) == Array(ids.suffix(2)))
  let count = files.values.reduce(0) { $0 + $1.count }
  let reason = try #require(read.unreadableFiles.first?.reason)
  let said =
    "past its budget: reading this file's \(count / 6) bytes passes the \(WorkBudget(reading: count).stepsLimit) "
    + "steps a report's symbol files share, of which the others took "
  #expect(reason.hasPrefix(said))
  // the four before it, of some 4 million steps each
  let others = try #require(Int(reason.dropFirst(said.count)))
  #expect(others > 15_000_000)
}

/// A report whose two frames each lie in a library of their own, `craftedLibrary` and then `another`.
private let another = DebugID(kind: .elf, id: String(repeating: "0a", count: 20))
private func crashInTwoLibraries() throws -> SentReport {
  var report = try crash(at: [0x10, 0x10])
  guard case .native(var second) = report.exceptions[0].frames[1] else {
    throw Unresolved.notAnExitRecord
  }
  second.debugID = another
  report.exceptions[0].frames[1] = .native(second)
  return report
}

/// The parse of a library of 20,000 functions holds some 12 MB at its most, and the table it leaves 5 MB: two of a
/// report's share what the two tables take and one parse, and not two parses.
@Test func aParsedFileLeavesTheOthersAllButWhatItsTableHolds() throws {
  let library = Crafted.elfFunctions(named: (0..<20_000).map { "a_function_\(100_000 + $0)" })
  let report = try crashInTwoLibraries()
  func read(allowing parsing: Int) throws -> SymbolicatedReport {
    var budget = WorkBudget(reading: 0)
    return try symbolicate(
      report, files: [craftedLibrary: library, another: library], budget: &budget,
      sharing: WorkBudget(bytes: 2 * library.count + parsing, steps: maxSteps))
  }
  let neither = try read(allowing: 6 << 20).unreadableFiles
  #expect(neither.map(\.file) == [craftedLibrary, another])
  let both = try read(allowing: 18 << 20)
  #expect(both.unreadableFiles == [])
  #expect(Namings(both.resolved).named == 2)
}

/// A file that ran out of the report's bytes holds none of them, so the next is read.
@Test func aRefusedFileLeavesTheOthersItsBytes() throws {
  let dense = Crafted.elfSharedLineProgram(units: 1, rows: 1_000_000)
  let library = Crafted.elfFunctions(named: ["first"])
  var budget = WorkBudget(reading: 0)
  let read = try symbolicate(
    try crashInTwoLibraries(), files: [craftedLibrary: dense, another: library], budget: &budget,
    sharing: WorkBudget(bytes: dense.count + library.count + 8 << 20, steps: maxSteps))
  #expect(read.unreadableFiles.map(\.file) == [craftedLibrary])
  #expect(nativeFrames(read.resolved).map(\.function) == [nil, "first"])
}

/// The files of one report share the steps the server gives a report's, however few a file of their size takes.
@Test func aReportsSymbolFilesAreReadWhileTheStepsTheyShareLast() throws {
  let library = Crafted.elfFunctions(named: (0..<20_000).map { "a_function_\(100_000 + $0)" })
  var one = WorkBudget(reading: library.count)
  _ = try SymbolTable(reading: library, debugID: craftedLibrary.id, budget: &one)
  func read(sharing steps: Int) throws -> SymbolicatedReport {
    var budget = WorkBudget(reading: 0)
    return try symbolicate(
      try crashInTwoLibraries(), files: [craftedLibrary: library, another: library],
      budget: &budget,
      sharing: WorkBudget(bytes: maxBytes, steps: steps))
  }
  let both = try read(sharing: 2 * one.stepsSpent)
  #expect(both.unreadableFiles == [])
  #expect(Namings(both.resolved).named == 2)
  let less = 2 * one.stepsSpent - 1
  #expect(
    try read(sharing: less).unreadableFiles == [
      UnreadableFile(
        file: another,
        reason:
          "past its budget: reading this file's \(library.count) bytes passes the \(less) steps a report's symbol files share, of which the others took \(one.stepsSpent)"
      )
    ])
}

/// A release build of this package's tests, 107,520,032 bytes of debug sections and symbols, was measured to take
/// 441,460,991 steps: a report whose files are three such builds has room for the three together.
@Test func threeLargeReleaseBuildsAreWithinTheStepsAReportsFilesShare() {
  let steps = 3 * 441_460_991
  #expect(steps <= WorkBudget(reading: 3 * 107_520_032).stepsLimit)
}

/// A file as large as `maxSteps` is met by takes what any file may, and is not said to take more than its size needs.
@Test func aFileThatTakesAllTheStepsThereAreIsSaidToHavePassedThose() throws {
  let mapping = Crafted.mappingOfEmptyHeaders(count: 300_000, mapID: craftedID)
  let own = WorkBudget(reading: mapping.count).stepsLimit
  func reason(sharing steps: Int) throws -> [String] {
    var budget = WorkBudget(reading: 0)
    return try symbolicate(
      try javaCrash(frames: ["a.a"]), files: [craftedMapping: mapping], budget: &budget,
      sharing: WorkBudget(bytes: maxBytes, steps: steps)
    ).unreadableFiles.map(\.reason)
  }
  #expect(
    try reason(sharing: own) == [
      "past its budget: reading this file's \(mapping.count) bytes passes the \(own) steps a report's symbol files share, of which the others took 0"
    ])
  #expect(
    try reason(sharing: own + 1) == [
      "past its budget: reading it takes more than \(own) steps, more than an input of its size needs"
    ])
}

/// A file that would pass what a report's files share by itself is told from two that pass it together by how much of it
/// the others are said to hold.
@Test func whatTheOtherFilesHoldIsSaidOfAFileThatPassesWhatAllShare() throws {
  let library = Crafted.elfFunctions(named: (0..<20_000).map { "a_function_\(100_000 + $0)" })
  let small = Crafted.elfFunctions(named: ["first"])
  func reasons(beside other: [UInt8], sharing: Int) throws -> [String] {
    var budget = WorkBudget(reading: 0)
    return try symbolicate(
      try crashInTwoLibraries(), files: [craftedLibrary: library, another: other], budget: &budget,
      sharing: WorkBudget(bytes: sharing, steps: maxSteps)
    ).unreadableFiles.map(\.reason)
  }
  func reason(othersHold others: Int, of sharing: Int) -> String {
    "past its budget: this file's \(library.count) bytes and what is made of them pass the \(sharing) bytes "
      + "a report's symbol files share, of which the others hold \(others)"
  }
  let little = library.count + small.count + 6 << 20
  #expect(
    try reasons(beside: small, sharing: little) == [reason(othersHold: small.count, of: little)])
  let much = 2 * library.count + 6 << 20
  #expect(
    try reasons(beside: library, sharing: much)
      == [String](repeating: reason(othersHold: library.count, of: much), count: 2))
}

/// The files the acceptance tests upload and send, which take nothing of the server's package but what a user has.
@Test func theCraftedFixturesAreWhatTheCodeMakes() throws {
  let name = Crafted.cxxNameOfSharedClosures(levels: 28)
  let made = [
    "shared-closures.so": Crafted.elfFunctions(named: [name, "_Z4nextv"]),
    "shared-closures-tombstone.pb": Crafted.tombstone(
      at: [0x10, 0x20], buildID: Crafted.elfBuildID),
  ]
  for (file, bytes) in made {
    let held = testdata.appending(path: "crafted/\(file)")
    guard (try? Data(contentsOf: held)) != Data(bytes) else {
      continue
    }
    Issue.record(
      """
      \(held.path) is not what CraftedInputs makes. Where the change to CraftedInputs is meant, write it anew:
      echo \(Data(bytes).base64EncodedString()) | base64 -d > \(held.path)
      """)
  }
}
