import Budget
import CraftedInputs
import Testing

@testable import Retrace

/// A frame with no line, whose name 200,000 methods share.
@Test func aFrameWithoutALineBecomesAtMostItsBoundOfFrames() throws {
  let mapping = try parse(Crafted.mappingOfOneName(count: 200_000, mapID: "ab"))
  let got = try remapAll(
    [ObfuscatedFrame(className: "a", method: "a", line: nil)], thrown: nil, using: [mapping])
  guard case .known(let frames)? = got.first else {
    Issue.record("a.a is not known: \(got)")
    return
  }
  #expect(frames.count == maxFramesPerFrame)
}

/// The names a frame becomes are drawn before they are made: 1,024 frames of 100,000 bytes twice each.
@Test func aFrameWhoseNamesPassTheBudgetIsRefused() throws {
  let mapping = try parse(Crafted.mappingOfLongName(length: 100_000, mapID: "ab"))
  var budget = WorkBudget(bytes: 1 << 20, steps: 1 << 30)
  var remapper = try Remapper(thrown: nil, using: [mapping], budget: &budget)
  #expect(throws: TooMuchWork(resource: .bytes, limit: 1 << 20)) {
    try remapper.remap(ObfuscatedFrame(className: "a", method: "a", line: 1), budget: &budget)
  }
}

/// A frame with no line, whose name methods of two names share, becomes a frame of each before they are sorted and cut:
/// each is drawn.
@Test func theFramesSortedForAFrameWithoutALineAreDrawn() throws {
  let methods = String(repeating: " v b():1 -> a\n v c():1 -> a\n", count: 10_000)
  let mapping = try parse(Array("A -> a:\n\(methods)".utf8))
  var budget = WorkBudget(bytes: 1 << 20, steps: 1 << 30)
  var remapper = try Remapper(thrown: nil, using: [mapping], budget: &budget)
  #expect(throws: TooMuchWork(resource: .bytes, limit: 1 << 20)) {
    try remapper.remap(ObfuscatedFrame(className: "a", method: "a", line: nil), budget: &budget)
  }
}

/// The file guessed of a class is made once for the frames that share it, so what they cost beside their own names does
/// not grow with their number: each frame draws its names' bytes, and the file is made of the class's name once.
@Test func theFramesOfOneClassShareTheFileGuessedOfIt() throws {
  let length = 10_000
  let mapping = try parse(Crafted.mappingOfLongName(length: length, mapID: "ab"))
  var budget = WorkBudget(reading: 0)
  var remapper = try Remapper(thrown: nil, using: [mapping], budget: &budget)
  let before = budget.bytesSpent
  guard
    case .known(let frames) = try remapper.remap(
      ObfuscatedFrame(className: "a", method: "a", line: 1), budget: &budget)
  else {
    Issue.record("a.a is not known")
    return
  }
  #expect(frames.count == 1_024)
  let file = String(repeating: "A", count: length) + ".java"
  #expect(frames.allSatisfy { $0.file == file })
  let named = frames.count * (length + 1 + file.utf8.count + MemoryLayout<OriginalFrame>.stride)
  #expect(budget.bytesSpent - before == named + file.utf8.count)
}

/// A class's long name is drawn where it is read, as many steps with ten methods as with ten thousand. That no key holds
/// it, to be hashed again for each method, is the compiler's to hold: `MethodKey` is bitwise copyable.
@Test func aClasssNameIsDrawnOnceHoweverManyItsMethods() throws {
  func steps(length: Int, methods: Int) throws -> Int {
    let bytes = Crafted.mappingOfLongNameAndMethods(length: length, methods: methods, mapID: "ab")
    var budget = WorkBudget(reading: bytes.count)
    _ = try Mapping(parsing: bytes, budget: &budget)
    return budget.stepsSpent
  }
  let ofTen = try steps(length: 100_000, methods: 10) - steps(length: 10, methods: 10)
  let ofMany = try steps(length: 100_000, methods: 10_000) - steps(length: 10, methods: 10_000)
  #expect(ofTen == ofMany)
  #expect(ofMany < 3 * 100_000)
}

/// A line of white space is looked past to the end of all of it, and each look is drawn.
@Test func linesOfWhiteSpaceAreRefusedOncePastTheBudget() throws {
  let bytes = Crafted.mappingOfBlankLines(lines: 50_000, mapID: "ab")
  var budget = WorkBudget(bytes: 1 << 20, steps: 1 << 20)
  #expect(throws: TooMuchWork(resource: .steps, limit: 1 << 20)) {
    _ = try Mapping(parsing: bytes, budget: &budget)
  }
}

/// A mapping as R8 writes one spends a small part of its budget for each of its bytes, so one of any size is read.
@Test func aMappingAsR8WritesOneSpendsUnderHalfOfWhatEachOfItsBytesMay() throws {
  let bytes = Crafted.largeMapping(classes: 50, members: 400, mapID: "ab")
  var budget = WorkBudget(reading: bytes.count)
  _ = try Mapping(parsing: bytes, budget: &budget)
  #expect(budget.bytesSpent < bytes.count * bytesPerByteRead / 2)
  #expect(budget.stepsSpent < bytes.count * stepsPerByteRead / 2)
}

/// A header's JSON is decoded only where there is room for what its decoder holds.
@Test func aHeaderIsDrawnForItsDecodingHoweverShortItIs() throws {
  let mapping = Crafted.mappingOfEmptyHeaders(count: 1_000, mapID: "ab")
  var budget = WorkBudget(reading: mapping.count)
  _ = try Mapping(parsing: mapping, budget: &budget)
  #expect(budget.stepsSpent >= 1_000 * stepsPerJSONDecoded)
}

@Test func aHeaderWhoseDecodingPassesTheBudgetIsRefused() throws {
  let numbers = String(repeating: "1,", count: 50_000) + "1"
  let bytes = Array("A -> a:\n# {\"id\":\"x\",\"y\":[\(numbers)]}\n".utf8)
  var budget = WorkBudget(bytes: 1 << 20, steps: 1 << 20)
  #expect(throws: TooMuchWork(resource: .bytes, limit: 1 << 20)) {
    _ = try Mapping(parsing: bytes, budget: &budget)
  }
}

/// The header's line is copied while it is looked at, and given back whether an id is found in it or not.
@Test func theLineOfAMapIDIsGivenBackOnceItIsRead() throws {
  let comment = "# " + String(repeating: "c", count: 10_000) + "\n"
  for end in ["# pg_map_id: 5cb7\n", "com.example.Main -> a:\n"] {
    var budget = WorkBudget(bytes: 11_000, steps: 1 << 20)
    let id = try MapID(mapping: Array((comment + comment + end).utf8), budget: &budget)
    #expect(id?.rawValue == (end.hasPrefix("#") ? "5cb7" : nil))
    #expect(budget.bytesSpent == (id?.rawValue.utf8.count ?? 0))
  }
}

/// A header with a line that is no whole number of 0 to UInt64.max is no header, as one is that does not read: Foundation's
/// decoder would end the process at the last of these, at each report that names the mapping. A line past Int.max up to
/// there is left out alone.
@Test func aHeadersNumberIsReadWholeOrTheHeaderIsNot() throws {
  func lines(_ number: String) throws -> [[Int: Int]] {
    let mapping = try parse(Crafted.mappingOfAnOutlinesLine(number, mapID: "ab"))
    return mapping.classes.values.flatMap { $0.members.values.joined().map(\.outlineCallsites) }
  }
  #expect(try lines("5") == [[1: 5]])
  #expect(try lines("1e2") == [[1: 100]])
  #expect(try lines("9223372036854775807") == [[1: .max]])
  #expect(try lines("9223372036854775808,\"2\":7") == [[2: 7]])
  #expect(try lines("18446744073709551615,\"2\":7") == [[2: 7]])
  for number in ["1.5", "-1", "18446744073709551616", Crafted.numberThatEndsADecoder] {
    #expect(try lines("\(number),\"2\":7") == [[:]], "\(number)")
  }
}
