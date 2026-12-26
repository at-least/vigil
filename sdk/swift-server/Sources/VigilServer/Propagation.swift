import Foundation
import Tracing

/// What a `ServiceContext` carries of a trace.
enum CarriedTrace: Sendable {
  /// The span of this process that work runs in.
  case local(LocalSpan)
  /// The span of another process that a request names, before this process begins one of its own.
  case remote(RemoteSpan)
}

/// An operation of this process, as what runs in it has it: a call to somewhere else, which is no operation, has that of
/// the one it is made in.
struct LocalSpan: Sendable {
  var traceID: String
  var spanID: String
  /// The other vendors' entries that the trace came with, which each request made in the span carries on.
  var tracestate: String?
  /// The request that it is of, nil where the server answers none.
  var request: ServedRequest?
  /// The time that calls take in it, the last, and in each operation around it that had not ended as it began.
  var times: [CallTimes]

  var traceparent: String { TraceParent(traceID: traceID, spanID: spanID).header }
}

/// What is kept of the caller's headers: each bounded, whatever came.
struct RemoteSpan: Equatable, Sendable {
  var traceparent: TraceParent
  /// The other vendors' entries as they came, and none of vigil's, which said how a trace is sampled: none is. One past the
  /// bounds is cut, though the recommendation would have that go on whole where no span is begun in between: a caller's may
  /// be of any length, and each request made for it would carry it.
  let tracestate: String?

  /// Reads the caller's `tracestate`, once.
  init(traceparent: TraceParent, tracestate: String?) {
    self.traceparent = traceparent
    let given = tracestate ?? ""
    let entries = entries(of: given)
    let others = entries.filter { !isVigils($0) }
    let isWhole =
      others.count == entries.count && entries.count <= maxEntries
      && given.utf8.count <= maxTracestateBytes
    self.tracestate =
      others.isEmpty ? nil : isWhole ? given : cut(others).joined(separator: ",")
  }
}

private enum CarriedTraceKey: ServiceContextKey {
  typealias Value = CarriedTrace
  static var nameOverride: String? { "vigil-trace" }
}

extension ServiceContext {
  var trace: CarriedTrace? {
    get { self[CarriedTraceKey.self] }
    set { self[CarriedTraceKey.self] = newValue }
  }

  /// The span of this process that work with this context runs in.
  var localSpan: LocalSpan? {
    if case .local(let span) = trace { span } else { nil }
  }
}

/// The W3C Trace Context's `traceparent`.
struct TraceParent: Equatable, Sendable {
  var traceID: String
  var spanID: String

  /// The bytes of its version, its two ids and its flags, with the three hyphens between.
  private static let length = 2 + 1 + 32 + 1 + 16 + 1 + 2

  init(traceID: String, spanID: String) {
    self.traceID = traceID
    self.spanID = spanID
  }

  /// Nil for a header the recommendation has a receiver ignore: another shape, an id of zeros, the version `ff`. A later
  /// version's may hold more fields, which are not read.
  init?(_ header: String) {
    // by bytes, and no more of them than the four fields and what must follow them: a caller's may be of any length
    let fields = header.utf8.prefix(Self.length + 1).split(
      separator: UInt8(ascii: "-"), omittingEmptySubsequences: false)
    guard fields.count >= 4, let version = hexDigits(fields[0], count: 2), version != "ff",
      version != "00" || fields.count == 4,
      let traceID = hexDigits(fields[1], count: 32), traceID.contains(where: { $0 != "0" }),
      let spanID = hexDigits(fields[2], count: 16), spanID.contains(where: { $0 != "0" }),
      hexDigits(fields[3], count: 2) != nil
    else { return nil }
    self.init(traceID: traceID, spanID: spanID)
  }

  /// With the flag of a trace that is recorded, whatever the caller's said: vigil takes every one.
  var header: String { "00-\(traceID)-\(spanID)-01" }
}

private func hexDigits(_ text: Substring.UTF8View, count: Int) -> String? {
  let isHex = text.allSatisfy {
    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
      || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
  }
  return isHex && text.count == count ? String(Substring(text)) : nil
}

/// The most entries a `tracestate` holds, by the recommendation.
let maxEntries = 32

/// The most bytes of a `tracestate` sent on: what the recommendation has every participant pass on at least. A caller's
/// may be of any length, and each request made for it would carry it.
let maxTracestateBytes = 512

/// The most bytes of a caller's `tracestate` that are read: one over it is as one that did not come. It is over what a
/// server takes of a header's field (swift-nio's HTTP/1 parser: 80 KiB), so what it holds is the work done for a request
/// that has not signed in, and no vendor's entries.
let maxReadTracestateBytes = 128 << 10

/// An entry longer than this is among the first to go where a `tracestate` is cut, by the recommendation.
let largeEntryBytes = 128

/// A caller's `tracestate`'s entries in their order, without the spaces and tabs around them: one may be empty, which is
/// none. A header over `maxReadTracestateBytes`, or with a byte in an entry that the recommendation allows in none, all but
/// printable ASCII, has no entries. So what is compared of them after this is ASCII, whose bytes Swift compares as they
/// are: it brings a String of other characters to one Unicode form first, which takes the square of the length of a run of
/// combining marks.
private func entries(of tracestate: String) -> [Substring] {
  guard tracestate.utf8.count <= maxReadTracestateBytes else { return [] }
  func isSpace(_ byte: UInt8) -> Bool { byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") }
  var entries: [Substring] = []
  for given in tracestate.utf8.split(separator: UInt8(ascii: ",")) {
    var entry = given.drop(while: isSpace)
    while let last = entry.last, isSpace(last) {
      entry.removeLast()
    }
    guard entry.allSatisfy((0x20...0x7E).contains) else { return [] }
    if !entry.isEmpty {
      entries.append(Substring(entry))
    }
  }
  return entries
}

/// Whether the entry is one that an SDK of vigil's wrote, `vigil=…`.
private func isVigils(_ entry: Substring) -> Bool { entry.utf8.starts(with: "vigil=".utf8) }

/// The `entries` that go on in their order, at most `maxEntries` in `maxTracestateBytes`. Where some must go, whole ones do:
/// those over `largeEntryBytes`, the last first, only as long as it is still past a bound, and then the last of the rest.
/// That is the recommendation's order for one of too many bytes; for one of too many entries it names none, and the same is
/// taken.
private func cut(_ entries: [Substring]) -> [Substring] {
  var count = entries.count
  // each with the comma before it, which the first has none of
  var bytes = entries.reduce(-1) { $0 + $1.utf8.count + 1 }
  func goes(_ entry: Substring) -> Bool {
    guard count > maxEntries || bytes > maxTracestateBytes else { return false }
    count -= 1
    bytes -= entry.utf8.count + 1
    return true
  }
  let withoutLarge = entries.reversed().filter { $0.utf8.count <= largeEntryBytes || !goes($0) }
  return withoutLarge.filter { !goes($0) }.reversed()
}

/// A random id of 16 lowercase hex digits for each of `words`, never all zero.
func randomID(words: Int) -> String {
  var id = ""
  repeat {
    id = (0..<words).map { _ in
      let digits = String(UInt64.random(in: .min ... .max), radix: 16)
      return String(repeating: "0", count: 16 - digits.count) + digits
    }.joined()
  } while id.allSatisfy { $0 == "0" }
  return id
}
