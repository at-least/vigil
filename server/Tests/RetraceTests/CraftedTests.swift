import Budget
import CraftedInputs
import Testing

@testable import Retrace

/// A name that 100,000 methods share: a frame of it is one call, with a few of them written out and the number of the rest.
@Test(arguments: [nil, 5]) func aFrameOfManyMethodsIsOneCall(line: Int?) throws {
  let mapping = try parse(Crafted.mappingOfOneName(count: 100_000, mapID: "ab"))
  let got = try remapAll(
    [ObfuscatedFrame(className: "a", method: "a", line: line)], thrown: nil, by: mapping)
  let methods = ["m0", "m1", "m10", "m100"].map {
    OriginalCall.Method(
      className: "com.example.Main", name: $0, file: "Main.java", lines: line.map { [$0] } ?? [])
  }
  #expect(
    got == [.calls([OriginalCall(methods: methods, methodsLeftOut: 99_996)], leftOut: 0)])
}

/// An entry may stand for any number of lines: they are counted, and no list of them is made.
@Test func aFrameAtOneOfManyLinesSaysTheirNumber() throws {
  func lines(_ entries: String) throws -> OriginalCall.Method? {
    let mapping = try parse(Array("A -> a:\n\(entries)".utf8))
    let frame = ObfuscatedFrame(className: "a", method: "a", line: 5)
    guard case .calls(let calls, _)? = try remapAll([frame], thrown: nil, by: mapping).first else {
      return nil
    }
    let call = try #require(calls.first)
    try #require(calls.count == 1)
    try #require(call.methods.count == 1)
    return call.methods.first
  }
  let all = try lines("    void m():1:\(Int.max) -> a\n")
  #expect(all?.lines == [1, 2, 3, 4])
  #expect(all?.linesLeftOut == Int.max - 4)
  // those of two methods of a name overlap, and one is within the other's
  let together = try lines(
    "    void m():10:20 -> a\n    void m(int):15:30 -> a\n    void m(long):12 -> a\n")
  #expect(together?.lines == [10, 11, 12, 13])
  #expect(together?.linesLeftOut == 17)
}

/// The names a frame becomes are drawn before they are made: 1,024 calls of 100,000 bytes twice each.
@Test func aFrameWhoseNamesPassTheBudgetIsRefused() throws {
  let mapping = try parse(Crafted.mappingOfLongName(length: 100_000, mapID: "ab"))
  var budget = WorkBudget(bytes: 1 << 20, steps: 1 << 30)
  var remapper = try Remapper(thrown: nil, budget: &budget)
  #expect(throws: TooMuchWork(resource: .bytes, limit: 1 << 20)) {
    try remapper.remap(
      ObfuscatedFrame(className: "a", method: "a", line: 1), by: mapping, named: anID(),
      budget: &budget)
  }
}

/// The answers that are kept for a stack's frames to come go with the remapper: what stays drawn is what the calls hold,
/// which is nothing of a frame that is left out.
@Test func whatARemapperKeepsIsGivenBackWithIt() throws {
  let mapping = try parse(read("cases/synthesized/mapping.txt"))
  func spent(_ method: String, times: Int) throws -> (before: Int, after: Int) {
    var budget = WorkBudget(reading: 0)
    var remapper = try Remapper(thrown: nil, budget: &budget)
    for line in 1...times {
      _ = try remapper.remap(
        ObfuscatedFrame(className: "a", method: method, line: line), by: mapping, named: anID(),
        budget: &budget)
    }
    let before = budget.bytesSpent
    remapper.letGo(budget: &budget)
    return (before, budget.bytesSpent)
  }
  let leftOut = try spent("c", times: 100)
  #expect(leftOut.before > 0)
  #expect(leftOut.after == 0)
  let named = try spent("a", times: 3)
  #expect(named.after > 0)
  #expect(named.after < named.before)
}

/// The methods that a frame may be are gathered and sorted before they are cut to a few: each is drawn.
@Test func theMethodsThatAFrameIsOneOfAreDrawn() throws {
  let mapping = try parse(Crafted.mappingOfOneName(count: 20_000, mapID: "ab"))
  var budget = WorkBudget(bytes: 1 << 20, steps: 1 << 30)
  var remapper = try Remapper(thrown: nil, budget: &budget)
  #expect(throws: TooMuchWork(resource: .bytes, limit: 1 << 20)) {
    try remapper.remap(
      ObfuscatedFrame(className: "a", method: "a", line: nil), by: mapping, named: anID(),
      budget: &budget)
  }
}

/// The file guessed of a class is made once for the calls that share it, so what they cost beside their own names does
/// not grow with their number.
@Test func theCallsOfOneClassShareTheFileGuessedOfIt() throws {
  func spent(length: Int) throws -> Int {
    let mapping = try parse(Crafted.mappingOfLongName(length: length, mapID: "ab"))
    var budget = WorkBudget(reading: 0)
    var remapper = try Remapper(thrown: nil, budget: &budget)
    guard
      case .calls(let calls, _) = try remapper.remap(
        ObfuscatedFrame(className: "a", method: "a", line: 1), by: mapping, named: anID(),
        budget: &budget)
    else {
      Issue.record("a.a is not known")
      return 0
    }
    #expect(calls.count == 1_024)
    let file = String(repeating: "A", count: length) + ".java"
    #expect(calls.allSatisfy { $0.methods.map(\.file) == [file] })
    return budget.bytesSpent
  }
  // of a byte more in the class's name, each call holds its name's and its file's, and the file is made once
  #expect(try spent(length: 10_001) - spent(length: 10_000) == 1_024 * 2 + 1)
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

/// A mapping as R8 writes one spends a small part of its budget for each of its bytes, so one of any size is read.
@Test func aMappingAsR8WritesOneSpendsUnderHalfOfWhatEachOfItsBytesMay() throws {
  let bytes = Crafted.largeMapping(classes: 50, members: 400, mapID: "ab")
  var budget = WorkBudget(reading: bytes.count)
  _ = try Mapping(parsing: bytes, budget: &budget)
  #expect(budget.bytesSpent < bytes.count * bytesPerByteRead / 2)
  #expect(budget.stepsSpent < bytes.count * stepsPerByteRead / 2)
}

@Test func aHeaderIsDrawnForItsDecodingHoweverShortItIs() throws {
  let mapping = Crafted.mappingOfEmptyHeaders(count: 1_000, mapID: "ab")
  var budget = WorkBudget(reading: mapping.count)
  _ = try Mapping(parsing: mapping, budget: &budget)
  #expect(budget.stepsSpent >= 1_000 * stepsPerJSONDecoded)
}

/// A header's JSON is decoded only where there is room for what its decoder holds.
@Test func aHeaderWhoseDecodingPassesTheBudgetIsRefused() throws {
  let numbers = String(repeating: "1,", count: 50_000) + "1"
  let bytes = Array("A -> a:\n# {\"id\":\"x\",\"y\":[\(numbers)]}\n".utf8)
  var budget = WorkBudget(bytes: 1 << 20, steps: 1 << 20)
  #expect(throws: MappingError.tooMuchWork(TooMuchWork(resource: .bytes, limit: 1 << 20))) {
    _ = try Mapping(parsing: bytes, budget: &budget)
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
  #expect(try lines("0") == [[1: 0]])
  #expect(try lines("1e2") == [[1: 100]])
  #expect(try lines("9223372036854775807") == [[1: .max]])
  #expect(try lines("9223372036854775808,\"2\":7") == [[2: 7]])
  #expect(try lines("18446744073709551615,\"2\":7") == [[2: 7]])
  for number in ["1.5", "-1", "18446744073709551616", Crafted.numberThatEndsADecoder] {
    #expect(try lines("\(number),\"2\":7") == [[:]], "\(number)")
  }
}
