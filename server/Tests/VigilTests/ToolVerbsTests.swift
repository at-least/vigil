import Testing
import Tools

@testable import vigil

/// `--` and `=` are read by scalars: a combining mark after either makes one Character with it, and the word is a
/// parameter's all the same, for the server to refuse by its name.
@Test(arguments: [["--\u{301}x=\u{301}1"], ["--\u{301}x", "\u{301}1"]])
func aCombiningMarkAfterTheDashesLeavesAWordAParameter(_ words: [String]) throws {
  let read = try parse(words).get()
  #expect(read.all == [.init(name: "\u{301}x", value: "\u{301}1")])
}
