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
  /// Its events in the window of one release.
  public struct Of: Equatable, Sendable {
    public var release: ReleaseID
    public var events: Int
    public var seenBy: Int

    public init(release: ReleaseID, events: Int, seenBy: Int) {
      self.release = release
      self.events = events
      self.seenBy = seenBy
    }
  }
  public var id: GroupID
  /// The client's exception and message.
  public var title: String
  /// A crash, a hang or a logged error.
  public var outcome: Outcome
  public var events: Int
  /// How many different installs, or of a server callers, those of its reports that are kept are of.
  public var seenBy: Int
  /// The newest release first.
  public var byRelease: [Of]

  public init(
    id: GroupID, title: String, outcome: Outcome, events: Int, seenBy: Int,
    byRelease: [Of]
  ) {
    self.id = id
    self.title = title
    self.outcome = outcome
    self.events = events
    self.seenBy = seenBy
    self.byRelease = byRelease
  }
}

/// A report of a group.
public struct GroupReport: Equatable, Sendable {
  public var id: ReportID
  public var receivedAt: Timestamp
  /// When it happened, by its sender's corrected clock.
  public var at: Timestamp
  public var release: ReleaseID
  public var instance: String
  /// In a file, or in its row.
  public var isBodyKept: Bool
  public var traceID: String?

  public init(
    id: ReportID, receivedAt: Timestamp, at: Timestamp, release: ReleaseID, instance: String,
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
