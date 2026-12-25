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
  /// A severity this SDK knows, which a line's is compared with at each logger call: `error` where vigil named another.
  let threshold: API.ServerSeverity
  let answeredAt: ContinuousClock.Instant

  init(_ settings: API.ServerSettings, answeredAt: ContinuousClock.Instant) {
    // what no span and no trace can match is left out by its bytes, before a name is hashed or compared: an answer may be
    // of any words
    var settings = settings
    settings.origins.removeAll { !isName($0.service) }
    self.settings = settings
    self.answeredAt = answeredAt
    threshold =
      API.ServerSeverity.known.first {
        $0.rawValue.utf8.elementsEqual(settings.threshold.rawValue.utf8)
      } ?? .error
    // vigil names each operation once; were one named twice, the last is taken, as an app's SDK takes it
    // lookup: a budget is asked for by its operation's name
    budgets = Dictionary(
      settings.budgets.filter { $0.operation.utf8.count <= maxNameBytes }
        .map { ($0.operation, $0.milliseconds) },
      uniquingKeysWith: { _, last in last })
  }

  var rate: Double { settings.rate }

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

/// The sampling of a trace where a local root of it begins, by the settings the process holds: the one `carried` says, where
/// its rate is one vigil holds of the service it names; else the one of `running`, a root of the trace that runs here
/// already; and else this service's own, by `draw`, a number in [0, 1) drawn for this root. The trace's id is not asked for,
/// as a caller chooses it.
func sampling(
  carried: VigilEntry?, isFlagged: Bool, running: Sampling?, service: String,
  settings: HeldSettings?, draw: Double
) -> Sampling {
  if let carried, let settings, settings.holds(carried.rate, of: carried.service) {
    return Sampling(origin: carried.service, rate: carried.rate, isSampled: isFlagged)
  }
  if let running { return running }
  guard let settings else { return Sampling(origin: service, rate: nil, isSampled: false) }
  return Sampling(origin: service, rate: settings.rate, isSampled: draw < settings.rate)
}

/// The sampling of each trace that a local root of runs here, so that one which enters the process twice at the same time is
/// sampled once. It holds a trace no longer than a span of the server's own is there, and takes a small part of that span's
/// room.
struct RunningTraces: Sendable {
  private struct Running {
    var sampling: Sampling
    var decidedAt: ContinuousClock.Instant
    var roots: Int
  }

  // lookup: by the trace's id
  private var traces: [String: Running] = [:]

  var count: Int { traces.count }

  /// Of the root that began first, where roots of one trace were each carried a sampling of its own: nil once it was decided
  /// `maxHeldTrace` ago.
  func sampling(of traceID: String, at now: ContinuousClock.Instant) -> Sampling? {
    traces[traceID].flatMap { now - $0.decidedAt < maxHeldTrace ? $0.sampling : nil }
  }

  /// A root of the trace begins by `sampling`, which the ones after it follow where there is none to follow yet.
  mutating func begin(
    _ traceID: String, _ sampling: Sampling, at now: ContinuousClock.Instant
  ) {
    var running = traces[traceID] ?? Running(sampling: sampling, decidedAt: now, roots: 0)
    if self.sampling(of: traceID, at: now) == nil {
      running.sampling = sampling
      running.decidedAt = now
    }
    running.roots += 1
    traces[traceID] = running
  }

  mutating func end(_ traceID: String) {
    guard var running = traces.removeValue(forKey: traceID) else { return }
    running.roots -= 1
    if running.roots > 0 { traces[traceID] = running }
  }
}

extension API.ServerSeverity {
  /// Of two severities this SDK knows, which are in the order of their weight. A word it does not know is above none, and
  /// none is above it.
  func isAtOrAbove(_ threshold: API.ServerSeverity) -> Bool {
    API.ServerSeverity.known.drop { $0 != threshold }.contains(self)
  }
}
