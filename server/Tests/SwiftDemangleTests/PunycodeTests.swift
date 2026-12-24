import Budget
import Testing

@testable import SwiftDemangle

@Test func decodePunycodeUTF8Decodes() {
  let cases = [
    ("foospace_liaADEDGcja", "`foo\u{00A0}space`"),
    ("caf_dma", "café"),
  ]
  for (input, want) in cases {
    var budget = WorkBudget.ofAName
    let got = try? String(
      decoding: decodePunycodeUTF8(Array(input.utf8), budget: &budget), as: UTF8.self)
    #expect(got == want, "decodePunycodeUTF8(\(input))")
  }
}

/// The last two decode to the surrogate U+D900 and to U+110000, past Unicode, which swift-demangle 6.4.3 refuses too
/// (`$s4main006a_erEgyyF`, `$s4main007a_jACDpyyF`).
@Test(arguments: [
  [UInt8]("foo_9".utf8), [UInt8]("foo_a".utf8) + [0x80], [UInt8]("foo_b".utf8),
  [UInt8]("a_erEg".utf8),
  [UInt8]("a_jACDp".utf8),
])
func decodePunycodeUTF8Fails(input: [UInt8]) {
  var budget = WorkBudget.ofAName
  #expect(throws: Failure.self) { try decodePunycodeUTF8(input, budget: &budget) }
}

/// Each code point inserted moves those after it, which is drawn: 1,000 of them before 5,000 letters move 5 million.
@Test func punycodeWhoseInsertionsPassTheBudgetIsRefused() {
  let letters = [UInt8](repeating: UInt8(ascii: "a"), count: 5_000)
  var budget = WorkBudget.ofAName
  #expect(throws: Failure.tooLarge) {
    try decodePunycodeUTF8(letters + Array("_".utf8) + letters.prefix(1_000), budget: &budget)
  }
}

/// 31 times U+0301 after an x, of which the most a name keeps in a row stand (MarkRuns), as the printer compares it with
/// the names of the standard library's types.
@Test func aNamesRunOfCombiningMarksIsCut() throws {
  let identifier = "x_xbb" + String(repeating: "a", count: 30)
  var budget = WorkBudget.ofAName
  let decoded = try decodePunycodeUTF8(Array(identifier.utf8), budget: &budget)
  #expect(decoded == Array(("x" + String(repeating: "\u{301}", count: 31)).utf8))
  let name = try demangle("$s4main00\(identifier.utf8.count)\(identifier)yyF", options: .init())
  #expect(name == "main.x" + String(repeating: "\u{301}", count: 30) + "() -> ()")
}

/// An identifier is put together of words of those before it and of its own bytes, whose marks then stand in a row though the
/// mangled name has a length between them: here the word that ends with 16, and 15 more.
@Test func aRunOfCombiningMarksMadeByAWordIsCut() throws {
  func marks(_ count: Int) -> String { String(repeating: "\u{301}", count: count) }
  let word = "word\(marks(16))"
  let name = try demangle(
    "$s4main\(word.utf8.count)\(word)0B\(marks(15).utf8.count)\(marks(15))yyF",
    options: .init())
  #expect(name.hasSuffix("word\(marks(30))() -> ()"), "\(name)")
}
