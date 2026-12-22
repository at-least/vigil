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
  /// The other vendors' `tracestate` entries the request came with, which go on with what it calls.
  var otherEntries: [String]
}

struct RemoteSpan: Equatable, Sendable {
  var traceparent: TraceParent
  /// As it came.
  var tracestate: String?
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

  init(traceID: String, spanID: String, isSampled: Bool) {
    self.traceID = traceID
    self.spanID = spanID
    self.isSampled = isSampled
  }

  /// Nil for a header the recommendation has a receiver ignore: another shape, an id of zeros, the version `ff`. A later
  /// version's may hold more fields, which are not read.
  init?(_ header: String) {
    let fields = header.split(separator: "-", omittingEmptySubsequences: false)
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

private func hexDigits(_ text: Substring, count: Int) -> String? {
  let isHex = text.utf8.allSatisfy {
    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
      || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
  }
  return isHex && text.utf8.count == count ? String(text) : nil
}

/// The key of vigil's entry in a `tracestate`.
private let vigilKey = "vigil"

/// The most entries a `tracestate` holds, by the recommendation.
let maxEntries = 32

/// The most bytes of a `tracestate` sent on: what the recommendation has every participant pass on at least. A caller's
/// may be of any length, and each request made for it would carry it.
let maxTracestateBytes = 512

/// vigil's entry in a `tracestate`, `vigil=s:<service>;r:<rate>`: the service whose rate decided the trace's sampling, and
/// that rate, as an app's SDK writes them.
struct VigilEntry: Equatable, Sendable {
  var service: String
  var rate: Double

  /// Vigil's entry of a `tracestate`, and the others in their order. An entry of vigil's that names no service and rate is
  /// dropped, as this server writes one of its own in its place.
  static func split(_ tracestate: String?) -> (vigil: VigilEntry?, others: [String]) {
    var vigil: VigilEntry?
    var others: [String] = []
    for piece in (tracestate ?? "").split(separator: ",") {
      let entry = piece.trimmingCharacters(in: .whitespaces)
      if entry.isEmpty { continue }
      if entry.hasPrefix("\(vigilKey)=") {
        vigil = vigil ?? VigilEntry(value: entry.dropFirst(vigilKey.count + 1))
      } else {
        others.append(entry)
      }
    }
    return (vigil, others)
  }

  init(service: String, rate: Double) {
    self.service = service
    self.rate = rate
  }

  private init?(value: Substring) {
    let fields = value.split(separator: ";", omittingEmptySubsequences: false)
    guard fields.count == 2, fields[0].hasPrefix("s:"), fields[1].hasPrefix("r:"),
      let rate = Double(fields[1].dropFirst(2))
    else { return nil }
    self.init(service: String(fields[0].dropFirst(2)), rate: rate)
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

  /// None of a trace no rate decided and that came with none.
  var tracestate: String? {
    VigilServer.tracestate(
      sampling.rate.map { VigilEntry(service: sampling.origin, rate: $0) }, otherEntries)
  }
}

extension RemoteSpan {
  /// What goes on of the caller's, where no span of this process was begun in between.
  var onward: String? {
    let (vigil, others) = VigilEntry.split(tracestate)
    return VigilServer.tracestate(vigil, others)
  }
}

/// vigil's entry first, as the last to write one stands first, and then whole entries of the others' while there are at
/// most `maxEntries` in `maxTracestateBytes`: the rest, those written longest ago, are left out.
private func tracestate(_ vigil: VigilEntry?, _ others: [String]) -> String? {
  var header = ""
  for entry in ((vigil.map { [$0.text] } ?? []) + others).prefix(maxEntries) {
    let longer = header.isEmpty ? entry : "\(header),\(entry)"
    if longer.utf8.count > maxTracestateBytes { break }
    header = longer
  }
  return header.isEmpty ? nil : header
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
