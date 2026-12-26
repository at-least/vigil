import Budget
import Foundation
import Testing

@testable import Retrace

let testdata = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().appending(path: "testdata/retrace")

func read(_ path: String) throws -> [UInt8] {
  Array(try Data(contentsOf: testdata.appending(path: path)))
}

func text(_ path: String) throws -> String {
  String(decoding: try read(path), as: UTF8.self)
}

/// A mapping parsed within the budget of its size, as the worker parses one.
func parse(_ mapping: [UInt8]) throws(MappingError) -> Mapping {
  var budget = WorkBudget(reading: mapping.count)
  return try Mapping(parsing: mapping, budget: &budget)
}

func anID() throws -> MapID { try #require(MapID(rawValue: "ab")) }

/// Every frame through one `Remapper`, within a small report's budget.
func remapAll(_ frames: [ObfuscatedFrame], thrown: String?, by mapping: Mapping)
  throws -> [Remapped]
{
  var budget = WorkBudget(reading: 0)
  let original = try thrown.flatMap { (thrown) throws(TooMuchWork) in
    try originalClass(of: thrown, in: [mapping], budget: &budget) ?? thrown
  }
  var remapper = try Remapper(thrown: original, budget: &budget)
  var remapped: [Remapped] = []
  for frame in frames {
    remapped.append(try remapper.remap(frame, by: mapping, named: anID(), budget: &budget))
  }
  return remapped
}

/// `originalClass` within a small report's budget.
func original(of className: String, in mappings: [Mapping]) throws(TooMuchWork) -> String? {
  var budget = WorkBudget(reading: 0)
  return try originalClass(of: className, in: mappings, budget: &budget)
}

func cut(_ line: String) -> (String, String) {
  guard let range = line.unicodeScalars.firstRange(of: ": ".unicodeScalars) else {
    return (line, "")
  }
  return (String(line[..<range.lowerBound]), String(line[range.upperBound...]))
}

/// A call of the one method.
func call(_ className: String, _ method: String, _ file: String, _ lines: [Int]) -> OriginalCall {
  OriginalCall(methods: [
    OriginalCall.Method(className: className, name: method, file: file, lines: lines)
  ])
}

/// What retrace prints for the stack; where a call is one of several, it marks the second and later.
func retraceText(_ mapping: Mapping, _ stack: [UInt8]) throws -> String {
  // by scalars, and '.' takes "\r": only "\n" ends a line
  let traceLine = /\tat (.+)\.([^.(]+)\((.*?)(?::([0-9]+))?\)/.matchingSemantics(.unicodeScalar)
    .dotMatchesNewlines()
  var out: [String] = []
  var frames: [(frame: ObfuscatedFrame, file: String)] = []
  var thrown: String?
  func flush() throws {
    for (frame, remapped) in zip(
      frames, try remapAll(frames.map(\.frame), thrown: thrown, by: mapping))
    {
      let calls: [OriginalCall]
      switch remapped {
      case .unknown:
        let line = frame.frame.line.flatMap { $0 > 0 ? $0 : nil }
        calls = [
          call(frame.frame.className, frame.frame.method, frame.file, line.map { [$0] } ?? [])
        ]
      case .leftOut:
        calls = []
      case .calls(let answered, _):
        calls = answered
      }
      for call in calls {
        let choices = call.methods.flatMap { method in
          (method.lines.isEmpty ? [""] : method.lines.map { ":\($0)" }).map {
            "at \(method.className).\(method.name)(\(method.file)\($0))"
          }
        }
        out.append("\t" + choices.joined(separator: "\n\t<OR> "))
      }
    }
    frames = []
  }
  var bytes = stack
  if bytes.last == UInt8(ascii: "\n") {
    bytes.removeLast()
  }
  for lineBytes in bytes.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
    let line = String(decoding: lineBytes, as: UTF8.self)
    guard let m = line.wholeMatch(of: traceLine) else {
      try flush()
      var (prefix, rest) = cut(line)
      var caused = ""
      if prefix == "Caused by" {
        caused = "Caused by: "
        (prefix, rest) = cut(rest)
      }
      thrown = prefix.isEmpty ? nil : prefix
      out.append(caused + (try original(of: prefix, in: [mapping]) ?? prefix) + ": " + rest)
      continue
    }
    let number = try m.output.4.map { try #require(Int($0)) }
    frames.append(
      (
        ObfuscatedFrame(className: String(m.output.1), method: String(m.output.2), line: number),
        String(m.output.3)
      ))
  }
  try flush()
  return out.joined(separator: "\n") + "\n"
}

/// Where remap answers otherwise than retrace; none gives a frame a wrong method.
let knownDifferences: [String: String] = {
  let file =
    "a class the mapping names no source file for: its file is guessed from the calling class's, .kt beside a Kotlin caller, where retrace always guesses .java"
  let cause =
    "a \"Caused by\" exception: retrace neither gives its class back nor applies a rewrite rule for it, and remap is told each exception with its own stack"
  return [
    "rp-r8-source-file-edge-cases-composable-singletons-inlined-lambda-stacktrace": file,
    "rp-r8-ambiguous-distinct-ranges-no-line-number-stacktrace": file,
    "rp-r8-inline-inline-source-file-context": file,
    "rp-r8-inline-inline-file-name-with-inner-classes": file,
    "rp-r8-inline-inline-file-name": file,
    "rp-r8-rewrite-frame-complex-stacktrace": cause,
    "rp-r8-exception-handling-obfuscated-exception-class-stacktrace": cause,
    "choices-of-chains":
      "a frame that may be either of two chains of calls: retrace marks the further calls of the longer one as choices of the innermost call, and leaves out the second of two that begin with one call, where remap answers each place of the chains with its own choices",
  ]
}()

func answeredCases() throws -> [String] {
  let names = try FileManager.default.contentsOfDirectory(
    atPath: testdata.appending(path: "cases").path)
  let answered = names.filter {
    FileManager.default.fileExists(
      atPath: testdata.appending(path: "cases/\($0)/retraced.txt").path)
  }
  guard !answered.isEmpty else {
    throw CocoaError(
      .fileNoSuchFile,
      userInfo: [
        NSLocalizedDescriptionKey:
          "server/testdata/retrace/cases holds no retraced.txt: run server/testdata/retrace/record-retrace.sh"
      ])
  }
  return answered.sorted()
}

@Test(arguments: try answeredCases())
func stacksRetraceAsR8RetraceDoes(name: String) throws {
  let dir = "cases/\(name)"
  let got = try retraceText(
    try parse(read("\(dir)/mapping.txt")), read("\(dir)/stack.txt"))
  let want = try text("\(dir)/retraced.txt")
  guard let why = knownDifferences[name] else {
    #expect(got == want, "\(dir)")
    return
  }
  #expect(
    got != want,
    "\(dir) is listed as differing from retrace (\(why)) and remap answers as retrace does")
  #expect(try got == text("\(dir)/differs.txt"), "\(dir) (\(why))")
}

/// An outline's position tells where the frame that called it stood, by a header of the one mapping: a frame that another
/// mapping names has its own line.
@Test func anOutlinesPositionIsForAFrameOfTheSameMapping() throws {
  let mapping = try parse(read("cases/rp-r8-outline-frame-retracing/mapping.txt"))
  let other = try #require(MapID(rawValue: "cd"))
  func lineOfTheCaller(named id: MapID) throws -> Int? {
    var budget = WorkBudget(reading: 0)
    var remapper = try Remapper(thrown: nil, budget: &budget)
    let outline = ObfuscatedFrame(className: "a", method: "a", line: 1)
    #expect(try remapper.remap(outline, by: mapping, named: anID(), budget: &budget) == .leftOut)
    let caller = ObfuscatedFrame(className: "b", method: "s", line: 27)
    guard
      case .calls(let calls, _) = try remapper.remap(
        caller, by: mapping, named: id, budget: &budget)
    else { return -1 }
    return calls.first?.methods.first?.lines.first
  }
  #expect(try lineOfTheCaller(named: anID()) == 98)
  #expect(try lineOfTheCaller(named: other) == nil)
}

/// A frame that no mapping is asked for, between an outline and a frame of its mapping: this one did not call the outline. And
/// before a frame that has a rewrite rule: this one is not where the exception was thrown.
@Test func aFramePassedOverEndsWhatOneFrameLeavesForTheNext() throws {
  let rule =
    #"# {"id":"com.android.tools.r8.rewriteFrame","conditions":["throws(Ljava/lang/Error;)"],"#
    + #""actions":["removeInnerFrames(1)"]}"#
  let mapping = try parse(
    read("cases/rp-r8-outline-frame-retracing/mapping.txt")
      + Array("\napp.Cart -> c:\n    1:1:void add():7:7 -> a\n\(rule)\n".utf8))
  func answers(_ frames: [ObfuscatedFrame], passingOver: Bool) throws -> [Remapped] {
    var budget = WorkBudget(reading: 0)
    var remapper = try Remapper(thrown: "java.lang.Error", budget: &budget)
    var answers: [Remapped] = []
    for frame in frames {
      if passingOver { remapper.passOver() }
      answers.append(try remapper.remap(frame, by: mapping, named: anID(), budget: &budget))
    }
    return answers
  }
  let outlineAndCaller = [
    ObfuscatedFrame(className: "a", method: "a", line: 1),
    ObfuscatedFrame(className: "b", method: "s", line: 27),
  ]
  func caller(_ lines: [Int]) -> Remapped {
    .calls([call("some.Class", "outlineCaller", "Class.java", lines)], leftOut: 0)
  }
  #expect(try answers(outlineAndCaller, passingOver: false) == [.leftOut, caller([98])])
  #expect(try answers(outlineAndCaller, passingOver: true) == [.leftOut, caller([])])
  let rewritten = [ObfuscatedFrame(className: "c", method: "a", line: 1)]
  #expect(try answers(rewritten, passingOver: false) == [.leftOut])
  #expect(
    try answers(rewritten, passingOver: true)
      == [.calls([call("app.Cart", "add", "Cart.java", [7])], leftOut: 0)])
}

/// Of two chains of one frame, of three calls and of one, the calls past the shorter may be none.
@Test func aCallThatOnlySomeOfTheChoicesHaveMayBeNone() throws {
  let mapping = try parse(read("cases/choices-of-chains/mapping.txt"))
  let remapped = try remapAll(
    [ObfuscatedFrame(className: "a", method: "a", line: 1)], thrown: nil, by: mapping)
  guard case .calls(let calls, _)? = remapped.first else {
    Issue.record("a.a is not known: \(remapped)")
    return
  }
  #expect(calls.map { $0.methods.map(\.name) } == [["zoo", "in1"], ["in2"], ["foo"]])
  #expect(calls.map(\.mayBeNone) == [false, true, true])
}

@Test func remapTellsAFrameNoMappingKnowsFromOneToLeaveOut() throws {
  let mapping = try parse(read("cases/synthesized/mapping.txt"))
  let got = try remapAll(
    [
      ObfuscatedFrame(className: "a", method: "c", line: nil),
      ObfuscatedFrame(className: "java.lang.Thread", method: "run", line: 1012),
    ], thrown: nil, by: mapping)
  #expect(
    got == [.leftOut, .unknown],
    "the synthesized a.c left out, java.lang.Thread.run not known")
}

@Test func aLineBelowOneIsNoLine() throws {
  let mapping = try parse(Array("com.example.Main -> a:\n    1:3:void main():7:9 -> a\n".utf8))
  let main = Remapped.calls([call("com.example.Main", "main", "Main.java", [])], leftOut: 0)
  for line in [0, -1, nil] {
    let got = try remapAll(
      [ObfuscatedFrame(className: "a", method: "a", line: line)], thrown: nil, by: mapping)
    #expect(got == [main], "line \(String(describing: line))")
  }
}

/// JSON's decoder reads UTF-16 too, whose marks nothing here cuts, and R8 writes UTF-8 alone.
@Test func aHeaderInUTF16IsNoHeader() throws {
  let header =
    #"{"id":"com.android.tools.r8.rewriteFrame","conditions":["throws(Ljava/lang/NullPointerException;)"],"#
    + #""actions":["removeInnerFrames(1)"]}"#
  let method = Array("com.example.Main -> a:\n    1:1:void main():7:7 -> a\n# ".utf8)
  for (encoding, removes) in [(String.Encoding.utf8, true), (.utf16LittleEndian, false)] {
    let mapping = try parse(method + Array(try #require(header.data(using: encoding))))
    let frames = try remapAll(
      [ObfuscatedFrame(className: "a", method: "a", line: 1)],
      thrown: "java.lang.NullPointerException", by: mapping)
    #expect((frames == [.leftOut]) == removes, "\(encoding)")
  }
}

@Test func rewriteCountsPastIntMaxRemoveEveryFrame() throws {
  let header =
    #"# {"id":"com.android.tools.r8.rewriteFrame","conditions":["throws(Ljava/lang/NullPointerException;)"],"#
    + #""actions":["removeInnerFrames(9223372036854775807)","removeInnerFrames(9223372036854775807)"]}"#
  let mapping = try parse(
    Array("com.example.Main -> a:\n    1:1:void main():7:7 -> a\n\(header)\n".utf8))
  let frames = [ObfuscatedFrame(className: "a", method: "a", line: 1)]
  #expect(
    try remapAll(frames, thrown: "java.lang.NullPointerException", by: mapping) == [.leftOut]
  )
  #expect(
    try remapAll(frames, thrown: nil, by: mapping)
      == [
        .calls(
          [
            call("com.example.Main", "main", "Main.java", [7])
          ], leftOut: 0)
      ])
}

@Test func aNameWrittenTwoUnicodeWaysIsTwoNames() throws {
  let mapping = try parse(
    Array("com.example.Main -> \u{E9}:\n    1:1:void main():7:7 -> \u{E9}\n".utf8))
  #expect(try original(of: "\u{E9}", in: [mapping]) == "com.example.Main")
  #expect(try original(of: "e\u{301}", in: [mapping]) == nil)
  let frames = [
    ObfuscatedFrame(className: "\u{E9}", method: "\u{E9}", line: 1),
    ObfuscatedFrame(className: "\u{E9}", method: "e\u{301}", line: 1),
    ObfuscatedFrame(className: "e\u{301}", method: "\u{E9}", line: 1),
  ]
  let want: [Remapped] = [
    .calls(
      [
        call("com.example.Main", "main", "Main.java", [7])
      ], leftOut: 0),
    .calls(
      [
        call("com.example.Main", "e\u{301}", "Main.java", [1])
      ], leftOut: 0),
    .unknown,
  ]
  #expect(try remapAll(frames, thrown: nil, by: mapping) == want)
}

/// The entries of one line are calls inlined into one another, of which the outermost past the bound are counted.
@Test func aFrameBecomesAtMostItsBoundOfCalls() throws {
  let inlined = (0..<maxFramesPerFrame + 5).map { "    1:1:void m\($0)():\($0 + 1) -> a\n" }
    .joined()
  let mapping = try parse(Array("a.A -> a:\n\(inlined)".utf8))
  let got = try remapAll(
    [ObfuscatedFrame(className: "a", method: "a", line: 1)], thrown: nil, by: mapping)
  guard case .calls(let calls, let leftOut)? = got.first else {
    Issue.record("a.a is not known: \(got)")
    return
  }
  #expect(calls.count == maxFramesPerFrame)
  #expect(leftOut == 5)
  #expect(calls.last?.methods.first?.name == "m\(maxFramesPerFrame - 1)")
}

/// A header's JSON is cut as it is read, as the cut of an uploaded mapping's text sees no mark in an escape.
@Test func aHeadersRunOfEscapedCombiningMarksIsCut() throws {
  let escaped = String(repeating: #"\u0301"#, count: 31)
  let mapping = try parse(
    Array(
      ("app.Cart -> a.b:\n" + #"# {"id":"sourceFile","fileName":"x\#(escaped).kt"}"#
        + "\n    1:1:void load():42:42 -> c\n").utf8))
  let remapped = try remapAll(
    [ObfuscatedFrame(className: "a.b", method: "c", line: 1)], thrown: nil, by: mapping)
  #expect(
    remapped == [
      .calls(
        [
          call("app.Cart", "load", "x\(String(repeating: "\u{301}", count: 30)).kt", [42])
        ], leftOut: 0)
    ])
}
