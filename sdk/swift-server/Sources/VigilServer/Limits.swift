import Foundation
import VigilServerWire

/// The most bytes a batch holds as it is sent, ingest's limit on a body: one past it is refused and its records lost.
let batchLimitBytes = 5 << 20

/// The bytes of a batch that no record of the queue takes: its id, its clock and its process, whose version and host are of
/// `maxSetUpBytes` at most, each byte of them six where JSON escapes it, and what was dropped and that the process stops.
let batchFieldsBytes = 16 << 10

/// The most bytes of the version and the host a server sets up. A commit's hash has 64 at most and a host's name
/// 255, so one past this is another text, as a file read by mistake is. Both go with every batch: a
/// full one would then be past `batchLimitBytes`, and refused for good.
let maxSetUpBytes = 1_024

/// The most attributes a line keeps, as an app's SDK does.
let maxAttributes = 32

/// The most bytes of an operation's name, of each short text of its row, and of an attribute's key, as an app's SDK does.
let maxNameBytes = 128

/// The most bytes of an attribute's value, as an app's SDK does.
let maxValueBytes = 1_024

/// The most bytes of a line's message: a guess, measured on no server.
let maxMessageBytes = 64 << 10

/// The most lines before an error that go with it, vigil's own number (`maxLinesBeforeOfServer`): it leaves out the others.
let maxLinesBefore = 20

/// The most bytes of those lines as they are sent: past it the oldest are left out. A guess, measured on no server.
let maxBytesBefore = 1 << 20

/// The most bytes of the lines held of the requests that run, for an error of theirs that may come: past it those of the
/// request whose lines are held longest go. A guess, measured on no server.
let maxHeldLineBytes = 16 << 20

/// The errors of one site that a minute sends whole: the further ones go as a count. A guess, measured on no server.
let maxErrorsPerSiteAndMinute = 5

/// The most names of calls that an operation sends, vigil's own number: it leaves out the others.
let maxCallsNamed = 3

/// The most names of calls that an operation tells apart while it runs: those past them are one, `otherCalls`. A guess,
/// measured on no server.
let maxCallNamesPerOperation = 100

/// The name of the calls past those that are told apart.
let otherCalls = "(other)"

/// The most bytes of the records that wait to be sent, as they are sent, the batch on its way among them. With
/// `maxHeldLineBytes` it is what a process holds for vigil at the most, but for the last `maxLinesBefore` lines of the
/// process and the counts of the minute's errors, of which there are as many as the program's code has sites. A guess,
/// measured on no server.
let maxQueueBytes = 48 << 20

/// How often the queue is sent: a guess, measured on no server.
let sendInterval: Duration = .seconds(5)

/// The longest wait after a failed send, which doubles from `sendInterval` with each: a guess, measured on no server.
let maxBackoff: Duration = .seconds(60)

/// How long one request to vigil may take, from its connection to its answer's last byte.
let requestTimeout: Duration = .seconds(10)

/// How long after its start a server that recorded nothing is told which of its set-up's calls are missing: it makes them
/// before it serves.
let bootstrapWait: Duration = .seconds(60)

/// How long nothing is sent until an empty batch goes, by which vigil knows that the process lives: the wire form's number.
let signOfLifeInterval: Duration = .seconds(5 * 60)

/// The longest wait that an answer may name: vigil names no longer one, as it never counts past the day. What stands in
/// front of it may name any.
let maxNamedWait: Duration = .seconds(24 * 60 * 60)

/// The most bytes of an answer's words that a line of the SDK's own holds: a proxy's page is said as it is, cut short. Of
/// bytes, as one Character may be a letter with any number of marks.
let maxReasonBytes = 200

/// How many characters a key has, each a lower-case hex digit: vigil's own `secretLength`.
let keyLength = 64

/// Whether `text` is of the form of a key: no answer's JSON holds one by chance, or writes one with an escape, so
/// `HTTPTransport` finds the key in an answer by its bytes.
func isKey(_ text: String) -> Bool {
  text.utf8.count == keyLength && text.utf8.allSatisfy("0123456789abcdef".utf8.contains)
}

/// The most characters of a service's name, vigil's own limit.
let maxNameLength = 64

/// What a service's name begins with, and what follows: vigil's own.
let nameFirst = "abcdefghijklmnopqrstuvwxyz"
let nameRest = "abcdefghijklmnopqrstuvwxyz0123456789-"

/// Whether `text` can name a service of an app's or a server's: vigil's own `isName`.
func isName(_ text: String) -> Bool {
  guard let first = text.utf8.first, nameFirst.utf8.contains(first),
    text.utf8.count <= maxNameLength
  else { return false }
  return text.utf8.allSatisfy(nameRest.utf8.contains)
}

/// `text` in at most `limit` bytes of UTF-8: of a longer one its beginning and how many bytes were left out,
/// `+N_bytes`, as vigil itself cuts one, which so cuts none of these again (`sdk/testdata/cuts.json`). A name is cut by
/// `cutBytes`, with nothing after it.
func bounded(_ text: String, to limit: Int) -> String { bounded(CutText(text: text), to: limit) }

/// The same of a text that was cut before.
func bounded(_ cut: CutText, to limit: Int) -> String {
  let bytes = cut.text.utf8.count + cut.leftOut
  guard bytes > limit || cut.leftOut > 0 else { return cut.text }
  // no note is longer than the one of all its bytes
  let kept = cutBytes(cut.text, to: limit - "+\(bytes)_bytes".utf8.count)
  return kept + "+\(bytes - kept.utf8.count)_bytes"
}

/// A text of which bytes may have been left out already, as no more of a long one is read than can be sent.
struct CutText: Equatable, Sendable {
  var text: String
  var leftOut = 0
}

/// `text`, which may be of any length, as it leaves the process: masked, and in at most `limit` bytes.
func sentText(_ text: String, to limit: Int) -> String {
  sentText(CutText(text: text), to: limit)
}

private func sentText(_ given: CutText, to limit: Int) -> String {
  var sent = masked(given.text, first: limit)
  sent.leftOut += given.leftOut
  return bounded(sent, to: limit)
}

/// `text` cut to at most `limit` bytes of UTF-8, at a code point's start, as an app's SDK cuts.
func cutBytes(_ text: String, to limit: Int) -> String {
  guard text.utf8.count > limit else { return text }
  var kept = String.UnicodeScalarView()
  var bytes = 0
  for scalar in text.unicodeScalars {
    bytes += UTF8.width(scalar)
    if bytes > limit { break }
    kept.append(scalar)
  }
  return String(kept)
}

/// The first `maxAttributes` of `pairs` ordered by their keys' scalars, unnormalized, as an app's SDK orders them (a
/// dictionary gives its pairs in another order in each process), each value masked, and each key and value cut to its
/// bytes.
func attributes(of pairs: some Sequence<(key: String, value: CutText)>) -> [API.ServerAttribute] {
  pairs.sorted { $0.key.unicodeScalars.lexicographicallyPrecedes($1.key.unicodeScalars) }
    .prefix(maxAttributes).map {
      API.ServerAttribute(
        key: cutBytes($0.key, to: maxNameBytes), value: sentText($0.value, to: maxValueBytes)
      )
    }
}

/// `date` from an instant of the tracing API's, nanoseconds since the epoch.
func date(nanoseconds: UInt64) -> Date {
  Date(timeIntervalSince1970: Double(nanoseconds) / 1_000_000_000)
}

// MARK: - A record's size

/// The most bytes a value takes in a batch's JSON: what the queue, the held lines and a batch are measured by. It is read
/// off the strings and never encoded, as it is taken on a request's path.
protocol Sized {
  var wireBytes: Int { get }
}

/// The bytes of a line's or an error's keys, brackets, ids, numbers and times, more than any takes.
private let frameBytes = 512
/// Those of an operation, which has more of them.
private let operationFrameBytes = 768
/// Those of one of its `calls`.
private let callFrameBytes = 128

extension String: Sized {
  var wireBytes: Int {
    var bytes = 2
    for byte in utf8 {
      switch byte {
      case UInt8(ascii: "\""), UInt8(ascii: "\\"): bytes += 2
      case 0..<0x20: bytes += 6
      default: bytes += 1
      }
    }
    return bytes
  }
}

extension Optional: Sized where Wrapped: Sized {
  var wireBytes: Int { self?.wireBytes ?? 0 }
}

extension Sequence where Element: Sized {
  var wireBytes: Int { reduce(0) { $0 + $1.wireBytes } }
}

extension API.ServerAttribute: Sized {
  // {"key":,"value":},
  var wireBytes: Int { 18 + key.wireBytes + value.wireBytes }
}

extension API.ServerSite: Sized {
  var wireBytes: Int { fileID.wireBytes + function.wireBytes }
}

extension API.LineBefore: Sized {
  var wireBytes: Int { frameBytes + message.wireBytes + attributes.wireBytes }
}

extension API.CallsMade: Sized {
  var wireBytes: Int { callFrameBytes + name.wireBytes }
}

extension API.ServerOperation: Sized {
  var wireBytes: Int {
    operationFrameBytes + name.wireBytes + part.wireBytes + word.wireBytes + detail.wireBytes
      + (caller?.id).wireBytes + subject.wireBytes + requestID.wireBytes + calls.wireBytes
  }
}

extension API.ServerError: Sized {
  var wireBytes: Int {
    frameBytes + message.wireBytes + attributes.wireBytes + site.wireBytes + requestID.wireBytes
      + before.wireBytes
  }
}

extension API.FlowRule: Sized {
  var wireBytes: Int {
    frameBytes + name.wireBytes + faults.wireBytes + faults.count
      + followedBy.reduce(0) { $0 + callFrameBytes + $1.word.wireBytes + $1.flow.wireBytes }
  }
}

extension API.ServerSent: Sized {
  var wireBytes: Int {
    switch self {
    case .operation(let operation): operation.wireBytes
    case .loggedError(let error): error.wireBytes
    case .moreErrors(let more): frameBytes + more.site.wireBytes + more.message.wireBytes
    case .flow(let rule): rule.wireBytes
    case .stopped, .dropped: frameBytes
    }
  }
}
