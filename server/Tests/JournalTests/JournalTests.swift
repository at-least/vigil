import Foundation
import Logging
import Testing
import VigilWire

@testable import Journal

struct Port: CustomStringConvertible {
  var description: String { "9003" }
}

@Test func aRecordsMetadataIsAJSONObjectByItsCases() throws {
  let metadata: Logger.Metadata = [
    "id": .string("7"), "port": .stringConvertible(Port()),
    "hosts": .array([.string("a"), .string("b")]), "nested": .dictionary(["z": "1", "a": "2"]),
  ]
  let record = Record(msg: "Server started", label: "hummingbird", metadata: MetadataJSON(metadata))
  let line = String(
    decoding: try OneRPCWire.json(
      of: Stamped(event: record, time: Date(timeIntervalSince1970: 0), level: "notice"),
      nameOfTheWhole: "the line"),
    as: UTF8.self)
  #expect(
    line == #"{"label":"hummingbird","level":"notice","metadata":{"hosts":["a","b"],"id":"7","#
      + #""nested":{"a":"2","z":"1"},"port":"9003"},"msg":"Server started","time":"1970-01-01T00:00:00.000Z"}"#
  )
}

struct Stuck: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "worker: stopped"
}

@Test func anEventIsStampedWithItsOwnLevel() throws {
  let line = String(
    decoding: try OneRPCWire.json(
      of: stamped(Stuck(), time: Date(timeIntervalSince1970: 0)), nameOfTheWhole: "the line"),
    as: UTF8.self)
  #expect(line == #"{"level":"error","msg":"worker: stopped","time":"1970-01-01T00:00:00.000Z"}"#)
}

struct Long: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "releases: registered"
  var version: String
  var names: [String] = []
  var commits: Int64 = 9_007_199_254_740_993
}

/// The line in place of one that is not encoded.
private struct NotEncoded: Decodable {
  var level: String
  var msg: String
  var time: String
  var event: String
  var error: String
}

/// A library's metadata has its own keys, of which `OneRPCWire.json` refuses one: its error tells what, and no field.
@Test func aLibrarysKeyThatNoJSONIsWrittenWithIsALineThatNamesItsEvent() throws {
  let key = "a" + String(repeating: "\u{301}", count: 31)
  let record = Record(
    msg: "Server started", label: "hummingbird", metadata: MetadataJSON([key: "x"]))
  let bytes = writtenOrWhyNot(
    Stamped(event: record, time: Date(timeIntervalSince1970: 0), level: "notice"))
  let line = try JSONDecoder().decode(NotEncoded.self, from: bytes)
  #expect(line.msg == "journal: line not encoded")
  #expect(line.event == "Server started")
  #expect(line.error == "the line: a key with more than 30 combining marks in a row")
}

/// The error names the field, which nothing else in the journal would tell.
@Test func anEventThatJSONDoesNotHoldIsALineThatNamesItAndTheField() throws {
  struct Rated: JournalEvent {
    enum Message: String, Encodable {
      case symbolicated = "worker: symbolicated"
    }
    struct Rates: Encodable {
      var before = Double.nan
    }
    var level: JournalLevel { .info }
    var msg = Message.symbolicated
    var rates = Rates()
  }
  let bytes = writtenOrWhyNot(stamped(Rated(), time: Date(timeIntervalSince1970: 0)))
  #expect(bytes.last == UInt8(ascii: "\n"))
  let line = try JSONDecoder().decode(NotEncoded.self, from: bytes)
  #expect(line.level == "error")
  #expect(line.msg == "journal: line not encoded")
  #expect(line.time == "1970-01-01T00:00:00.000Z")
  #expect(line.event == "worker: symbolicated")
  #expect(line.error.contains("rates.before"), "\(line.error)")
}

/// A terminal that prints the journal acts on C1 controls and on direction marks as on an escape, whichever key they are in.
@Test func aLineHoldsNoCharacterThatATerminalActsOn() throws {
  let line = Long(version: "a\u{9B}2J\u{202E}b\u{1B}[0m\u{85}é\tc", names: ["\u{2028}"])
  let bytes = try written(stamped(line, time: Date(timeIntervalSince1970: 0)))
  #expect(
    String(decoding: bytes, as: UTF8.self)
      == #"{"commits":9007199254740993,"level":"info","msg":"releases: registered","names":["?"],"time":"1970-01-01T00:00:00.000Z","version":"a?2J?b?[0m?é\tc"}"#
      + "\n")
}

/// In a line of any length, as whoever calls has a line written for each call.
@Test func aCallersTextIsCutInAShortLineToo() throws {
  func inALine(_ text: String) throws -> String {
    struct Line: JournalEvent {
      var level: JournalLevel { .info }
      var msg = "releases: registered"
      var version: CallersText
      var error: String
    }
    let vigils = String(repeating: "v", count: maxCutTextBytes + 1)
    let line = String(
      decoding: try written(
        stamped(
          Line(version: CallersText(text), error: vigils), time: Date(timeIntervalSince1970: 0))),
      as: UTF8.self)
    #expect(line.contains(vigils), "vigil's own text is whole in a line that is not long")
    return try #require(line.firstMatch(of: /"version":"([^"]*)"/).map { String($0.output.1) })
  }
  let most = String(repeating: "a", count: maxCutTextBytes)
  #expect(try inALine(most) == most)
  #expect(
    try inALine(most + "bc") == most.dropLast("…+514 bytes".utf8.count) + "…+15 bytes")
}

/// A long line's cut leaves a caller's text as it was cut first, or it would say that few bytes were lost where thousands were.
@Test func aCallersTextInALongLineSaysHowManyOfItsOwnBytesItLost() throws {
  struct Line: JournalEvent {
    var level: JournalLevel { .info }
    var msg = "releases: registered"
    var version: CallersText
    var error: String
  }
  let line = Line(
    version: CallersText(String(repeating: "a", count: 3_900)),
    error: String(repeating: "v", count: longLineBytes))
  let said = String(
    decoding: try written(stamped(line, time: Date(timeIntervalSince1970: 0))), as: UTF8.self)
  let version = try #require(said.firstMatch(of: /"version":"(a*)…\+(\d+) bytes"/), "\(said)")
  let lost = try #require(Int(version.output.2))
  #expect(version.output.1.utf8.count + lost == 3_900)
  // the line's own cut took place: of its other text too
  #expect(!said.contains(line.error))
}

@Test func aLongLineHasItsTextsCutAndIsStillALine() throws {
  func fitted(_ line: Long) throws -> Data {
    try withinALine(
      OneRPCWire.json(
        of: stamped(line, time: Date(timeIntervalSince1970: 0)), nameOfTheWhole: "the line"))
  }
  let short = Long(version: "1.0")
  #expect(
    try fitted(short)
      == OneRPCWire.json(
        of: stamped(short, time: Date(timeIntervalSince1970: 0)), nameOfTheWhole: "the line"))

  // as long as a line may be with each text whole, its newline among them, and a byte more
  let bare = try fitted(Long(version: "")).count
  let whole = Long(version: String(repeating: "a", count: longLineBytes - 1 - bare))
  #expect(try fitted(whole).count == longLineBytes - 1)
  let cut = try fitted(Long(version: whole.version + "a"))
  #expect(cut.count <= bare + maxCutTextBytes, "\(cut.count)")

  // past what is cut by its texts alone: a list of short ones and a number are kept whole
  let listed = Long(version: "1.0", names: Array(repeating: "name", count: 2_000))
  #expect(
    try fitted(listed)
      == OneRPCWire.json(
        of: stamped(listed, time: Date(timeIntervalSince1970: 0)), nameOfTheWhole: "the line"))

  // a character of two bytes on the cut's place
  let long = try fitted(Long(version: "a" + String(repeating: "é", count: 2 << 20), names: ["b"]))
  #expect(
    String(decoding: long, as: UTF8.self)
      == #"{"commits":9007199254740993,"level":"info","msg":"releases: registered","names":["b"],"time":"1970-01-01T00:00:00.000Z","version":"a"#
      + String(repeating: "é", count: 247) + "…+\(2 * ((2 << 20) - 247)) bytes\"}")

  let many = Long(version: "1.0", names: Array(repeating: "name", count: 10_000))
  let uncut = try OneRPCWire.json(
    of: stamped(many, time: Date(timeIntervalSince1970: 0)), nameOfTheWhole: "the line")
  #expect(
    String(decoding: try fitted(many), as: UTF8.self)
      == #"{"level":"info","line_bytes":\#(uncut.count),"msg":"releases: registered","time":"1970-01-01T00:00:00.000Z"}"#
  )
}

/// Lines past what a pipe takes at once, from as many threads: none is written into another's midst. The reader begins
/// once every writer has begun, so each of them waits for room with its line half written, or for its turn.
@Test func linesWrittenAtOnceEachStayWhole() async throws {
  let pipe = Pipe()
  let letters = Array("abcdefgh".utf8)
  let length = 300_000
  let begun = DispatchSemaphore(value: 0)
  for letter in letters {
    Thread.detachNewThread {
      begun.signal()
      writeOrDrop(
        Data(repeating: letter, count: length) + [UInt8(ascii: "\n")],
        to: pipe.fileHandleForWriting)
    }
  }
  let read = await withCheckedContinuation { continuation in
    Thread.detachNewThread {
      for _ in letters {
        begun.wait()
      }
      var read = Data()
      while read.count < letters.count * (length + 1) {
        read += pipe.fileHandleForReading.availableData
      }
      continuation.resume(returning: read)
    }
  }
  let lines = read.split(separator: UInt8(ascii: "\n"))
  let whole = lines.filter { line in line.count == length && line.allSatisfy { $0 == line.first } }
  #expect(whole.count == letters.count, "\(whole.count) of \(lines.count) lines are whole")
  #expect(Set(whole.compactMap(\.first)).count == letters.count)
}

/// What a test's watcher saw, shared with the watcher's task.
private actor Calls {
  var count = 0
  func add() { count += 1 }
}

/// What the watcher's task holds for as long as it runs.
private final class HeldByTheWatcher: Sendable {}

/// How often `saying` said that `work`, which is given what counts it, ran past `limit`: counted once its watcher has ended,
/// after which nothing is said.
private func timesSaid(after limit: Duration, while work: (Calls) async -> Void) async throws -> Int
{
  let calls = Calls()
  weak var watcher: HeldByTheWatcher?
  do {
    let held = HeldByTheWatcher()
    watcher = held
    let say = { @Sendable in
      _ = held
      await calls.add()
    }
    await saying(after: limit, say, while: { await work(calls) })
  }
  while watcher != nil {
    try await Task.sleep(for: .milliseconds(10))
  }
  return await calls.count
}

/// The slow work returns once it was said and no sooner, and the quick one an hour before its limit, whose watcher ends with
/// it: how fast the machine is changes neither.
@Test(.timeLimit(.minutes(10)))
func workThatRunsLongIsSaidOnceWhileItRunsAndQuickWorkNever() async throws {
  let slow = try await timesSaid(after: .milliseconds(50)) { calls in
    while await calls.count == 0, !Task.isCancelled {
      try? await Task.sleep(for: .milliseconds(10))
    }
  }
  #expect(slow == 1)
  let quick = try await timesSaid(after: .seconds(3_600)) { _ in }
  #expect(quick == 0)
}
