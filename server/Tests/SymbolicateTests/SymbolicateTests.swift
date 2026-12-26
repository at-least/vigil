import Budget
import CraftedInputs
import Domain
import Foundation
import Reports
import Testing
import VigilWire

@testable import Symbolicate

let crasher = DebugID(kind: .elf, id: "ebd996d6f8168c0919d9d8c41867b9bf28f72a65")
let mxProbe = DebugID(kind: .machO, id: "3aa44474-dc71-3f3c-aded-94c8db9fbbbb")

/// `Reports.read` within the budget of the body's size, as the worker reads it.
func readReport(_ kind: ReportKind, body: Data) throws(Unresolved) -> SentReport {
  var budget = WorkBudget(reading: body.count)
  return try Reports.read(kind, body: body, budget: &budget)
}

/// `symbolicate` within a budget a small report has, as the worker reads it.
func resolve(_ report: SentReport, files: [DebugID: [UInt8]]) throws(Unresolved) -> Resolved {
  var budget = WorkBudget(reading: 0)
  return try symbolicate(report, files: files, budget: &budget, sharing: allThereIs).resolved
}

func diagnostic() throws -> SentReport {
  try readReport(.metricKitDiagnostic, body: Data(read("ios/crash-diagnostic.json")))
}

func exitBody(reason: Int32, trace: [UInt8]? = nil, javaStackTrace: String? = nil) throws -> Data {
  try OneRPCWire.json(
    of: AndroidExit(
      releaseVersion: nil, releaseBuild: nil, reason: reason, status: 0, importance: 100,
      pssKB: 0, rssKB: 0, atMilliseconds: 0, description: nil, processName: "app", pid: 1,
      trace: trace.map { Data($0) }, javaStackTrace: javaStackTrace),
    nameOfTheWhole: "the exit record")
}

func nativeFrames(_ resolved: Resolved) -> [NativeFrame] {
  resolved.exceptions.flatMap(\.frames).compactMap {
    if case .native(let frame) = $0 { frame } else { nil }
  }
}

@Test func aDiagnosticsAppFramesAreNamedByItsDSYM() throws {
  let report = try diagnostic()
  #expect(debugIDs(of: report) { $0 == "MXProbe" } == [mxProbe])
  // a platform's binary is no file to read, whatever was uploaded under its id
  #expect(debugIDs(of: report) { _ in false } == [])
  let resolved = try resolve(report, files: [mxProbe: try read("ios/MXProbe.dwarf")])
  let frames = nativeFrames(resolved).filter { $0.binary == "MXProbe" }
  #expect(frames.first?.function == "writeThroughNull()")
  #expect(frames.last?.function == "main")
  #expect(frames.first?.file?.hasSuffix("main.swift") == true)
  #expect(frames.first?.line == 17)
  #expect(frames.allSatisfy { $0.naming == .named(by: mxProbe) })
  let namings = Namings(resolved)
  #expect(namings.unnamed == 0)
  #expect(namings.noSymbolFile == nativeFrames(resolved).count - frames.count)
}

/// A report's symbol files and their parsing share one allowance of bytes, so a report naming many large files cannot
/// hold more than it: a file parsed once the others spent it names no frame.
@Test func aReportsSymbolFilesShareOneAllowanceOfBytes() throws {
  let report = try readReport(
    .androidExit, body: exitBody(reason: 5, trace: read("android/tombstone.pb")))
  let library = try read("symbolicate/libcrasher.so")
  func symbolicated(sharing: Int) throws -> (named: Int, unreadable: [UnreadableFile]) {
    var budget = WorkBudget(reading: 0)
    let read = try symbolicate(
      report, files: [crasher: library], budget: &budget,
      sharing: WorkBudget(bytes: sharing, steps: maxSteps))
    return (Namings(read.resolved).named, read.unreadableFiles)
  }
  let whole = try symbolicated(sharing: maxBytes)
  #expect(whole.named == 2)
  #expect(whole.unreadable == [])
  // the file alone, with nothing left to parse it with
  let alone = try symbolicated(sharing: library.count)
  #expect(alone.named == 0)
  #expect(
    alone.unreadable == [
      UnreadableFile(
        file: crasher,
        reason:
          "past its budget: this file's \(library.count) bytes and what is made of them pass the \(library.count) bytes a report's symbol files share, of which the others hold 0"
      )
    ])
}

/// Symbol files that hold more bytes together than the report's allowance leave it tooMuchWork, as files past
/// `maxBytes` (1.5 GiB) do in the worker: the allowance is the entry's parameter, so a byte past it is a small test.
@Test func symbolFilesPastTheAllowanceTogetherLeaveTheReportTooMuchWork() throws {
  let report = try readReport(
    .androidExit, body: exitBody(reason: 5, trace: read("android/tombstone.pb")))
  let library = try read("symbolicate/libcrasher.so")
  let other = DebugID(kind: .elf, id: "00112233445566778899aabbccddeeff00112233")
  let files = [crasher: library, other: [UInt8](repeating: 0, count: 10)]
  var budget = WorkBudget(reading: 0)
  #expect(throws: Unresolved.tooMuchWork) {
    _ = try symbolicate(
      report, files: files, budget: &budget,
      sharing: WorkBudget(bytes: library.count + 9, steps: maxSteps))
  }
  var within = WorkBudget(reading: 0)
  let read = try symbolicate(
    report, files: files, budget: &within,
    sharing: WorkBudget(bytes: library.count + 10, steps: maxSteps))
  #expect(Namings(read.resolved).named == 0)
}

@Test func aFrameWhoseFileNamesNothingIsUnnamed() throws {
  let resolved = try resolve(
    try diagnostic(), files: [mxProbe: try read("symbolicate/libcrasher.so")])
  #expect(Namings(resolved).named == 0)
  #expect(Namings(resolved).unnamed == 3)
  #expect(nativeFrames(resolved).first?.naming == .unnamed(mxProbe))
}

@Test func aTombstonesLibraryFramesAreNamedByItsLibrary() throws {
  let report = try readReport(
    .androidExit, body: exitBody(reason: 5, trace: read("android/tombstone.pb")))
  let resolved = try resolve(report, files: [crasher: try read("symbolicate/libcrasher.so")])
  let frames = nativeFrames(resolved).filter { $0.naming == .named(by: crasher) }
  #expect(
    frames.map(\.function) == [
      "write_through_null", "Java_app_crashcart_e2e_MainActivity_crashNative",
    ])
  #expect(frames.map(\.line) == [6, 10])
  #expect(frames.first?.file?.hasSuffix("jni/crasher.c") == true)
  #expect(
    nativeFrames(resolved).last?.naming
      == .noSymbolFile(
        DebugID(kind: .elf, id: "e4c2202f7e80276bcdbfa046249d896342205aa9")))
  #expect(nativeFrames(resolved)[4].naming == .asSent)
  #expect(nativeFrames(resolved)[4].function == "app.crashcart.e2e.MainActivity.onCreate")
}

@Test func aJavaStackIsRetracedByTheMappingItsFramesName() throws {
  let id = "5cb7076925f9237da96d422c5ca8b86b05a41c0103bed12bbbb794f42b022cf5"
  let mapping = Array("# pg_map_id: \(id)\n".utf8) + (try read("symbolicate/mapping.txt"))
  let stack = """
    a.b.e: empty
    \tat a.b.c.b(r8-map-id-\(id):13)
    \tat a.d.x(r8-map-id-\(id):5)
    \tat java.lang.Thread.run(Thread.java:1012)
    \tat a.b.z.q(r8-map-id-\(id):1)

    """
  let report = try readReport(.androidExit, body: exitBody(reason: 4, javaStackTrace: stack))
  let r8 = DebugID(kind: .r8Mapping, id: id)
  #expect(debugIDs(of: report) { _ in false } == [r8])
  let resolved = try resolve(report, files: [r8: mapping])
  #expect(
    resolved.exceptions.first?.frames == [
      .java(
        JavaFrame(
          className: "com.example.CartFragment", method: "loadCart", file: "CartFragment.java",
          line: 46,
          naming: .named(by: r8))),
      .java(
        JavaFrame(
          className: "com.example.Api", method: "fetch", file: "Api.java", line: 5,
          naming: .named(by: r8))),
      .java(
        JavaFrame(
          className: "java.lang.Thread", method: "run", file: "Thread.java", line: 1012,
          naming: .asSent)),
      .java(
        JavaFrame(
          className: "a.b.z", method: "q", file: "r8-map-id-\(id)", line: 1, naming: .unnamed(r8))),
    ])
  let missing = try resolve(report, files: [:])
  #expect(Namings(missing).noSymbolFile == 3)
}

/// Both mappings have a class `a`: a frame is given its names by the one that its file names, and the thrown class, which
/// names none, by the first in their ids' order that knows it.
@Test func aFrameIsRetracedByTheMappingThatItsFileNames() throws {
  let first = DebugID(kind: .r8Mapping, id: String(repeating: "11", count: 32))
  let second = DebugID(kind: .r8Mapping, id: String(repeating: "22", count: 32))
  let stack = """
    d: message
    \tat a.a(r8-map-id-\(first.id):1)
    \tat a.a(r8-map-id-\(second.id):1)
    \tat d.a(r8-map-id-\(first.id):1)
    \tat d.a(r8-map-id-\(second.id):1)
    \tat a.a(SourceFile:1)

    """
  let report = try readReport(.androidExit, body: exitBody(reason: 4, javaStackTrace: stack))
  let resolved = try resolve(
    report,
    files: [
      first: try read("retrace/two-mappings/first.txt"),
      second: try read("retrace/two-mappings/second.txt"),
    ])
  let thrown = try #require(resolved.exceptions.first)
  #expect(thrown.type == "com.example.Second")
  func frame(_ name: String, _ file: String, _ line: Int, _ naming: Naming) -> Frame {
    let parts = name.split(separator: "/").map(String.init)
    return .java(
      JavaFrame(className: parts[0], method: parts[1], file: file, line: line, naming: naming))
  }
  #expect(
    thrown.frames == [
      frame("com.example.Shop/checkout", "Shop.kt", 20, .named(by: first)),
      frame("com.example.Other/other", "Other.java", 9, .named(by: second)),
      frame("d/a", "r8-map-id-\(first.id)", 1, .unnamed(first)),
      frame("com.example.Second/second", "Second.java", 11, .named(by: second)),
      frame("a/a", "SourceFile", 1, .asSent),
    ])
}

/// A frame that no mapping is asked for: one that names none, one whose file was not uploaded, and one whose file does not
/// read. What stands after it did not call the outline before it, and is not where the exception was thrown.
@Test(arguments: [
  "SourceFile", "r8-map-id-\(String(repeating: "22", count: 32))",
  "r8-map-id-\(String(repeating: "33", count: 32))",
])
func aFrameOfNoMappingEndsWhatTheOneBeforeItLeft(file: String) throws {
  let mapped = DebugID(kind: .r8Mapping, id: String(repeating: "11", count: 32))
  let broken = DebugID(kind: .r8Mapping, id: String(repeating: "33", count: 32))
  let mapping = """
    # {"id":"com.android.tools.r8.mapping","version":"2.2"}
    app.Outline -> o:
        1:2:int outline() -> a
        # {"id":"com.android.tools.r8.outline"}
    app.Cart -> a:
        4:4:void load():98:98 -> a
        27:27:void load():0:0 -> a
        # {"id":"com.android.tools.r8.outlineCallsite","positions":{"1":4},"outline":"Lo;a()I"}
        1:1:void add():7:7 -> b
        # {"id":"com.android.tools.r8.rewriteFrame","conditions":["throws(Ljava/lang/Error;)"],"actions":["removeInnerFrames(1)"]}

    """
  /// The method and the line of each frame that the mapping names.
  func named(_ frames: [String]) throws -> [String] {
    let stack = "java.lang.Error: x\n" + frames.map { "\tat \($0)\n" }.joined()
    let report = try readReport(.androidExit, body: exitBody(reason: 4, javaStackTrace: stack))
    let resolved = try resolve(
      report, files: [mapped: Array(mapping.utf8), broken: Array("no mapping".utf8)])
    return resolved.exceptions.flatMap(\.frames).compactMap { frame in
      guard case .java(let java) = frame, java.naming == .named(by: mapped) else { return nil }
      return "\(java.method):\(java.line ?? 0)"
    }
  }
  let ofTheMapping = "r8-map-id-\(mapped.id)"
  let (outline, caller) = ("o.a(\(ofTheMapping):1)", "a.a(\(ofTheMapping):27)")
  let rewritten = "a.b(\(ofTheMapping):1)"
  let between = "x.y(\(file):1)"
  #expect(try named([outline, caller]) == ["load:98"])
  #expect(try named([outline, between, caller]) == ["load:0"])
  #expect(try named([rewritten]) == [])
  #expect(try named([between, rewritten]) == ["add:7"])
}

/// Each frame is one of 600 methods, or at one of 600 lines of a method: one frame still, so that the frames that called it
/// are kept.
@Test func theChoicesOfOneFramePushNoCallerOut() throws {
  let id = String(repeating: "ab", count: 32)
  let r8 = DebugID(kind: .r8Mapping, id: id)
  let methods = (0..<600).map { "    void m\($0)() -> m\n" }.joined()
  let mapping = Array(
    ("# pg_map_id: \(id)\na.A -> a:\n\(methods)a.B -> b:\n    void n():1:600 -> n\n"
      + "    1:1:void main():9:9 -> o\n").utf8)
  let stack = """
    java.lang.Error: x
    \tat a.m(r8-map-id-\(id):5)
    \tat a.m(r8-map-id-\(id):6)
    \tat b.n(r8-map-id-\(id):7)
    \tat b.o(r8-map-id-\(id):1)

    """
  let report = try readReport(.androidExit, body: exitBody(reason: 4, javaStackTrace: stack))
  let resolved = try resolve(report, files: [r8: mapping])
  func ofA(line: Int) -> Frame {
    .javaChoice(
      JavaChoice(
        methods: ["m0", "m1", "m10", "m100"].map {
          JavaChoice.Method(
            className: "a.A", method: $0, file: "A.java", lines: [line], linesLeftOut: 0)
        }, methodsLeftOut: 596, mayBeNone: false, naming: .named(by: r8)))
  }
  #expect(
    resolved.exceptions.map(\.frames) == [
      [
        ofA(line: 5), ofA(line: 6),
        .javaChoice(
          JavaChoice(
            methods: [
              JavaChoice.Method(
                className: "a.B", method: "n", file: "B.java", lines: [1, 2, 3, 4],
                linesLeftOut: 596)
            ], methodsLeftOut: 0, mayBeNone: false, naming: .named(by: r8))),
        .java(
          JavaFrame(
            className: "a.B", method: "main", file: "B.java", line: 9, naming: .named(by: r8))),
      ]
    ])
  #expect(resolved.framesLeftOut == 0)
  #expect(Namings(resolved).named == 4)
}

@Test func anExceptionIsSymbolicatedUpToItsBoundOfFrames() throws {
  let id = String(repeating: "ab", count: 32)
  let inlined = (1...600).map { "    1:1:void m\($0)():\($0) -> m\n" }.joined()
  let mapping = Array("# pg_map_id: \(id)\na.A -> a:\n\(inlined)".utf8)
  let stack =
    "java.lang.Error: x\n" + String(repeating: "\tat a.m(r8-map-id-\(id):1)\n", count: 3)
  let report = try readReport(.androidExit, body: exitBody(reason: 4, javaStackTrace: stack))
  let resolved = try resolve(report, files: [DebugID(kind: .r8Mapping, id: id): mapping])
  #expect(resolved.exceptions.map(\.frames.count) == [maxFramesPerException])
  // of the second frame's 600 calls 424 are kept, and the third is not named: it counts as the one that it was sent as
  #expect(resolved.framesLeftOut == 176 + 1)
}

/// A native frame stands for the calls inlined there too: of one that has more than an exception still takes, the innermost
/// are kept, and the rest and each frame after it are counted.
@Test func anExceptionTakesOfANativeFrameWhatItHasRoomFor() throws {
  let library = DebugID(kind: .elf, id: Crafted.elfBuildID)
  // one function at 0x1000, and a call inlined into it at 0x1004: frames are 1, then 2 each, and the last room is one's
  let offsets = [0x1000] + [Int](repeating: 0x1004, count: maxFramesPerException - 1)
  let report = try readReport(
    .androidExit,
    body: exitBody(
      reason: 5, trace: Crafted.tombstone(at: offsets, buildID: Crafted.elfBuildID)))
  let resolved = try resolve(
    report, files: [library: Crafted.elfInlinedCallOfLongNames(length: 1)])
  let functions = nativeFrames(resolved).map(\.function)
  #expect(functions.count == maxFramesPerException)
  #expect(functions.prefix(5) == ["f", "g", "f", "g", "f"])
  #expect(functions.last == "g")
  let framesNamed = 1 + maxFramesPerException / 2
  #expect(resolved.framesLeftOut == 1 + maxFramesPerException - framesNamed)
}

/// What a report's reader left out is said of it still once its frames are named.
@Test func whatAReaderLeftOutIsCountedOfTheSymbolicated() throws {
  let stack =
    "java.lang.Error: x\n"
    + String(repeating: "\tat a.B.c(B.kt:1)\n", count: maxFramesPerException + 5)
    + String(repeating: "Caused by: java.lang.Error: y\n", count: 70)
  let report = try readReport(.androidExit, body: exitBody(reason: 4, javaStackTrace: stack))
  let resolved = try resolve(report, files: [:])
  #expect(resolved.framesLeftOut == 5)
  #expect(resolved.exceptionCount == 71)
  #expect(resolved.causesLeftOut == 6)
}
