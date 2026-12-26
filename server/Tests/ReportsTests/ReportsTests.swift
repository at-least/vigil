import Budget
import CraftedInputs
import Domain
import Foundation
import Testing
import VigilWire

@testable import Reports

let testdata = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().appending(path: "testdata")

func fixture(_ path: String) throws -> Data {
  try Data(contentsOf: testdata.appending(path: path))
}

func exit(
  reason: Int32, status: Int32 = 0, importance: Int32 = 100, trace: Data? = nil,
  javaStackTrace: String? = nil
) -> AndroidExit {
  AndroidExit(
    releaseVersion: "1.4.0", releaseBuild: "212", reason: reason, status: status,
    importance: importance, pssKB: 0, rssKB: 0, atMilliseconds: 1_765_400_000_000,
    description: nil, processName: "app.vigil.e2e", pid: 4242, trace: trace,
    javaStackTrace: javaStackTrace)
}

/// `Reports.read` within the budget of the body's size, as the worker reads it.
func readReport(_ kind: ReportKind, body: Data) throws(Unresolved) -> SentReport {
  var budget = WorkBudget(decodingJSON: body.count)
  return try Reports.read(kind, body: body, budget: &budget)
}

func body(_ exit: AndroidExit) throws -> Data {
  try OneRPCWire.json(of: exit, nameOfTheWhole: "the exit record")
}

func java(_ className: String, _ method: String, _ file: String?, _ line: Int?) -> SentFrame {
  .java(SentJavaFrame(className: className, method: method, file: file, line: line))
}

let stack = """
  java.lang.IllegalStateException: cart is empty
  \tat a.b.c.b(r8-map-id-5cb7:12)
  \tat app.shop.Main.onCreate(Main.kt:8)
  \tat android.app.Activity.performCreate(Native Method)
  \tSuppressed: java.io.IOException: closed
  \t\tat a.b.d.a(r8-map-id-5cb7:3)
  Caused by: a.b.e: no row
  second line
  \tat a.b.f.a(Unknown Source:4)
  \t... 2 more

  """

@Test func aKeptJavaStackIsACrashWhateverTheReason() throws {
  let read = try readReport(
    .androidExit, body: body(exit(reason: 9, importance: 400, javaStackTrace: stack)))
  #expect(read.outcome == .crash)
  #expect(
    read.exceptions == [
      SentException(
        type: "java.lang.IllegalStateException", message: "cart is empty",
        frames: [
          java("a.b.c", "b", "r8-map-id-5cb7", 12),
          java("app.shop.Main", "onCreate", "Main.kt", 8),
          java("android.app.Activity", "performCreate", nil, nil),
        ]),
      SentException(
        type: "a.b.e", message: "no row\nsecond line",
        frames: [
          java("a.b.f", "a", nil, 4), java("app.shop.Main", "onCreate", "Main.kt", 8),
          java("android.app.Activity", "performCreate", nil, nil),
        ]),
    ])
  let crlf = try readReport(
    .androidExit,
    body: body(exit(reason: 4, javaStackTrace: stack.replacingOccurrences(of: "\n", with: "\r\n"))))
  #expect(crlf.exceptions.map(\.frames.count) == [3, 3])
}

@Test func aStackIsReadUpToItsBounds() throws {
  var budget = WorkBudget(reading: 1 << 20)
  let repeated =
    "java.lang.Error: x\n\tat a.B.c(B.kt:1)\nCaused by: java.lang.Error: y\n"
    + String(repeating: "\t... 1 more\n", count: 3)
  #expect(try readStackTrace(repeated, budget: &budget).map(\.frames.count) == [1, 1])
  let deep =
    "java.lang.Error: x\n"
    + String(repeating: "\tat a.B.c(B.kt:1)\n", count: maxFramesPerException + 5)
  #expect(try readStackTrace(deep, budget: &budget).map(\.frames.count) == [maxFramesPerException])
  // each cause copies the frame of the one before it, until the copies are as many times the one frame line as they may be
  let name = String(repeating: "a", count: 10_000)
  let copying =
    "java.lang.Error: x\n\tat \(name).b()\n"
    + String(repeating: "Caused by: java.lang.Error: y\n\t... 1 more\n", count: maxCauses)
  let copied = try readStackTrace(copying, budget: &budget).map(\.frames.count)
  #expect(copied.count == maxCauses + 1)
  #expect(
    copied.reduce(0, +) == 1 + copiedBytesPerByte)
  let long =
    "java.lang.Error: x\n"
    + String(repeating: "Caused by: java.lang.Error: y\n", count: maxCauses + 5)
  #expect(try readStackTrace(long, budget: &budget).count == maxCauses + 1)
  let dump =
    "\"main\" prio=5\n"
    + String(repeating: "  at a.B.c(B.kt:1)\n", count: maxFramesPerException + 5)
  #expect(try readANR(dump, budget: &budget)?.frames.count == maxFramesPerException)
}

/// What a bound leaves out is counted where it stood: an exception's own lines, those its `... N more` stands for, a dump's.
@Test func theFramesPastAnExceptionsBoundAreCounted() throws {
  var budget = WorkBudget(reading: 1 << 20)
  let deep = frameLines(0..<maxFramesPerException + 5)
  let trace =
    "java.lang.Error\n" + deep + "Caused by: java.lang.Error\n" + frameLines(3_000..<3_002)
    + "\t... \(maxFramesPerException) more\nCaused by: java.lang.Error\n"
    + frameLines(3_000..<3_001)
    + "\t... 99999999999999999999 more\n"
  let read = try readStackTrace(trace, budget: &budget)
  #expect(read.map(\.frames.count) == [maxFramesPerException, 2, 1])
  // a cause has no more frames in common with the one before it than that one has
  #expect(read.map(\.framesLeftOut) == [5, maxFramesPerException, maxFramesPerException + 2])
  let dump =
    "\"main\" prio=5\n"
    + String(repeating: "  at a.B.c(B.kt:1)\n", count: maxFramesPerException + 5) + "\n"
    + "\"other\" prio=5\n  at a.B.c(B.kt:1)\n"
  #expect(try readANR(dump, budget: &budget)?.framesLeftOut == 5)
}

/// The root of a chain past the bound is read, its frames copied from the cause before it, which is not kept.
@Test func theRootOfAChainPastItsBoundIsReadAndTheCausesBeforeItCounted() throws {
  for past in [0, 1, 7] {
    let causes = (1...maxCauses + past).map { cause in
      "Caused by: app.shop.E\(cause)\n" + frameLines(100 + cause..<101 + cause) + "\t... 2 more\n"
    }
    let trace = "app.shop.E0\n" + frameLines(0..<3) + causes.joined()
    var budget = WorkBudget(reading: trace.utf8.count)
    let read = try readStackTrace(trace, budget: &budget)
    #expect(
      read.map(\.type) == (0..<maxCauses).map { "app.shop.E\($0)" } + [
        "app.shop.E\(maxCauses + past)"
      ])
    let leftOut = read.map(\.causesLeftOut)
    #expect(leftOut == Array(repeating: 0, count: maxCauses) + [past])
    let own = try framesRead(
      frameLines(100 + maxCauses + past..<101 + maxCauses + past), causes: [])
    let shared = try framesRead(frameLines(1..<3), causes: [])
    #expect(read.last?.frames == own[0] + shared[0])
  }
}

/// sdk/testdata/cut-stack.txt is what the Android SDK makes of a chain of 70 that is past its bound, each of 7 frames of its own
/// and 2 that all share; its own test holds it to the file. All that went is counted where it stood, no line of the SDK's is read as another thing, and
/// the root is there with its first frame.
@Test func aStackThatTheSDKCutIsReadWithItsRootAndWhatWentIsCounted() throws {
  let cut = try String(
    contentsOf: testdata.appending(path: "../../sdk/testdata/cut-stack.txt"), encoding: .utf8)
  var budget = WorkBudget(reading: cut.utf8.count)
  let read = try readStackTrace(cut, budget: &budget)
  let places = Array(0..<64) + [69]
  #expect(read.map(\.causesLeftOut) == Array(repeating: 0, count: 64) + [5])
  #expect(read.map { $0.frames.count + $0.framesLeftOut } == places.map { _ in 9 })
  for (thrown, place) in zip(read, places) {
    #expect(thrown.type == "java.lang.IllegalStateException")
    let message = try #require(thrown.message)
    #expect(message.hasPrefix("cause \(place)"))
    #expect(!message.contains("\n"))
    let own = (0..<7).map { (n: Int) in java("app.shop.Step\(place)", "at\(n)", "S.kt", n) }
    #expect(!thrown.frames.isEmpty)
    #expect(thrown.frames == Array(own.prefix(thrown.frames.count)))
  }
}

/// An exception that the SDK cut has not all its frames, so the cause after it copies none; one of which it left out the lines
/// of suppressed exceptions alone has. The root of a chain that it cut copies none of a cause that did not stand before it.
@Test func aCauseCopiesNoFrameOfAnExceptionThatTheSDKCut() throws {
  let one = frameLines(3_000..<3_001)
  let own = try framesRead(one, causes: [])[0]
  let ofCut = try framesRead(
    frameLines(0..<2) + "\t... 7 frames and 3 other lines left out\n",
    causes: [one + "\t... 1 more\n"])
  #expect(ofCut.map(\.count) == [2, 1])
  #expect(ofCut[1] == own)
  let ofWhole = try framesRead(
    frameLines(0..<2) + "\t... 0 frames and 3 other lines left out\n",
    causes: [one + "\t... 1 more\n"])
  #expect(ofWhole.map(\.count) == [2, 2])
  let trace =
    "java.lang.Error\n" + frameLines(0..<3)
    + "\t... 9 causes left out\nCaused by: java.lang.Error\n"
    + one + "\t... 2 more\n"
  var budget = WorkBudget(reading: trace.utf8.count)
  let read = try readStackTrace(trace, budget: &budget)
  #expect(read.map(\.causesLeftOut) == [0, 9])
  #expect(read.map(\.framesLeftOut) == [0, 2])
  #expect(read[1].frames == own)
}

/// Whoever has an app's key writes the numbers of these lines, which no sum of a stack's lines takes past an Int.
@Test func theNumbersOfLinesLikeTheSDKsAreBounded() throws {
  let most = "\t... 999999999 frames and 0 other lines left out\n"
  let trace =
    "java.lang.Error\n" + String(repeating: most, count: 2)
    + "\t... 9223372036854775807 frames and 0 other lines left out\n"
    + "\t... 9223372036854775807 causes left out\nCaused by: java.lang.Error\n"
  var budget = WorkBudget(reading: trace.utf8.count)
  let read = try readStackTrace(trace, budget: &budget)
  #expect(read.map(\.framesLeftOut) == [1_999_999_998, 0])
  #expect(read.map(\.causesLeftOut) == [0, 0])
}

/// Of the causes that are not kept one may lack its outermost frames, and the one after it have all of its own: the root copies
/// from that one still.
@Test func theRootCopiesItsFramesThoughACauseThatIsNotKeptLacksItsOwn() throws {
  let whole = Array(repeating: frameLines(0..<3), count: maxCauses)
  let causes =
    whole + [
      frameLines(0..<1) + "\t... 9 more\n", frameLines(10..<13),
      frameLines(20..<21) + "\t... 2 more\n",
    ]
  let read = try framesRead(frameLines(0..<3), causes: causes)
  #expect(read.count == maxCauses + 1)
  let expected = try framesRead(frameLines(20..<21) + frameLines(11..<13), causes: [])
  #expect(read.last == expected[0])
}

/// The frame lines of the numbers `places`, each of another method and of 65 bytes.
private func frameLines(_ places: Range<Int>) -> String {
  places.map { place in
    let line = "\tat app.shop.checkout.C\(1_000 + place)."
    return line + String(repeating: "m", count: 65 - line.utf8.count - "(A.kt:1)\n".utf8.count)
      + "(A.kt:1)\n"
  }.joined()
}

/// The frames that a trace of an exception with no message and then of `causes`, each its lines, is read with.
private func framesRead(_ thrown: String, causes: [String]) throws -> [[SentFrame]] {
  let trace =
    "java.lang.Error\n" + thrown + causes.map { "Caused by: java.lang.Error\n" + $0 }.joined()
  var budget = WorkBudget(reading: trace.utf8.count)
  return try readStackTrace(trace, budget: &budget).map(\.frames)
}

/// `... N more` stands for the outermost frames of the exception before it. Where the bound on the copies kept those from
/// it, the last frames it has are others, and a cause that showed them as its own could be grouped by them.
@Test func aCauseCopiesNoFrameOfAnExceptionThatLacksItsOutermost() throws {
  let copying = (0..<12).map { frameLines(100 + 2 * $0..<102 + 2 * $0) + "\t... 58 more\n" }
  let read = try framesRead(
    frameLines(0..<60),
    causes: copying + [
      frameLines(200..<259) + "\t... 1 more\n", frameLines(300..<301) + "\t... 2 more\n",
      // one with all its lines is whole again
      frameLines(400..<403), frameLines(500..<501) + "\t... 2 more\n",
    ])
  #expect(read.count == 17)
  #expect(read[11].count == 60)
  #expect((3..<60).contains(read[12].count), "the bound cuts the copies of the twelfth cause")
  let expected = try [
    frameLines(200..<259), frameLines(300..<301), frameLines(400..<403),
    frameLines(500..<501) + frameLines(401..<403),
  ].map { try framesRead($0, causes: [])[0] }
  #expect(Array(read[13...]) == expected)
}

/// The same of an exception whose frames `maxFramesPerException` cut, in its own lines or in its copies, and of one whose
/// own `... N more` names more frames than there were to copy.
@Test func aCauseCopiesNoFrameOfAnExceptionCutAtItsMostFrames() throws {
  let one = frameLines(3_000..<3_001)
  let own = try framesRead(one, causes: [])[0]
  let ofOneMore = one + "\t... 1 more\n"
  let ofLines = try framesRead(frameLines(0..<maxFramesPerException + 5), causes: [ofOneMore])
  #expect(ofLines.map(\.count) == [maxFramesPerException, 1])
  #expect(ofLines[1] == own)
  let ofCopies = try framesRead(
    frameLines(0..<maxFramesPerException),
    causes: [one + "\t... \(maxFramesPerException) more\n", ofOneMore])
  #expect(ofCopies.map(\.count) == [maxFramesPerException, maxFramesPerException, 1])
  #expect(ofCopies[2] == own)
  let ofTooMany = try framesRead(
    frameLines(0..<2), causes: [frameLines(10..<12) + "\t... 3 more\n", ofOneMore])
  #expect(ofTooMany.map(\.count) == [2, 2, 1])
  #expect(ofTooMany[2] == own)
}

/// The same of an exception with a line that begins as a frame's and does not read as one, whichever of its lines that is:
/// it has a frame fewer than its trace, and the last ones are not those that a cause's `... N more` counts.
@Test(arguments: [0, 1, 2])
func aCauseCopiesNoFrameOfAnExceptionWithAFrameLineThatDoesNotRead(place: Int) throws {
  let one = frameLines(3_000..<3_001)
  var lines = (0..<2).map { frameLines($0..<$0 + 1) }
  lines.insert("\tat a frame of no kind\n", at: place)
  let read = try framesRead(lines.joined(), causes: [one + "\t... 2 more\n", one])
  #expect(read.map(\.count) == [2, 1, 1])
  #expect(try read[1] == framesRead(one, causes: [])[0])
}

/// Whether a cause copies turns on the exception before it alone, which has all its frames here: a line of the cause's own that
/// does not read is counted, and keeps the cause after it from copying of this one.
@Test func aCauseWithAFrameLineThatDoesNotReadHasTheFramesThatItShares() throws {
  let trace =
    "java.lang.Error\n" + frameLines(0..<3)
    + "Caused by: java.lang.Error\n\tat a frame of no kind\n\t... 2 more\n"
    + "Caused by: java.lang.Error\n" + frameLines(10..<11) + "\t... 1 more\n"
  var budget = WorkBudget(reading: trace.utf8.count)
  let read = try readStackTrace(trace, budget: &budget)
  #expect(try read[1].frames == framesRead(frameLines(1..<3), causes: [])[0])
  #expect(try read[2].frames == framesRead(frameLines(10..<11), causes: [])[0])
  #expect(read.map(\.framesLeftOut) == [0, 1, 1])
}

/// A line that begins as a frame's and does not read as one is a frame of its exception, or of the main thread, all the same.
@Test func aFrameLineThatDoesNotReadIsCounted() throws {
  var budget = WorkBudget(reading: 1 << 20)
  let read = try readStackTrace(
    "java.lang.Error\n" + frameLines(0..<1)
      + "\tat a frame of no kind\nCaused by: java.lang.Error\n"
      + frameLines(1..<2) + "\t... 9 more\n", budget: &budget)
  // the cause's `... 9 more` stands for no more than the two that the exception before it has
  #expect(read.map(\.framesLeftOut) == [1, 2])
  let dump =
    "\"main\" prio=5\n  at a.B.c(B.kt:1)\n  - locked <0x1> (a B)\n  at a frame of no kind\n\n"
    + "\"other\" prio=5\n  at a frame of no kind\n"
  #expect(try readANR(dump, budget: &budget)?.framesLeftOut == 1)
}

/// Where the copies of `... N more` stop is told by the frame lines alone: the same fault with a longer message has the same
/// frames, and so the same group.
@Test func aCausesFramesAreTheSameWhateverTheMessagesOfItsStack() throws {
  /// 60 frames of 65 bytes a line, then 20 causes, each of two frames of its own and the rest of the one before it.
  func frames(ofMessagesOf bytes: Int) throws -> [[SentFrame]] {
    let message = String(repeating: "x", count: bytes)
    let trace =
      "java.lang.Error: \(message)\n" + frameLines(0..<60)
      + (0..<20).map { cause in
        "Caused by: java.lang.Error: \(message)\n"
          + frameLines(100 + 2 * cause..<102 + 2 * cause) + "\t... 58 more\n"
      }.joined()
    var budget = WorkBudget(reading: trace.utf8.count)
    return try readStackTrace(trace, budget: &budget).map(\.frames)
  }
  let short = try frames(ofMessagesOf: 20)
  #expect(short.count == 21)
  // the copies stop within the stack, so that where they do is seen
  #expect(short[1].count == 60)
  let lastCount = try #require(short.last?.count)
  #expect(lastCount < 60)
  #expect(try frames(ofMessagesOf: 120) == short)
}

/// An ANR's dump stands in the batch as base64, where the cut of the batch's JSON sees no mark.
@Test func anANRsRunOfCombiningMarksIsCutAsItIsKept() {
  func dump(_ marks: Int) -> Data {
    Data("\"main\" prio=5\n  at a.x\(String(repeating: "\u{301}", count: marks)).c(B.kt:1)\n".utf8)
  }
  var budget = WorkBudget(reading: 1 << 10)
  #expect(kept(exit(reason: 6, trace: dump(31)), budget: &budget).trace == dump(30))
}

@Test func anANRIsItsDumpsMainThread() throws {
  let read = try readReport(
    .androidExit, body: body(exit(reason: 10, trace: try fixture("android/anr.txt"))))
  #expect(read.outcome == .hang)
  let anr = try #require(read.exceptions.first)
  #expect(anr.type == "ANR")
  #expect(anr.message?.hasPrefix("Input dispatching timed out") == true)
  #expect(
    Array(anr.frames.prefix(4)) == [
      java("java.lang.Thread", "sleep", nil, nil),
      java("java.lang.Thread", "sleep", "Thread.java", 450),
      java("java.lang.Thread", "sleep", "Thread.java", 355),
      java(
        "f40", "run", "r8-map-id-5cb7076925f9237da96d422c5ca8b86b05a41c0103bed12bbbb794f42b022cf5",
        25),
    ])
}

@Test func aNativeCrashIsItsTombstonesCrashingThread() throws {
  let read = try readReport(
    .androidExit, body: body(exit(reason: 5, trace: try fixture("android/tombstone.pb"))))
  #expect(read.outcome == .crash)
  let crash = try #require(read.exceptions.first)
  #expect(crash.type == "SIGSEGV")
  #expect(crash.message == "SEGV_MAPERR")
  #expect(
    crash.frames.first
      == .native(
        SentNativeFrame(
          binary:
            "/data/app/~~qqb-6og7rRr9WjN_xim7RQ==/app.crashcart.e2e-eIQzAcdG0cIpgk_L1b-lbw==/base.apk!libcrasher.so",
          debugID: DebugID(kind: .elf, id: "ebd996d6f8168c0919d9d8c41867b9bf28f72a65"),
          offset: 0x66a, isReturnAddress: false, function: nil)))
  let lost = try readReport(.androidExit, body: body(exit(reason: 5)))
  #expect(lost.outcome == .crash)
  #expect(lost.exceptions == [SentException(type: "REASON_CRASH_NATIVE", message: nil, frames: [])])
  #expect(lost.unreadTrace == .noTombstone)
  let cut = try readReport(
    .androidExit, body: body(exit(reason: 5, trace: try fixture("android/tombstone.pb").prefix(40)))
  )
  #expect(cut.exceptions == lost.exceptions)
  #expect(cut.unreadTrace == .notATombstone)
}

/// No symbol file answers an id that no build gives: the frame stands as that of a binary without one, and the id is counted.
@Test func aTombstonesBuildIDThatIsNoHexDigitsIsLeftOutAndCounted() throws {
  func readFrames(buildID: String) throws -> (ids: [DebugID?], leftOut: Int) {
    let trace = Data(Crafted.tombstone(at: [0x10, 0x20], buildID: buildID))
    let read = try readReport(.androidExit, body: body(exit(reason: 5, trace: trace)))
    let ids = try #require(read.exceptions.first).frames.map { frame -> DebugID? in
      guard case .native(let native) = frame else { return nil }
      return native.debugID
    }
    return (ids, read.debugIDsLeftOut)
  }
  let sound = try readFrames(buildID: "0a1b")
  #expect(sound.ids == Array(repeating: DebugID(kind: .elf, id: "0a1b"), count: 2))
  #expect(sound.leftOut == 0)
  let crafted = try readFrames(buildID: "not hex")
  #expect(crafted.ids == [nil, nil])
  #expect(crafted.leftOut == 2)
}

/// A native crash's trace that is no tombstone is not stored, as it may hold the process's logs and memory, which a
/// kept tombstone leaves out: the kept record says why, and reads as the trace it came with did.
@Test func aNativeCrashsTraceThatIsNoTombstoneIsLeftOutAndSaysWhy() throws {
  let cut = exit(reason: 5, trace: try fixture("android/tombstone.pb").prefix(40))
  var budget = WorkBudget(reading: 40)
  let keptCut = kept(cut, budget: &budget)
  #expect(keptCut.trace == nil)
  #expect(keptCut.traceLeftOut == .notATombstone)
  #expect(try readReport(.androidExit, body: body(keptCut)).unreadTrace == .notATombstone)
  let dump = exit(reason: 6, trace: Data("----- pid 4243 at 2026-01-01 -----\n".utf8))
  #expect(kept(dump, budget: &budget) == dump)
}

@Test func aKillIsACrashedSessionOnlyWhenTheUserCouldSeeIt() throws {
  let cases: [(AndroidExit, Outcome)] = [
    (exit(reason: 3, importance: 100), .visibleKill),
    (exit(reason: 3, importance: 400), .other),
    (exit(reason: 17, importance: 200), .visibleKill),
    (exit(reason: 2, status: 9, importance: 100), .visibleKill),
    (exit(reason: 2, status: 15, importance: 100), .other),
    (exit(reason: 10, importance: 100), .other),
    (exit(reason: 4), .crash),
    (exit(reason: 6), .hang),
  ]
  for (exit, outcome) in cases {
    #expect(try readReport(.androidExit, body: body(exit)).outcome == outcome, "\(exit.reason)")
  }
}

@Test func aDiagnosticIsItsAttributedThread() throws {
  let read = try readReport(.metricKitDiagnostic, body: fixture("ios/crash-diagnostic.json"))
  #expect(read.outcome == .crash)
  let crash = try #require(read.exceptions.first)
  #expect(crash.type == "EXC_BAD_ACCESS")
  #expect(crash.message == "SIGSEGV")
  #expect(crash.frames.count == 17)
  #expect(
    crash.frames.first
      == .native(
        SentNativeFrame(
          binary: "MXProbe",
          debugID: DebugID(kind: .machO, id: "3aa44474-dc71-3f3c-aded-94c8db9fbbbb"),
          offset: 17_996, isReturnAddress: false, function: nil)))
  #expect(
    crash.frames.dropFirst().allSatisfy {
      if case .native(let frame) = $0 { frame.isReturnAddress } else { false }
    })
}

@Test func aBodyThatIsNoExitRecordIsUnresolved() {
  #expect(throws: Unresolved.notAnExitRecord) {
    try readReport(.androidExit, body: Data(#"{"type":"log"}"#.utf8))
  }
}

@Test func aPayloadThatIsNoneIsUnresolved() throws {
  #expect(throws: Unresolved.notAMetricKitPayload) {
    try readReport(.metricKitDiagnostic, body: Data("[1]".utf8))
  }
  #expect(try readReport(.metricKitDiagnostic, body: Data("{}".utf8)).outcome == .other)
  // which its decoder reads, and whose marks nothing cut
  let utf16 = try #require("{}".data(using: .utf16LittleEndian))
  #expect(throws: Unresolved.notAMetricKitPayload) {
    try readReport(.metricKitDiagnostic, body: utf16)
  }
}

private func readPayload(_ json: String) throws(Unresolved) -> SentException? {
  try readReport(.metricKitDiagnostic, body: Data(json.utf8)).exceptions.first
}

private func frame(offset: UInt64, isReturnAddress: Bool = false) -> SentFrame {
  .native(
    SentNativeFrame(
      binary: "App", debugID: nil, offset: offset, isReturnAddress: isReturnAddress, function: nil))
}

/// Foundation's decoder would end the process at the last of these.
private let numbersNoFieldHolds = [
  "1.5", "18446744073709551616", "1e400", Crafted.numberThatEndsADecoder,
]

/// A payload's numbers are read each as it was written, up to the last that its field has room for.
@Test func aPayloadsNumberIsReadAsItWasWritten() throws {
  let read = try #require(
    try readPayload(
      Crafted.metricKitPayload(
        frames: 1, offset: "18446744073709551615", exceptionType: "1e1",
        signal: "-9223372036854775808")))
  #expect(read.type == "EXC_CRASH")
  #expect(read.message == "-9223372036854775808")
  #expect(read.frames == [frame(offset: .max)])
  let odd = try readPayload(Crafted.metricKitPayload(frames: 1, offset: "9007199254740993"))
  #expect(odd?.frames == [frame(offset: 9_007_199_254_740_993)])
  // a fraction past the digits that a Decimal holds is not seen
  let fraction = "1." + String(repeating: "0", count: 38) + "1"
  let whole = try readPayload(Crafted.metricKitPayload(frames: 1, offset: fraction))
  #expect(whole?.frames == [frame(offset: 1)])
}

/// A crash is told without its signal, its exception's type or another thread, where the payload has one that cannot be
/// read, and says which of the first two it was.
@Test(arguments: numbersNoFieldHolds + ["-9223372036854775809", #""11""#])
func aFieldThatCannotBeReadIsLostAlone(_ number: String) throws {
  let noSignal = try readPayload(Crafted.metricKitPayload(frames: 1, signal: number))
  #expect(noSignal?.type == "EXC_BAD_ACCESS")
  #expect(noSignal?.message == "signal not read")
  #expect(noSignal?.frames == [frame(offset: 1)])
  let noType = try readPayload(Crafted.metricKitPayload(frames: 1, exceptionType: number))
  #expect(noType?.type == "crash")
  #expect(noType?.message == "exceptionType not read: SIGSEGV")
  #expect(noType?.frames == [frame(offset: 1)])
  let otherThread =
    #"{"callStackRootFrames":[{"binaryName":"App","offsetIntoBinaryTextSegment":\#(number)}]},"#
  let read = try readPayload(
    Crafted.metricKitPayload(frames: 1).replacing(
      #""callStacks":["#, with: #""callStacks":["# + otherThread))
  #expect(read?.message == "SIGSEGV")
  #expect(read?.frames == [frame(offset: 1)])
}

/// The frames of the thread that crashed are what a crash is told by.
@Test(arguments: numbersNoFieldHolds + ["-1"])
func aPayloadWhoseCrashedThreadCannotBeReadIsUnread(_ number: String) {
  #expect(throws: Unresolved.notAMetricKitPayload) {
    try readPayload(Crafted.metricKitPayload(frames: 1, offset: number))
  }
}

/// Ingest stored it under the release that sent it, whose crash it may not be.
@Test func aCrashWhoseReleaseCannotBeReadIsNoCrash() throws {
  func crash(version: String) -> Data {
    Data(
      #"{"crashDiagnostics":[{"diagnosticMetaData":{"signal":11,"appVersion":\#(version),"appBuildVersion":"7"}},7]}"#
        .utf8)
  }
  let read = try readReport(.metricKitDiagnostic, body: crash(version: #""1.0""#))
  #expect(read.exceptions.first?.message == "SIGSEGV")
  #expect(throws: Unresolved.notAMetricKitPayload) {
    try readReport(.metricKitDiagnostic, body: crash(version: "1.0"))
  }
}

/// What the decoder holds of a payload is drawn, and the budget of a payload has it: the longest that a batch can bring is
/// read as the shortest is, the worker holding what it takes for one report at a time.
@Test func thePayloadOfAWholeBatchIsRead() throws {
  func payload(of count: Int) -> Data {
    let (head, tail) = (#"{"crashDiagnostics":[{}],"padding":""#, #""}"#)
    return Data(
      (head + String(repeating: "a", count: count - head.utf8.count - tail.utf8.count) + tail).utf8)
  }
  #expect(
    try readReport(.metricKitDiagnostic, body: payload(of: batchLimitBytes)).outcome == .crash)
  let short = payload(of: 100)
  var budget = WorkBudget(bytes: 100 * bytesPerJSONByteDecoded - 1, steps: maxSteps)
  #expect(throws: Unresolved.tooMuchWork) {
    try Reports.read(.metricKitDiagnostic, body: short, budget: &budget)
  }
}

private let innermost = #"{"binaryName":"App","offsetIntoBinaryTextSegment":1}"#

/// A crash's stack is one path: what stands after a frame's first subFrame is not read, so one there that cannot be read
/// loses nothing.
@Test func aFramesFirstSubFrameAloneIsRead() throws {
  let read = try readPayload(
    Crafted.metricKitPayload(frames: 2).replacing(
      #""subFrames":[\#(innermost)]"#, with: #""subFrames":[\#(innermost),{}]"#))
  #expect(read?.frames == [frame(offset: 1), frame(offset: 1, isReturnAddress: true)])
}

@Test func aStacksFirstRootAloneIsRead() throws {
  let read = try readPayload(
    Crafted.metricKitPayload(frames: 1).replacing(
      #""callStackRootFrames":[\#(innermost)]"#, with: #""callStackRootFrames":[\#(innermost),{}]"#)
  )
  #expect(read?.frames == [frame(offset: 1)])
}

/// JSONDecoder refuses JSON nested past 512 levels; the thread's first frame is 8 down and each further one 2. The deepest
/// it takes is read on 512 KiB of stack, what a thread of Swift's concurrency has on macOS; one of Linux's has 8 MiB.
@Test func theDeepestPayloadTheDecoderTakesIsReadOnTheLeastStackOfAThread() async {
  func frames(_ count: Int) async -> Result<Int?, Unresolved> {
    let body = Data(Crafted.metricKitPayload(frames: count).utf8)
    return await withCheckedContinuation { continuation in
      let thread = Thread {
        continuation.resume(
          returning: Result { () throws(Unresolved) in
            try readReport(.metricKitDiagnostic, body: body).exceptions.first?.frames.count
          })
      }
      thread.stackSize = 512 << 10
      thread.start()
    }
  }
  let deepest = (512 - 8) / 2 + 1
  #expect(await frames(deepest) == .success(deepest))
  for deeper in [deepest + 1, 100_000] {
    #expect(await frames(deeper) == .failure(.notAMetricKitPayload))
  }
}

@Test func aBodyCostingMoreThanItsBudgetIsUnresolved() throws {
  let sent = try body(exit(reason: 4, javaStackTrace: stack))
  var budget = WorkBudget(bytes: 0, steps: 3)
  #expect(throws: Unresolved.tooMuchWork) {
    try Reports.read(.androidExit, body: sent, budget: &budget)
  }
}

/// A loop that opens with a draw ends whatever its count comes to: a count of 0 draws a step too.
@Test func aDrawOfNoStepsStillDrawsOne() throws {
  var budget = WorkBudget(bytes: 0, steps: 2)
  let none = 0
  try budget.step(none)
  try budget.step(0 * 1)
  #expect(budget.stepsSpent == 2)
  #expect(throws: TooMuchWork(resource: .steps, limit: 2)) { try budget.step(none) }
  var counted = WorkBudget(bytes: 0, steps: 9)
  try counted.step(7)
  #expect(counted.stepsSpent == 7)
}

@Test func aLoggedErrorIsOneExceptionOfItsSeverityWhoseFramesAreItsSite() throws {
  let swift = LoggedError(
    atMilliseconds: 1, severity: .fatal, message: "no profile", count: 1,
    site: .swift(SourceFrame(fileID: "Shop/Profile.swift", function: "load()", line: 9)))
  let read = try readReport(.loggedError, body: try JSONEncoder().encode(swift))
  #expect(read.outcome == .loggedError)
  #expect(read.exceptions.map(\.type) == ["fatal"])
  #expect(read.exceptions.map(\.message) == ["no profile"])
  #expect(
    read.exceptions.flatMap(\.frames)
      == [.source(SourceFrame(fileID: "Shop/Profile.swift", function: "load()", line: 9))])
  let jvm = LoggedError(
    atMilliseconds: 1, severity: .error, message: "x", count: 1,
    site: .jvm(
      (0..<3).map { (index: Int) in
        LoggedError.JVMFrame(
          className: "a.b", method: "m\(index)", file: "r8-map-id-d4", line: index)
      }))
  let frames = try readReport(.loggedError, body: try JSONEncoder().encode(jvm)).exceptions
    .flatMap(\.frames)
  #expect(frames.count == 3)
  #expect(
    frames.first
      == .java(SentJavaFrame(className: "a.b", method: "m0", file: "r8-map-id-d4", line: 0)))
  #expect(throws: Unresolved.notALoggedError) {
    try readReport(.loggedError, body: Data("{}".utf8))
  }
}
