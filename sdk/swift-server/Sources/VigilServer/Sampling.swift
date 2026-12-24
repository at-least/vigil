import Foundation
import VigilServerWire

/// How a trace is sampled: decided once, where it begins, and followed at its rate by every service it reaches.
struct Sampling: Equatable, Sendable {
  /// The service whose rate decided it.
  var origin: String
  /// Nil where a process with no settings decided it: vigil set no rate.
  var rate: Double?
  var isSampled: Bool

  /// The rate its records say they were sampled at, nil outside the sample.
  var sampledAt: Double? { isSampled ? rate : nil }
}

/// vigil's last answer of the service's settings, and when it came by the process's own clock.
struct HeldSettings: Sendable {
  private let settings: API.ServerSettings
  // lookup: each operation's budget in milliseconds, by its name
  private let budgets: [String: Int64]
  let answeredAt: ContinuousClock.Instant

  init(_ settings: API.ServerSettings, answeredAt: ContinuousClock.Instant) {
    // what no span and no trace can match is left out by its bytes, before a name is hashed or compared: an answer may be
    // of any words
    var settings = settings
    settings.origins.removeAll { !isName($0.service) }
    self.settings = settings
    self.answeredAt = answeredAt
    // vigil names each operation once; were one named twice, the last is taken, as an app's SDK takes it
    budgets = Dictionary(
      settings.budgets.filter { $0.operation.utf8.count <= maxNameBytes }
        .map { ($0.operation, $0.milliseconds) },
      uniquingKeysWith: { _, last in last })
  }

  var rate: Double { settings.rate }
  var threshold: API.ServerSeverity { settings.threshold }

  func isPastBudget(_ operation: String, microseconds: Int64) -> Bool {
    guard let budget = budgets[operation] else { return false }
    // a budget no duration can pass, held to the most an Int64 says, as vigil holds it
    let (limit, overflow) = budget.multipliedReportingOverflow(by: 1_000)
    return microseconds > (overflow ? .max : limit)
  }

  /// Whether vigil holds `rate` as one of the service's of that name, by its last answer.
  func holds(_ rate: Double, of service: String) -> Bool {
    settings.origins.contains { $0.service == service && $0.rates.contains(rate) }
  }
}

/// The sampling of a trace that begins in this process, or comes to it, by the settings it holds: the one `carried` says,
/// where its rate is one vigil holds of the service it names, and else this service's own, by the trace's id.
func sampling(
  traceID: String, carried: VigilEntry?, isFlagged: Bool, service: String, settings: HeldSettings?
) -> Sampling {
  guard let settings else { return Sampling(origin: service, rate: nil, isSampled: false) }
  if let carried, settings.holds(carried.rate, of: carried.service) {
    return Sampling(origin: carried.service, rate: carried.rate, isSampled: isFlagged)
  }
  return Sampling(
    origin: service, rate: settings.rate, isSampled: fraction(ofTrace: traceID) < settings.rate)
}

/// Where a trace falls in [0, 1): its id's first 8 bytes, read big-endian and unsigned, over 2^64, so every server
/// samples it alike.
func fraction(ofTrace traceID: String) -> Double {
  // an id is 32 hex digits wherever one is made or read
  let prefix = UInt64(traceID.prefix(16), radix: 16) ?? 0
  // a Double holds 53 of the 64 bits, and the last ids would round up to 1, outside a sample of all
  return min(Double(prefix) / 18_446_744_073_709_551_616.0, 1.0.nextDown)
}

extension API.ServerSeverity {
  /// Its place among the severities, for "at or above the threshold". A word this SDK does not know ranks as `error`: as a
  /// threshold, every line ranking above it would be sent as a logged error vigil refuses.
  var rank: Int {
    let known = API.ServerSeverity.known
    return known.firstIndex(of: self) ?? known.firstIndex(of: .error) ?? known.count
  }
}
