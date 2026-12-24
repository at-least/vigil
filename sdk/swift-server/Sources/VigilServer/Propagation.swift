import Foundation
import Tracing

/// What a `ServiceContext` carries of a trace.
enum CarriedTrace: Sendable {
  /// The span of this process that work runs in.
  case local(LocalSpan)
  /// The span of another process that a request names, before this process begins one of its own.
  case remote(RemoteSpan)
}

struct LocalSpan: Equatable, Sendable {
  var traceID: String
  var spanID: String
  /// The span id of its local root, the span of its trace that began in this process: what the trace's records are held
  /// by, as two requests of one trace are two of them.
  var root: String
  var sampling: Sampling
  /// What each request made in the span carries on, written once for the trace: vigil's entry, and behind it the other
  /// vendors' that the request came with. None of a trace no rate decided and that came with none.
  let tracestate: String?

  init(
    traceID: String, spanID: String, root: String, sampling: Sampling, otherEntries: [String]
  ) {
    self.traceID = traceID
    self.spanID = spanID
    self.root = root
    self.sampling = sampling
    tracestate = VigilServer.tracestate(
      sampling.rate.map { VigilEntry(service: sampling.origin, rate: $0) }, otherEntries)
  }

  /// The span `spanID` that begins in this one, in the same trace and under the same root.
  func child(spanID: String) -> LocalSpan {
    var child = self
    child.spanID = spanID
    return child
  }
}

/// What is kept of the caller's headers: each bounded, whatever came.
struct RemoteSpan: Equatable, Sendable {
  var traceparent: TraceParent
  /// The first entry of vigil's that names a service and a rate. One that names none is dropped where a span is begun, as
  /// this server writes one of its own in its place.
  let entry: VigilEntry?
  /// The other vendors' entries in their order, as many as are written on.
  let otherEntries: [String]
  /// What goes on of the caller's, where no span of this process was begun in between: as it came, vigil's entry in its
  /// place, as the recommendation has a `tracestate` go on unmodified beside a `traceparent` that does. One past the
  /// bounds is cut as any is, though the recommendation would have that go on whole too: a caller's may be of any length.
  let onward: String?

  /// Reads the caller's `tracestate`, once.
  init(traceparent: TraceParent, tracestate: String?) {
    self.traceparent = traceparent
    let tracestate = tracestate ?? ""
    let entries = entries(of: tracestate)
    var entry: VigilEntry?
    var others: [Substring] = []
    for given in entries {
      if let value = vigilsValue(of: given) {
        entry = entry ?? VigilEntry(value: value)
      } else {
        others.append(given)
      }
    }
    self.entry = entry
    otherEntries = cut(others, beside: nil)
    let fits = tracestate.utf8.count <= maxTracestateBytes && entries.count <= maxEntries
    onward =
      entries.isEmpty ? nil : fits ? tracestate : VigilServer.tracestate(nil, entries)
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
  var isSampled: Bool

  /// The bytes of its version, its two ids and its flags, with the three hyphens between.
  private static let length = 2 + 1 + 32 + 1 + 16 + 1 + 2

  init(traceID: String, spanID: String, isSampled: Bool) {
    self.traceID = traceID
    self.spanID = spanID
    self.isSampled = isSampled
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
      let flags = hexDigits(fields[3], count: 2).flatMap({ UInt8($0, radix: 16) })
    else { return nil }
    self.init(traceID: traceID, spanID: spanID, isSampled: flags & 1 == 1)
  }

  var header: String { "00-\(traceID)-\(spanID)-\(isSampled ? "01" : "00")" }
}

private func hexDigits(_ text: Substring.UTF8View, count: Int) -> String? {
  let isHex = text.allSatisfy {
    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
      || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
  }
  return isHex && text.count == count ? String(Substring(text)) : nil
}

/// The key of vigil's entry in a `tracestate`.
private let vigilKey = "vigil"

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

/// What follows `vigil=` in an entry of vigil's, nil of another vendor's.
private func vigilsValue(of entry: Substring) -> Substring.UTF8View? {
  let start = "\(vigilKey)=".utf8
  return entry.utf8.starts(with: start) ? entry.utf8.dropFirst(start.count) : nil
}

/// vigil's entry in a `tracestate`, `vigil=s:<service>;r:<rate>`: the service whose rate decided the trace's sampling, and
/// that rate, as an app's SDK writes them.
struct VigilEntry: Equatable, Sendable {
  var service: String
  var rate: Double

  init(service: String, rate: Double) {
    self.service = service
    self.rate = rate
  }

  /// Nil of one that names no rate, or whose service is no name by vigil's own rule: no service has such a one.
  fileprivate init?(value: Substring.UTF8View) {
    // the text of a number is read within the bytes any entry goes on in
    guard value.count <= maxTracestateBytes else { return nil }
    let fields = value.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
    guard fields.count == 2, fields[0].starts(with: "s:".utf8), fields[1].starts(with: "r:".utf8),
      let rate = Double(Substring(fields[1].dropFirst(2)))
    else { return nil }
    let service = String(Substring(fields[0].dropFirst(2)))
    guard isName(service) else { return nil }
    self.init(service: service, rate: rate)
  }

  var text: String { "\(vigilKey)=s:\(service);r:\(rateText(rate))" }
}

/// `rate` as an app's SDK writes it in its `tracestate`: the shortest decimal that reads back as it, in plain digits with
/// no trailing zero (`1`, `0.5`, `0.00001`), where Swift's own text writes `1.0` and `1e-05`.
func rateText(_ rate: Double) -> String {
  // Decimal keeps every digit of a Double's shortest text, and its own text has no exponent
  Decimal(string: rate.description, locale: Locale(identifier: "en_US_POSIX"))?.description
    ?? rate.description
}

extension LocalSpan {
  var traceparent: String {
    TraceParent(traceID: traceID, spanID: spanID, isSampled: sampling.isSampled).header
  }
}

/// vigil's entry first, as the last to write one stands first, and then as many of the others' as go on with it.
private func tracestate(_ vigil: VigilEntry?, _ others: [some StringProtocol]) -> String? {
  let entries = (vigil.map { [$0.text] } ?? []) + cut(others, beside: vigil)
  return entries.isEmpty ? nil : entries.joined(separator: ",")
}

/// The `entries` that go on in their order, with vigil's own at most `maxEntries` in `maxTracestateBytes`. Where some must
/// go, whole ones do: those over `largeEntryBytes`, the last first, only as long as it is still past a bound, and then the
/// last of the rest. That is the recommendation's order for one of too many bytes; for one of too many entries it names
/// none, and the same is taken. vigil's own always stays. Entries cut once with none beside them, and then beside vigil's,
/// are those that one cut beside vigil's leaves, as the order they go in is the same.
private func cut(_ entries: [some StringProtocol], beside vigil: VigilEntry?) -> [String] {
  var count = entries.count + (vigil == nil ? 0 : 1)
  // each with the comma before it, which the first has none of
  var bytes = entries.reduce(vigil.map { $0.text.utf8.count } ?? -1) { $0 + $1.utf8.count + 1 }
  func goes(_ entry: some StringProtocol) -> Bool {
    guard count > maxEntries || bytes > maxTracestateBytes else { return false }
    count -= 1
    bytes -= entry.utf8.count + 1
    return true
  }
  let withoutLarge = entries.reversed().filter { $0.utf8.count <= largeEntryBytes || !goes($0) }
  return withoutLarge.filter { !goes($0) }.reversed().map { String($0) }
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
