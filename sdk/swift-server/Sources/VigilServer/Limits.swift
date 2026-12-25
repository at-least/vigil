import Foundation
import VigilServerWire

/// The most bytes a batch holds as it is sent, ingest's limit on a body: one past it is refused and its records lost.
let batchLimitBytes = 5 << 20

/// The bytes of a batch that are its own fields' and no record's: its id and its process, whose version and host are of
/// `maxSetUpBytes` at most, each byte of them six where JSON escapes it.
let batchFieldsBytes = 16 << 10

/// The most bytes of the version and the host a server sets up. A commit's hash has 64 at most and a host's name
/// 255, so one past this is another text, as a file read by mistake is. Both go with every batch: a
/// full one would then be past `batchLimitBytes`, and refused for good.
let maxSetUpBytes = 1_024

/// The most attributes a line or a span keeps, as an app's SDK does.
let maxAttributes = 32

/// The most bytes of a span's name or an attribute's key, as an app's SDK does.
let maxNameBytes = 128

/// The most bytes of an attribute's value or a failure's reason, as an app's SDK does.
let maxValueBytes = 1_024

/// The most bytes of a line's message: a guess, measured on no server.
let maxMessageBytes = 64 << 10

/// The lines of the process before a logged error written in no span that go with it, as an app's SDK sends them.
let contextLines = 50

/// The most bytes of those lines as they are sent: past it the oldest are left out. A guess, measured on no server.
let maxContextBytes = 1 << 20

/// How long a trace is held while its local root runs, and how long its sampling is followed by the trace's other requests
/// here: a client may name one trace for all it asks, whose requests never cease to overlap. A guess, measured on no
/// server.
let maxHeldTrace: Duration = .seconds(60)

/// The most spans and lines of a trace held: a guess, measured on no server.
let maxHeldRecords = 1_000

/// The most bytes of a trace held, as they are sent, which with one record more stays far under a batch's limit: a guess,
/// measured on no server.
let maxHeldBytes = 1 << 20

/// The traces a minute sent whole, from outside the sample, for one site's logged errors, and for one operation's
/// problems: a guess, measured on no server.
let problemTracesPerMinute = 5

/// The most operations whose problems of a minute are told apart, each once for each origin it has: far over a real
/// server's. A guess, measured on no server.
let maxProblemOperations = 1_000

/// The name of the operations past `maxProblemOperations` where they are counted, vigil's own for those past the names it
/// keeps of a service: it judges none by it.
let otherOperations = "(other)"

/// The most bytes of what a process records and has not yet sent, as they are sent: its held traces and its queue together,
/// the batch on its way among it. Beside it are kept the last `contextLines` lines of the process, and the counts
/// of the minute's problems, of `maxProblemOperations` operations and of the sites the program's code has, with the first
/// message of a site past its cap, cut to `maxValueBytes`. A guess, measured on no server.
let maxRecorderBytes = 64 << 20

/// How often the queue is sent: a guess, measured on no server.
let sendInterval: Duration = .seconds(5)

/// The longest wait after a failed send, which doubles from `sendInterval` with each: a guess, measured on no server.
let maxBackoff: Duration = .seconds(60)

/// How long one request to vigil may take, from its connection to its answer's last byte.
let requestTimeout: Duration = .seconds(10)

/// How long after its start a server that recorded nothing is told which of its set-up's calls are missing: it makes them
/// before it serves.
let bootstrapWait: Duration = .seconds(60)

/// The age of vigil's last answer past which the settings are asked for again, where no batch's answer brought them.
let settingsMaxAge: Duration = .seconds(24 * 60 * 60)

/// How long vigil takes a rate after it replaced it: settings answered longer ago are none.
let rateHeldFor: Duration = .seconds(2 * 24 * 60 * 60)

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
func bounded(_ text: String, to limit: Int) -> String {
  let bytes = text.utf8.count
  guard bytes > limit else { return text }
  // no note is longer than the one of all its bytes
  let kept = cutBytes(text, to: limit - "+\(bytes)_bytes".utf8.count)
  return kept + "+\(bytes - kept.utf8.count)_bytes"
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
/// dictionary gives its pairs in another order in each process), each key and value cut to its bytes.
func attributes(of pairs: some Sequence<(key: String, value: String)>) -> [API.ServerAttribute] {
  pairs.sorted { $0.key.unicodeScalars.lexicographicallyPrecedes($1.key.unicodeScalars) }
    .prefix(maxAttributes).map {
      API.ServerAttribute(
        key: cutBytes($0.key, to: maxNameBytes), value: bounded($0.value, to: maxValueBytes))
    }
}

/// `date` from an instant of the tracing API's, nanoseconds since the epoch.
func date(nanoseconds: UInt64) -> Date {
  Date(timeIntervalSince1970: Double(nanoseconds) / 1_000_000_000)
}

// MARK: - A record's size

/// The most bytes a value takes in a batch's JSON: what the queue, a held trace and a batch are measured by. It is read
/// off the strings and never encoded, as it is taken on a request's path.
protocol Sized {
  var wireBytes: Int { get }
}

/// The bytes of a record's keys, brackets, ids, numbers and times, more than any record's take.
private let frameBytes = 512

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

extension API.ServerLine: Sized {
  var wireBytes: Int { frameBytes + message.wireBytes + attributes.wireBytes }
}

extension API.SpanLine: Sized {
  var wireBytes: Int { line.wireBytes + (errorSite?.wireBytes ?? 0) }
}

extension API.ContextLine: Sized {
  var wireBytes: Int { line.wireBytes }
}

extension API.Span: Sized {
  var wireBytes: Int {
    frameBytes + name.wireBytes + (reason?.wireBytes ?? 0) + attributes.wireBytes
  }
}

extension API.ServerRecord: Sized {
  var wireBytes: Int {
    switch self {
    case .trace(let part):
      frameBytes + part.origin.wireBytes + part.spans.wireBytes + part.lines.wireBytes
    case .line(let loose):
      frameBytes + loose.line.wireBytes + (loose.errorSite?.wireBytes ?? 0)
        + loose.before.wireBytes
    case .counted(let problems):
      switch problems.of {
      case .loggedError(let error): frameBytes + error.site.wireBytes + error.message.wireBytes
      case .operation(let operation):
        frameBytes + operation.name.wireBytes + operation.origin.wireBytes
      }
    case .own(let line):
      line.wireBytes
    }
  }
}
