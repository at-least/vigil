/// What the agents' queries read back, as values: Store fills them from its rows, and `AgentAnswers` writes them.

/// What each query of a service is asked of.
public struct ServiceWindow: Equatable, Sendable {
  public var project: String
  public var service: String
  public var kind: ServiceKind
  public var window: Window

  public init(project: String, service: String, kind: ServiceKind, window: Window) {
    self.project = project
    self.service = service
    self.kind = kind
    self.window = window
  }
}

/// A release a query's rows name by its id, with its client's words for it.
public struct QueriedRelease: Equatable, Sendable {
  public var id: ReleaseID
  public var version: String
  public var build: String

  public init(id: ReleaseID, version: String, build: String) {
    self.id = id
    self.version = version
    self.build = build
  }
}

/// A group with its events in a window.
public struct QueriedGroup: Equatable, Sendable {
  /// Its events and installs in the window of one release.
  public struct Of: Equatable, Sendable {
    public var release: ReleaseID
    public var events: Int
    public var installs: GroupInstalls

    public init(release: ReleaseID, events: Int, installs: GroupInstalls) {
      self.release = release
      self.events = events
      self.installs = installs
    }
  }
  public var id: GroupID
  /// The client's exception and message.
  public var title: String
  /// A crash, a hang or a logged error.
  public var outcome: Outcome
  public var events: Int
  public var installs: GroupInstalls
  /// The newest release first.
  public var byRelease: [Of]

  public init(
    id: GroupID, title: String, outcome: Outcome, events: Int, installs: GroupInstalls,
    byRelease: [Of]
  ) {
    self.id = id
    self.title = title
    self.outcome = outcome
    self.events = events
    self.installs = installs
    self.byRelease = byRelease
  }
}

/// A report of a group.
public struct GroupReport: Equatable, Sendable {
  public var id: ReportID
  public var receivedAt: Timestamp
  /// When it happened, by its sender's corrected clock: nil of one whose batch did not say its own time.
  public var at: Timestamp?
  public var release: ReleaseID
  public var instance: String
  /// In a file, or in its row.
  public var isBodyKept: Bool
  public var traceID: String?

  public init(
    id: ReportID, receivedAt: Timestamp, at: Timestamp?, release: ReleaseID, instance: String,
    isBodyKept: Bool, traceID: String?
  ) {
    self.id = id
    self.receivedAt = receivedAt
    self.at = at
    self.release = release
    self.instance = instance
    self.isBodyKept = isBodyKept
    self.traceID = traceID
  }
}

/// An operation's runs in a part of a window: of one release, or of one hour.
public struct OperationPart: Equatable, Sendable {
  /// One origin's runs, a population of its own (server/SPEC.md 6.3), those past their budget apart from the failed.
  public struct Origin: Equatable, Sendable {
    public var count: Counted
    public var failed: Sampled
    public var overBudget: Sampled

    public init(count: Counted, failed: Sampled, overBudget: Sampled) {
      self.count = count
      self.failed = failed
      self.overBudget = overBudget
    }
  }
  /// The release's id, or the hour since the epoch.
  public var part: Int64
  public var origins: [Origin]
  /// Every failed one and every one past its budget, however it came.
  public var problems: WholeCount
  /// Those sampled, by duration.
  public var durations: DurationHistogram

  public init(
    part: Int64, origins: [Origin], problems: WholeCount, durations: DurationHistogram
  ) {
    self.part = part
    self.origins = origins
    self.problems = problems
    self.durations = durations
  }
}

/// Why an operation's kept problems were ones.
public struct ProblemReason: Equatable, Sendable {
  public var outcome: OperationOutcome
  /// What its failure gave; nil of one that gave none, and of one past its budget.
  public var reason: String?
  /// How many are kept.
  public var kept: Int
  /// The newest one's trace.
  public var newestTraceID: String

  public init(outcome: OperationOutcome, reason: String?, kept: Int, newestTraceID: String) {
    self.outcome = outcome
    self.reason = reason
    self.kept = kept
    self.newestTraceID = newestTraceID
  }
}

/// Where a trace's rows and a service's lines were written: an app's install or a server's process, in one release.
public struct QueriedInstance: Equatable, Sendable {
  public var service: String
  public var version: String
  public var build: String
  public var instance: String
  /// A server's machine, as its SDK named it; an app has none.
  public var host: String?
  /// It ran in production: of any other no count, finding or deploy reads anything.
  public var counts: Bool

  public init(
    service: String, version: String, build: String, instance: String, host: String?, counts: Bool
  ) {
    self.service = service
    self.version = version
    self.build = build
    self.instance = instance
    self.host = host
    self.counts = counts
  }
}

/// A line a client logged.
public struct QueriedLine: Equatable, Sendable {
  /// By its instance's clock, whole milliseconds.
  public var at: Timestamp
  public var from: QueriedInstance
  public var severity: Severity
  public var message: String
  public var attributes: [Attribute]
  public var traceID: String?
  public var spanID: String?

  public init(
    at: Timestamp, from: QueriedInstance, severity: Severity, message: String,
    attributes: [Attribute], traceID: String?, spanID: String?
  ) {
    self.at = at
    self.from = from
    self.severity = severity
    self.message = message
    self.attributes = attributes
    self.traceID = traceID
    self.spanID = spanID
  }
}

/// An operation of a trace.
public struct TracedOperation: Equatable, Sendable {
  public var from: QueriedInstance
  public var spanID: String
  public var parentSpanID: String?
  public var name: String
  /// By its instance's clock.
  public var startedAt: Timestamp
  public var durationMicroseconds: Int64
  public var outcome: OperationOutcome
  public var reason: String?
  public var attributes: [Attribute]
  /// It failed or passed its budget.
  public var isProblem: Bool

  public init(
    from: QueriedInstance, spanID: String, parentSpanID: String?, name: String,
    startedAt: Timestamp, durationMicroseconds: Int64, outcome: OperationOutcome, reason: String?,
    attributes: [Attribute], isProblem: Bool
  ) {
    self.from = from
    self.spanID = spanID
    self.parentSpanID = parentSpanID
    self.name = name
    self.startedAt = startedAt
    self.durationMicroseconds = durationMicroseconds
    self.outcome = outcome
    self.reason = reason
    self.attributes = attributes
    self.isProblem = isProblem
  }
}

/// An error logged in a trace.
public struct TracedError: Equatable, Sendable {
  public var report: ReportID
  public var from: QueriedInstance
  /// By its instance's clock.
  public var at: Timestamp
  /// Nil of one that joined no group.
  public var group: GroupID?
  public var title: String?

  public init(
    report: ReportID, from: QueriedInstance, at: Timestamp, group: GroupID?, title: String?
  ) {
    self.report = report
    self.from = from
    self.at = at
    self.group = group
    self.title = title
  }
}

/// A trace's rows across the services of a project, the first of each to arrive.
public struct QueriedTrace: Equatable, Sendable {
  public var operations: [TracedOperation]
  public var lines: [QueriedLine]
  public var errors: [TracedError]
  /// Of any kind there are more rows than one answer reads.
  public var hasMore: Bool

  public init(
    operations: [TracedOperation], lines: [QueriedLine], errors: [TracedError], hasMore: Bool
  ) {
    self.operations = operations
    self.lines = lines
    self.errors = errors
    self.hasMore = hasMore
  }
}

/// A report as the report tool answers it.
public struct StoredReport: Equatable, Sendable {
  public var id: ReportID
  public var project: String
  public var service: String
  public var version: String
  public var build: String
  public var instance: String
  public var receivedAt: Timestamp
  /// A logged error's own time, by its instance's clock.
  public var loggedAt: Timestamp?
  /// When it happened, by its sender's corrected clock: nil of one whose batch did not say its own time.
  public var at: Timestamp?
  public var traceID: String?
  public var group: GroupID?
  public var kind: ReportKind
  /// Nil once the body is deleted, and of one that never had a file.
  public var blobKey: String?
  /// What its row holds as it was sent, as one JSON object: an app's logged error, its request's id, its attributes and the lines
  /// before it. Nil of one that has none of them.
  public var texts: String?
  /// Whether `texts` holds the error itself, and not only what came with it.
  public var textsHoldTheError: Bool
  public var symbolication: Symbolication

  public init(
    id: ReportID, project: String, service: String, version: String, build: String,
    instance: String, receivedAt: Timestamp, loggedAt: Timestamp?, at: Timestamp?,
    traceID: String?, group: GroupID?, kind: ReportKind, blobKey: String?, texts: String?,
    textsHoldTheError: Bool, symbolication: Symbolication
  ) {
    self.id = id
    self.project = project
    self.service = service
    self.version = version
    self.build = build
    self.instance = instance
    self.receivedAt = receivedAt
    self.loggedAt = loggedAt
    self.at = at
    self.traceID = traceID
    self.group = group
    self.kind = kind
    self.blobKey = blobKey
    self.texts = texts
    self.textsHoldTheError = textsHoldTheError
    self.symbolication = symbolication
  }
}
