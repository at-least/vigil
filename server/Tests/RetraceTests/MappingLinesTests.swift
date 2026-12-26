import Budget
import CraftedInputs
import Testing

@testable import Retrace

/// What a frame `a.a` at a line becomes, as printStackTrace prints it.
private func retraced(_ mapping: String, line: Int? = 1) throws -> String {
  let stack = "\tat a.a(SourceFile\(line.map { ":\($0)" } ?? ""))\n"
  return try retraceText([try parse(Array(mapping.utf8))], Array(stack.utf8))
}

@Test func aCommentOfOneMarkLeavesTheLineAfterItToItself() throws {
  let mapping = "#\nA -> a:\n  #\n    1:1:void m():7:7 -> a\n"
  #expect(try retraced(mapping) == "\tat A.m(A.java:7)\n")
}

/// Each end that a line may have, and two of a kind with an empty line between them.
@Test(arguments: ["\n", "\r", "\r\n", "\n\n", "\r\r", "\r\n\r\n"])
func aLineEndsAtALineFeedACarriageReturnOrBoth(end: String) throws {
  let lines = ["# compiler: R8", "A -> a:", "    1:1:void m():7:7 -> a", "B -> b:"]
  #expect(try retraced(lines.joined(separator: end)) == "\tat A.m(A.java:7)\n")
}

/// White space around an arrow and at a line's end, which R8's own retrace passes over too.
@Test func whiteSpaceAroundAnArrowAndAtALinesEndIsPassedOver() throws {
  for mapping in ["A->a:  \n\t1:1:void m():7:7->a \t\n", "A  ->  a:\n 1:1:void  m():7:7\t-> a\n"] {
    #expect(try retraced(mapping) == "\tat A.m(A.java:7)\n", "\(mapping)")
  }
}

/// A Kotlin function's name between backticks, as an app for Android 11 and later may have and R8 writes as it is.
@Test func aNameMayHoldASpace() throws {
  #expect(
    try retraced("A$adds one -> a:\n    1:1:void adds one():7:7 -> a\n")
      == "\tat A$adds one.adds one(A.java:7)\n")
}

/// A header is about the class or the member above it, whatever comment or empty line stands between them, and one under a
/// field is about neither.
@Test func aHeaderIsAboutTheClassOrTheMemberAboveIt() throws {
  let synthesized = #"# {"id":"com.android.tools.r8.synthesized"}"#
  let outline = #"# {"id":"com.android.tools.r8.outline"}"#
  #expect(
    try retraced("A -> a:\n    1:1:void m():7:7 -> a\n\n# a comment\n\(synthesized)\n") == "\n")
  #expect(try retraced("A -> a:\n    1:1:void m():7:7 -> a\n\(outline)\n") == "\n")
  #expect(
    try retraced("A -> a:\n    1:1:void m():7:7 -> a\n    int f -> a\n\(synthesized)\n")
      == "\tat A.m(A.java:7)\n")
  #expect(
    try retraced(
      "A -> a:\n# {\"id\":\"sourceFile\",\"fileName\":\"F.kt\"}\n    1:1:void m():7:7 -> a\n")
      == "\tat A.m(F.kt:7)\n")
}

/// A file name of null says nothing of the class's file, which is guessed as without the header.
@Test func aHeaderWhoseFileNameIsNullSaysNothing() throws {
  let mapping =
    "A -> a:\n# {\"id\":\"sourceFile\",\"fileName\":null}\n    1:1:void m():7:7 -> a\n"
  #expect(try retraced(mapping) == "\tat A.m(A.java:7)\n")
}

/// Lines that say nothing draw a step for each of their bytes, and no line is looked past for the next.
@Test func aLineIsDrawnOnce() throws {
  let bytes = Crafted.mappingOfBlankLines(lines: 50_000, mapID: "ab")
  var budget = WorkBudget(reading: bytes.count)
  _ = try Mapping(parsing: bytes, budget: &budget)
  #expect((bytes.count..<bytes.count + 100).contains(budget.stepsSpent), "\(budget.stepsSpent)")
}
