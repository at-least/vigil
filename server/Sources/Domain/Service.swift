import Foundation

public struct ServiceID: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
}

/// Whether a service is an app, whose instances are installs on devices, or a server, whose instances are processes.
public enum ServiceKind: String, Hashable, Sendable, Codable, CaseIterable {
  case app, server

  /// An app's service is named by its platform, and any other name is a server's: a server's SDK is never named
  /// `ios` or `android`.
  public init(named name: String) {
    self = AppPlatform(rawValue: name) == nil ? .server : .app
  }

  /// What its exposure counts, as every text an agent reads says it.
  public var units: String {
    switch self {
    case .app: "sessions"
    case .server: "root operations"
    }
  }

  /// What one of its instances is, as every text an agent reads says it.
  public var instance: String {
    switch self {
    case .app: "install"
    case .server: "process"
    }
  }
}

/// Which ingest key a client sent: every app binary holds an `app` key, and only a project's servers' environments a
/// `server` key, so one forged record from an app's key can neither make a server's service nor deploy its release.
public typealias IngestKeyKind = ServiceKind

/// The name an app's service has: its platform's, as each platform is one program of the project.
public enum AppPlatform: String, Hashable, Sendable, Codable, CaseIterable {
  case ios, android
}

/// A release's version and build, as the client sent them; a server's has no build, and so an empty one.
public struct ReleaseName: Hashable, Sendable {
  public var version: String
  public var build: String

  public init(version: String, build: String) {
    self.version = version
    self.build = build
  }
}

/// One of a project's programs: an app's, named by its platform, or a server's, by the name its SDK is configured with.
public struct StoredService: Equatable, Sendable {
  public var id: ServiceID
  public var project: ProjectID
  public var name: String
  public var kind: ServiceKind
  public var settings: ServiceSettings
  /// When its newest batch arrived, nil of one that never sent: a registration or a settings call makes one too.
  public var lastBatchAt: Timestamp?

  public init(
    id: ServiceID, project: ProjectID, name: String, kind: ServiceKind, settings: ServiceSettings,
    lastBatchAt: Timestamp?
  ) {
    self.id = id
    self.project = project
    self.name = name
    self.kind = kind
    self.settings = settings
    self.lastBatchAt = lastBatchAt
  }
}

/// A sampling rate: the share of a service's installs or traces that send what is no problem, from `least` to 1.
public struct SamplingRate: RawRepresentable, Hashable, Comparable, Sendable, Codable {
  public var rawValue: Double

  /// The least rate a service samples at. A verdict needs `minSessions` sampled, which at this one are a hundred million
  /// sessions, so a lower one would judge nothing. A record weighs one over its rate, so none weighs more than a million,
  /// and no sum of weights comes near the end of a Double.
  /// Written with no underscore, as the gate compares its digits with those of the calls' comments (`sharedValues`).
  public static let least = 0.000001
  /// The rates there are, as a refusal and a command's help say them.
  public static let rangeWords =
    "from \(Decimal(least)) (one in \(Int(holding: 1 / least))) to 1"

  /// Nil for a value under `least` or past 1, NaN included.
  public init?(rawValue: Double) {
    guard rawValue >= SamplingRate.least, rawValue <= 1 else { return nil }
    self.rawValue = rawValue
  }

  /// A value already checked.
  private init(checked rawValue: Double) {
    self.rawValue = rawValue
  }

  /// Every install and trace.
  public static let whole = SamplingRate(checked: 1)

  public static func < (a: SamplingRate, b: SamplingRate) -> Bool {
    a.rawValue < b.rawValue
  }

  public init(from decoder: any Decoder) throws {
    let value = try decoder.singleValueContainer().decode(Double.self)
    guard let rate = SamplingRate(rawValue: value) else {
      throw DecodingError.dataCorrupted(
        DecodingError.Context(
          codingPath: decoder.codingPath,
          debugDescription: "\(value) is no rate \(SamplingRate.rangeWords)"))
    }
    self = rate
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }
}

/// An operation's time budget: one that runs longer is a problem, sent whatever the sampling.
public struct OperationBudget: Hashable, Sendable, Codable {
  public var operation: String
  public var milliseconds: Int64

  public init(operation: String, milliseconds: Int64) {
    self.operation = operation
    self.milliseconds = milliseconds
  }
}

/// How long ingest still takes a rate after `service set` replaced it, in microseconds: an install asks for its
/// settings once a day, and a batch it sealed before may wait a day on its device.
public let rateHeldFor: Int64 = 2 * 24 * 3_600 * 1_000_000

/// What `service set` wrote: what an SDK is answered with, and what ingest samples by.
public struct ServiceSettings: Equatable, Sendable, Codable {
  public var rate: SamplingRate
  /// The rates `rate` replaced, oldest first, each with when. Every reader takes those still held at the time it asks
  /// about: ingest now, as installs and processes take a new rate over a day; `leastRate` when a deploy's window began,
  /// which may be days ago, so none is dropped here for being no longer held now.
  public var replacedRates: [ReplacedRate]
  /// A line at or above it is a logged error, sent as a report of its own.
  public var threshold: Severity
  /// By operation name, each once.
  public var budgets: [OperationBudget]

  public init(
    rate: SamplingRate, replacedRates: [ReplacedRate], threshold: Severity,
    budgets: [OperationBudget]
  ) {
    self.rate = rate
    self.replacedRates = replacedRates
    self.threshold = threshold
    self.budgets = budgets
  }

  /// A new service's: every install and trace sampled, an error logged at `error` and above, no budget.
  public static let initial = ServiceSettings(
    rate: .whole, replacedRates: [], threshold: .error, budgets: [])

  /// The settings with `rate` set at `now`: the current one joins the replaced rates when it changes.
  public func settingRate(_ rate: SamplingRate, at now: Timestamp) -> ServiceSettings {
    guard rate != self.rate else { return self }
    var settings = self
    settings.replacedRates.append(ReplacedRate(rate: self.rate, replacedAt: now))
    settings.rate = rate
    return settings
  }

  /// Whether a record sent at `rate` is taken at `now`: the current rate, or one replaced within `rateHeldFor`.
  public func holds(_ rate: SamplingRate, at now: Timestamp) -> Bool {
    rate == self.rate || replacedRates.contains { $0.rate == rate && $0.isHeld(at: now) }
  }

  /// Every rate `holds` takes at `now`, the current one first.
  public func heldRates(at now: Timestamp) -> [SamplingRate] {
    replacedRates.reversed().filter { $0.isHeld(at: now) }.reduce(into: [rate]) { held, replaced in
      if !held.contains(replaced.rate) {
        held.append(replaced.rate)
      }
    }
  }

  /// The least rate a record of the service made from `since` on may have been sampled at: its own, or one it replaced
  /// that was still held then, as installs and processes take a new rate over a day.
  public func leastRate(since: Timestamp) -> SamplingRate {
    replacedRates.filter { $0.isHeld(at: since) }.map(\.rate).reduce(rate, min)
  }

  /// The settings with the operation's budget set, the budgets kept in name order.
  public func settingBudget(_ budget: OperationBudget) -> ServiceSettings {
    var settings = self
    settings.budgets.removeAll { $0.operation == budget.operation }
    settings.budgets.append(budget)
    settings.budgets.sort { $0.operation < $1.operation }
    return settings
  }

  /// The budget of the operation of the name, if one is set.
  public func budget(of operation: String) -> OperationBudget? {
    budgets.first { $0.operation == operation }
  }
}

/// A rate the service's rate replaced, and when.
public struct ReplacedRate: Equatable, Sendable, Codable {
  public var rate: SamplingRate
  public var replacedAt: Timestamp

  public init(rate: SamplingRate, replacedAt: Timestamp) {
    self.rate = rate
    self.replacedAt = replacedAt
  }

  /// Whether ingest still takes it at `now`.
  public func isHeld(at now: Timestamp) -> Bool {
    now <= replacedAt.adding(rateHeldFor)
  }
}
