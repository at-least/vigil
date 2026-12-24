import Domain
import Foundation
public import Logging
import Synchronization
import VigilWire

/// How much a line asks of whoever reads the journal: a failure of the server's or of what it depends on is `error`,
/// a refusal a client or a person caused `notice`, a decision or a stored thing `info`.
public enum JournalLevel: String, Sendable {
  case info, notice, warning, error
}

/// What a line says beside its `time` and `level`. `msg` is the words that whoever reads the journal looks for: a text, or an
/// enum of texts.
public protocol JournalWords: Encodable {
  associatedtype Message: Encodable
  var msg: Message { get }
}

/// One of the server's own lines: its type says its level, so no failure is written as `info` by leaving a level out.
public protocol JournalEvent: JournalWords {
  var level: JournalLevel { get }
}

/// Writes one JSON line to stdout, which systemd's journal keeps: each refusal and decision is one, so a run can be
/// explained from the journal. Every line has `time` and `level` beside the event's own keys, `msg` among them.
public func journal(_ line: some JournalEvent) {
  write(stamped(line, time: Date()))
}

func stamped<Event: JournalEvent>(_ line: Event, time: Date) -> Stamped<Event> {
  Stamped(event: line, time: time, level: line.level.rawValue)
}

/// The libraries' log records (Hummingbird's, NIO's), as journal lines: `LoggingSystem.bootstrap` takes it once, at
/// the entry.
public struct JournalLogHandler: LogHandler {
  public let label: String
  public var logLevel: Logger.Level
  public var metadata: Logger.Metadata = [:]

  public init(label: String, logLevel: Logger.Level) {
    self.label = label
    self.logLevel = logLevel
  }

  public subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  public func log(event: LogEvent) {
    let merged = metadata.merging(event.metadata ?? [:]) { _, record in record }
    write(
      Stamped(
        event: Record(
          msg: event.message.description, label: label, metadata: MetadataJSON(merged)),
        time: Date(), level: event.level.rawValue))
  }
}

/// A library's record: its message is the line's `msg`.
struct Record: JournalWords {
  var msg: String
  var label: String
  var metadata: MetadataJSON
}

/// Logger.MetadataValue as JSON: a string, a value's description, an array or an object, keys sorted by the encoder.
enum MetadataJSON: Encodable {
  case string(String)
  case array([MetadataJSON])
  case object([(key: String, value: MetadataJSON)])

  init(_ metadata: Logger.Metadata) {
    self = .object(metadata.map { (key: $0.key, value: MetadataJSON($0.value)) })
  }

  init(_ value: Logger.MetadataValue) {
    switch value {
    case .string(let text): self = .string(text)
    case .stringConvertible(let convertible): self = .string(convertible.description)
    case .array(let values): self = .array(values.map(MetadataJSON.init))
    case .dictionary(let metadata): self.init(metadata)
    }
  }

  func encode(to encoder: any Encoder) throws {
    switch self {
    case .string(let text):
      var container = encoder.singleValueContainer()
      try container.encode(text)
    case .array(let values):
      var container = encoder.unkeyedContainer()
      for value in values {
        try container.encode(value)
      }
    case .object(let pairs):
      var container = encoder.container(keyedBy: Key.self)
      for pair in pairs {
        try container.encode(pair.value, forKey: Key(pair.key))
      }
    }
  }

  struct Key: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ key: String) { stringValue = key }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }
}

/// An event with the keys every line has, written into the event's own object.
struct Stamped<Event: JournalWords>: Encodable {
  var event: Event
  var time: Date
  var level: String

  enum Keys: String, CodingKey {
    case time, level
  }

  func encode(to encoder: any Encoder) throws {
    try event.encode(to: encoder)
    var container = encoder.container(keyedBy: Keys.self)
    try container.encode(
      time.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)), forKey: .time)
    try container.encode(level, forKey: .level)
  }
}

/// The most bytes of a line, its newline among them: journald, whose `LineMax=` is this by default, makes two entries of a
/// longer one, neither of them JSON.
let maxLineBytes = 48 << 10

/// The bytes of a line from which its texts are cut, vigil's own too, far under `maxLineBytes`, as the journal's room, which its
/// older lines are deleted for, is the box's. Of vigil's own lines those with a list may be longer, and lose nothing:
/// `worker: symbolicated` names files in texts that are shorter than `maxCutTextBytes` each, and a verdict's findings are
/// numbers. A refusal's `detail` keeps its beginning, which says what was refused.
let longLineBytes = 4 << 10

/// The most bytes of a text that is cut, with the word of how many it lost: of a caller's in any line (`CallersText`), and of
/// each in a line that is past `longLineBytes`.
let maxCutTextBytes = 512

/// A text that whoever calls writes as they like, in a line that they have written as often as they may call: it is cut here,
/// whatever the line's length, as a version of some thousand bytes, sent as often as an app's key allows, would fill the
/// journal by itself.
public struct CallersText: Encodable {
  private let text: String

  public init(_ text: String) {
    self.text = cut(text)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(text)
  }
}

/// `text`, or its beginning and how many bytes it lost, within `maxCutTextBytes` together: what was cut is not cut again, and
/// the number stays that of the text's own bytes.
private func cut(_ text: String) -> String {
  func lost(_ bytes: Int) -> String { "…+\(bytes) bytes" }
  guard text.utf8.count > maxCutTextBytes else { return text }
  // no number of lost bytes has more digits than the text's own; a character in the cut's midst is left out whole
  let most = maxCutTextBytes - lost(text.utf8.count).utf8.count
  var end = text.utf8.index(text.startIndex, offsetBy: most)
  while end.samePosition(in: text.unicodeScalars) == nil {
    end = text.utf8.index(before: end)
  }
  let kept = text[..<end]
  return kept + lost(text.utf8.count - kept.utf8.count)
}

/// A line's JSON as the journal takes it: as it is, or, past `longLineBytes`, with each of its texts cut, which says how
/// many bytes it lost. One of so many texts or numbers that it is past `maxLineBytes` even so keeps its `time`, `level` and
/// `msg`, and says in `line_bytes` how long it was.
func withinALine(_ json: Data) throws -> Data {
  guard json.count >= longLineBytes else { return json }
  let line = cuttingTexts(try JSONSerialization.jsonObject(with: json))
  let cut = try JSONSerialization.data(
    withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes])
  guard cut.count >= maxLineBytes else { return cut }
  // lookup: the line's own keys, each read by its name
  let keys = line as? [String: Any] ?? [:]
  // lookup: written with its keys sorted
  var least: [String: Any] = ["line_bytes": json.count]
  for key in ["time", "level", "msg"] {
    least[key] = keys[key]
  }
  return try JSONSerialization.data(withJSONObject: least, options: [.sortedKeys])
}

// lookup: an object's texts are cut each alone, and it is written with its keys sorted
private func cuttingTexts(_ value: Any) -> Any {
  switch value {
  case let text as String:
    return cut(text)
  case let values as [Any]:
    return values.map(cuttingTexts)
  case let object as [String: Any]:
    return object.mapValues(cuttingTexts)
  default:
    return value
  }
}

/// A line as stdout has it: a terminal that prints the journal acts on no character of it, whichever key a caller's text is in.
func written(_ line: some Encodable) throws -> Data {
  try shownJSON(withinALine(OneRPCWire.json(of: line, nameOfTheWhole: "the line"))) + [
    UInt8(ascii: "\n")
  ]
}

/// A line that `OneRPCWire.json` refuses: the event is lost but for its `msg`. The error names the field of a number that is
/// none, and no field of a library's metadata with a key of more than 30 combining marks in a row or with more than 64
/// levels. Its own values are texts, which always encode.
struct LineNotEncoded<Message: Encodable>: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "journal: line not encoded"
  /// The `msg` of the event that was to be written.
  var event: Message
  var error: String
}

/// `line`'s bytes, or those of the `LineNotEncoded` in its place.
func writtenOrWhyNot(_ line: Stamped<some JournalWords>) -> Data {
  do {
    return try written(line)
  } catch {
    let why = LineNotEncoded(event: line.event.msg, error: String(describing: error))
    do {
      return try written(stamped(why, time: line.time))
    } catch {
      fatalError("a line of texts alone does not encode: \(error)")
    }
  }
}

/// The one writer of stdout's lines.
private func write(_ line: Stamped<some JournalWords>) {
  writeOrDrop(writtenOrWhyNot(line), to: .standardOutput)
}

/// Held while a line is written.
private let line = Mutex(())

/// Writes `bytes` whole, no other task's line in their midst, or drops them where `handle` takes none (a full disk, a reader gone): the journal is the place
/// a failure is said, so there is no place left to say this one, and it must not stop what the line was
/// about. FileHandle's `write(_:)` traps on the same failure.
func writeOrDrop(_ bytes: Data, to handle: FileHandle) {
  line.withLock { _ in
    do {
      try handle.write(contentsOf: bytes)
    } catch {
      // dropped, as the doc comment says
    }
  }
}

/// Runs `work`, and runs `say` once if `work` has not returned `limit` later: from a task of its own, so work that
/// never returns is still said.
public func saying<T>(
  after limit: Duration, _ say: @escaping @Sendable () async -> Void, while work: () async -> T
) async -> T {
  let watcher = Task {
    // cancelled when the work returns in time: the sleep throws and nothing is said
    guard (try? await Task.sleep(for: limit)) != nil else { return }
    await say()
  }
  defer { watcher.cancel() }
  return await work()
}
