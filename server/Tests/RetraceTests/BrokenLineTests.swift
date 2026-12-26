import Budget
import CraftedInputs
import Foundation
import Testing

@testable import Retrace

/// What the upload's look and a report's reading say of one mapping, where they differ.
private struct Disagreement: Error {
  let look: BrokenLine?
  let read: BrokenLine?
}

/// The line that `bytes` are refused for, by the upload's look and by a report's reading, which agree.
private func brokenLine(_ bytes: [UInt8]) throws -> BrokenLine? {
  func broken(_ read: (inout WorkBudget) throws(MappingError) -> Void) throws -> BrokenLine? {
    var budget = WorkBudget(reading: bytes.count)
    do throws(MappingError) {
      try read(&budget)
      return nil
    } catch {
      guard case .broken(let line) = error else {
        throw error
      }
      return line
    }
  }
  let looked = try broken { (budget) throws(MappingError) in
    try look(atMapping: bytes, budget: &budget)
  }
  let read = try broken { (budget) throws(MappingError) in
    _ = try Mapping(parsing: bytes, budget: &budget)
  }
  guard looked == read else {
    throw Disagreement(look: looked, read: read)
  }
  return looked
}

/// Each of testdata's mappings, by its path there.
private func mappings() throws -> [String] {
  let all = testdata.deletingLastPathComponent()
  let paths = try #require(FileManager.default.enumerator(atPath: all.path)).compactMap {
    $0 as? String
  }
  return paths.filter {
    $0.hasSuffix("/mapping.txt")
      || $0.hasPrefix("retrace/two-mappings/")
  }.sorted()
}

@Test func whatTheUploadsLookTakesAReportReads() throws {
  let paths = try mappings()
  #expect(paths.count > 80)
  let all = testdata.deletingLastPathComponent()
  for path in paths {
    let bytes = Array(try Data(contentsOf: all.appending(path: path)))
    #expect(try brokenLine(bytes) == nil, "\(path)")
    // cut in the midst of each of its first lines, where the two must agree too
    for cut in stride(from: 0, to: min(bytes.count, 2_000), by: 7) {
      _ = try brokenLine(Array(bytes[..<cut]))
    }
  }
}

@Test func aLineThatNoMappingHasIsBroken() throws {
  typealias Fault = BrokenLine.Fault
  for (mapping, number, fault) in [
    ("    void m() -> a\nA -> a:\n", 1, .memberBeforeAnyClass),
    ("# compiler: R8\r\n\r\n\tint f -> a\r\n", 3, .memberBeforeAnyClass),
    ("A -> a:\nB -> b\n", 2, .noClass), ("A -> a: B -> b:\n", 1, .noClass),
    ("A -> :\n", 1, .noClass), ("\u{0}\u{0}\u{0}", 1, .noClass), ("PK", 1, .noClass),
    ("A -> a:\nvoid m() -> a\n", 2, .noClass),
    ("A -> a:\n    void m()\n", 2, .noMember), ("A -> a:\n    void m( -> a\n", 2, .noMember),
    ("A -> a:\n    1:void m() -> a\n", 2, .noMember), ("A -> a:\n    m -> a\n", 2, .noMember),
    ("A -> a:\n    void m():x -> a\n", 2, .noMember),
    ("A -> a:\n    1:99999999999999999999:void m() -> a\n", 2, .noMember),
    ("A -> a:\n  B -> b:\n", 2, .noMember),
  ] as [(String, Int, Fault)] {
    let line = try #require(try brokenLine(Array(mapping.utf8)), "\(mapping)")
    #expect((line.number, line.fault) == (number, fault), "\(mapping)")
  }
  let marks = try #require(
    try brokenLine(Array("A -> a:\n    void ".utf8) + [0xE9] + Array("() -> a".utf8)))
  #expect((marks.number, marks.fault) == (2, .notUTF8))
}

/// A line that is broken may be the whole file: what is kept of it is its start.
@Test func aBrokenLineIsKeptCutAtACharacter() throws {
  let line = try #require(
    try brokenLine(Array("x".utf8) + Array(String(repeating: "é", count: 5_000).utf8)))
  #expect(line.start == "x" + String(repeating: "é", count: 99))
  #expect(line.bytesLeftOut == 10_001 - 199)
}

/// What is no UTF-8 is written as U+FFFD, three bytes for one of the file or for the up to three that begin a character,
/// and what is left out is counted in the file's bytes.
@Test func whatIsLeftOutOfABrokenLineIsCountedInTheFilesBytes() throws {
  let repaired = { String(repeating: "\u{FFFD}", count: $0) }
  for (bytes, start, leftOut) in [
    ([UInt8](repeating: 0xFF, count: 60), repaired(60), 0),
    ([UInt8](repeating: 0xFF, count: 100), repaired(66), 34),
    // the bytes that go on a character, with none that begins one
    ([UInt8](repeating: 0x80, count: 300), repaired(66), 234),
    // a character of four bytes cut after three
    ([UInt8]([[0xF0, 0x9F, 0x98], [0x78]].joined()), repaired(1) + "x", 0),
    // marks past the most that are kept in a row
    (
      Array("x".utf8) + Array(String(repeating: "\u{301}", count: 40).utf8),
      "x" + String(repeating: "\u{301}", count: 30), 20
    ),
    // a character that ends past the bound
    (Array((String(repeating: "x", count: 197) + "😀").utf8), String(repeating: "x", count: 197), 4),
  ] as [([UInt8], String, Int)] {
    let line = try #require(try brokenLine(bytes))
    #expect(line.start == start)
    #expect(line.bytesLeftOut == leftOut, "\(start)")
  }
}

/// The look keeps nothing of the lines, so it draws no bytes.
@Test func theLookAtAMappingHoldsNothingOfIt() throws {
  let bytes = Crafted.largeMapping(classes: 50, members: 400, mapID: "ab")
  var budget = WorkBudget(bytes: 0, steps: bytes.count)
  try look(atMapping: bytes, budget: &budget)
  #expect(budget.stepsSpent == bytes.count)
}

@Test func theLookAtAMappingIsHeldToItsBudget() {
  let bytes = Array("A -> a:\n    void m() -> a\n".utf8)
  var budget = WorkBudget(bytes: 0, steps: bytes.count - 1)
  #expect(throws: MappingError.tooMuchWork(TooMuchWork(resource: .steps, limit: bytes.count - 1))) {
    try look(atMapping: bytes, budget: &budget)
  }
  var short = WorkBudget(bytes: 0, steps: 10)
  #expect(throws: TooMuchWork(resource: .steps, limit: 10)) {
    try MapID(mapping: Array("# compiler: R8\n# pg_map_id: ab\n".utf8), budget: &short)
  }
}
