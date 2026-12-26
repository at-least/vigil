import Foundation
import Testing
import VigilWire

@testable import VigilSDK

/// Every operation of a launch that ends reaches vigil, once, whatever its outcome and however many a batch holds, the one of
/// an `ok` that has no kinds too.
@Test(.ownFolder) func everyOperationThatEndsIsSentOnce() async throws {
  let device = Device()
  let recorder = try device.recorder()
  recorder.start()
  let outcomes: [Vigil.Outcome] = [
    .ok, .ok(Declined.noStock), .refused(Declined.card), .failed(Declined.card),
  ]
  for n in 0..<220 { recorder.begin("operation \(n)").end(outcomes[n % 4]) }
  await recorder.tickNow()
  await recorder.tickNow()
  let sent = device.sent.operations
  #expect(sent.map(\.name) == (0..<220).map { "operation \($0)" })
  #expect(Set(sent.map(\.spanID)).count == 220)
  #expect(sent.prefix(4).map(\.outcome) == [.ok, .ok, .refused, .failed])
  #expect(sent.prefix(4).map(\.word) == [nil, "noStock", "card", "card"])
  #expect(device.sent.map(\.records.count).max() == BatchQueue.maxRecordsPerBatch)
}

/// An operation's record is its header's trace and span, its start by the wall clock and its duration by the monotonic one.
@Test(.ownFolder) func anOperationsHeaderSaysThatItIsSent() async throws {
  let device = Device()
  let uptime = Clock()
  let recorder = try device.recorder(elapsedMs: { milliseconds(uptime.now) })
  recorder.start()
  let operation = recorder.begin("checkout")
  // the device's date set back a day meanwhile
  device.clock.now -= 24 * 60 * 60
  uptime.now += 1.5
  operation.end()
  await recorder.tickNow()
  let sent = try #require(device.sent.operations.first)
  #expect(operation.traceparent == "00-\(sent.traceID)-\(sent.spanID)-01")
  #expect(operation.traceparent.wholeMatch(of: /00-[0-9a-f]{32}-[0-9a-f]{16}-01/) != nil)
  #expect(sent.start == Date(timeIntervalSince1970: 1_000))
  #expect(sent.durationMicroseconds == 1_500_000)
  #expect(Vigil.Operation.unrecorded().traceparent.hasSuffix("-01"))
}

/// The file of the operations that run holds those alone, however many ended.
@Test(.ownFolder) func theFileOfTheRunningHoldsThoseRunningAlone() async throws {
  let dir = try temporaryDirectory()
  let recorder = try Device().recorder(dir: dir)
  recorder.start()
  for n in 0..<50 { recorder.begin("ended \(n)").end() }
  let last = recorder.begin("runs")
  await recorder.settle()
  let file = dir.appending(path: "operations.running")
  #expect(try Data(contentsOf: file).count(where: { $0 == newline }) == 1)
  last.end()
  await recorder.settle()
  #expect(!FileManager.default.fileExists(atPath: file.path))
}

/// An operation that its launch never ended is sent by the next one as failed, `not_ended`, under the launch that began it,
/// with the lines of that launch and lasting to the last of them; and once.
@Test(.ownFolder) func anOperationNotEndedIsAFailureAtTheNextStart() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let older = try device.recorder(dir: dir, version: "2.0")
  older.start()
  older.log(.info, "of an older launch", site: site)
  await older.settle()
  let killed = try device.recorder(dir: dir, version: "2.1")
  killed.start()
  _ = killed.begin("checkout")
  device.clock.now += 2
  killed.log(.info, "opened the cart", site: site)
  await killed.settle()
  for version in ["2.2", "2.3"] {
    let next = try device.recorder(dir: dir, version: version)
    next.start()
    await next.tickNow()
  }
  let sent = device.sent.withRecords
  #expect(sent.map(\.launch.version) == ["2.1"])
  let operation = try #require(sent.operations.first)
  #expect(operation.name == "checkout")
  #expect(operation.outcome == .failed)
  #expect(operation.word == "not_ended")
  #expect(operation.durationMicroseconds == 2_000_000)
  #expect(operation.before.messages == ["opened the cart"])
  #expect(sent.operations.count == 1)
}

/// A launch whose disk failed before its queue opened leaves the operations the launch before never ended to the next.
@Test(.ownFolder) func aLaunchStoppedBeforeItsQueueOpenedLeavesTheNotEndedToTheNext() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let killed = try device.recorder(dir: dir)
  killed.start()
  _ = killed.begin("checkout")
  await killed.settle()
  let stopped = try device.recorder(dir: dir)
  stopped.stop(CocoaError(.fileWriteOutOfSpace))
  await stopped.settle()
  let next = try device.recorder(dir: dir)
  next.start()
  await next.settle()
  #expect(device.sent.operations.map(\.word) == ["not_ended"])
}

/// An operation with no name, and one whose word is empty, are no records, as vigil refuses them: a line on the device says so.
@Test(.ownFolder) func anEmptyNameAndAnEmptyWordAreRefusedInALine() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  recorder.begin("").end()
  let empty = AnyWord(word: "")
  for outcome in [Vigil.Outcome.ok(empty), .refused(empty), .failed(empty)] {
    recorder.begin("checkout").end(outcome)
  }
  await recorder.tickNow()
  #expect(device.sent.withRecords == [])
  let refused = "vigil.operation status=refused reason="
  #expect(
    try kept(in: dir) == [refused + "empty_name"]
      + Array(repeating: refused + "empty_word", count: 3))
  #expect(
    !FileManager.default.fileExists(atPath: dir.appending(path: "operations.running").path))
}

/// A name and a word are cut to what vigil takes, and one begun while as many run as may is refused, in a line and counted.
@Test(.ownFolder) func anOperationIsCutToWhatVigilTakesAndItsRunningOnesAreBounded() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  let long = String(repeating: "購", count: 100)
  recorder.begin(long).end(.failed(AnyWord(word: long)))
  await recorder.tickNow()
  let cut = String(repeating: "購", count: 42)
  let sent = try #require(device.sent.operations.first)
  #expect(sent.name == cut)
  #expect(sent.word == cut)
  let running = (0..<Recorder.maxRunningOperations).map { recorder.begin("runs \($0)") }
  recorder.begin("one too many").end()
  for operation in running { operation.end() }
  await recorder.tickNow()
  await recorder.tickNow()
  #expect(device.sent.operations.count == 1 + Recorder.maxRunningOperations)
  #expect(device.sent.dropped == ["records 1"])
  #expect(
    try kept(in: dir) == [
      "vigil.operation status=refused reason=too_many_running running=100"
    ])
}

/// An enum of the app's Strings is a `Word` by its raw values.
@Test func anEnumOfStringsIsAWordByItsRawValues() {
  #expect(Declined.noStock.word == "noStock")
}

/// A line's attributes are the first ones by key, each cut to what vigil takes.
@Test func attributesAreTheFirstByKeyCutToWhatVigilTakes() {
  // keys apart within their first bytes, given last first: those kept are the first by key
  let apart = Dictionary(
    uniqueKeysWithValues: (1...40).reversed().map { ("k" + zeroPadded($0, to: 2), "v") })
  #expect(attributes(of: apart).map(\.key) == (1...32).map { "k" + zeroPadded($0, to: 2) })
  #expect(
    attributes(of: ["\u{1F600}": "a", "\u{FFFD}": "b"]).map(\.key) == ["\u{FFFD}", "\u{1F600}"],
    "by scalar: U+1F600 after U+FFFD")
  #expect(
    attributes(of: ["f": "a", "e\u{0301}": "b"]).map(\.key) == ["e\u{0301}", "f"],
    "unnormalized: e and a combining acute before f, as their scalars are, where é is after")
  let cut = attributes(
    of: [String(repeating: "k", count: 200): String(repeating: "v", count: 2_000)])
  #expect(cut.map(\.key.utf8.count) == [128])
  #expect(cut.map(\.value) == [bounded(String(repeating: "v", count: 2_000), to: 1_024)])
}

/// What this SDK cuts of a text ends as what vigil cuts of one, to the byte: sdk/testdata/cuts.json, which Python wrote
/// apart from every SDK and from vigil, whose own test reads it too.
@Test func aCutTextSaysHowManyOfItsBytesWent() throws {
  struct Vectors: Decodable {
    struct Case: Decodable {
      var text: String
      var limit: Int
      var cut: String
    }
    var cases: [Case]
  }
  let file = URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "../../../testdata/cuts.json")
  let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
  #expect(vectors.cases.count >= 9)
  for vector in vectors.cases {
    #expect(Array(bounded(vector.text, to: vector.limit).utf8) == Array(vector.cut.utf8))
  }
}
