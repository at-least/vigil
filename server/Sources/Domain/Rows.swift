/// What the surfaces read back, as values: Store fills them from its rows, so HTTP and the CLI never import Store.
public struct Project: Equatable, Sendable {
  public var id: ProjectID
  public var slug: String

  public init(id: ProjectID, slug: String) {
    self.id = id
    self.slug = slug
  }
}

public struct IngestKey: Equatable, Sendable {
  public var key: String
  public var projectID: ProjectID
  public var kind: IngestKeyKind
  public var createdAt: Timestamp

  public init(key: String, projectID: ProjectID, kind: IngestKeyKind, createdAt: Timestamp) {
    self.key = key
    self.projectID = projectID
    self.kind = kind
    self.createdAt = createdAt
  }
}

public struct APIToken: Equatable, Sendable {
  public var name: TokenName
  public var scope: TokenScope
  public var createdAt: Timestamp

  public init(name: TokenName, scope: TokenScope, createdAt: Timestamp) {
    self.name = name
    self.scope = scope
    self.createdAt = createdAt
  }
}

/// Rows batches wrote, apart by whether a lower rate would have left them out: a problem of the sample too, as one from
/// outside it is stored while the keep rule keeps it, a few of a name in a release and an hour (server/SPEC.md 6.3).
public struct RowsWritten: Equatable, Sendable {
  /// Every one: reports with the lines beside them, a process's own lines, what came from outside the sample and a debug
  /// build's rows come whatever the rate.
  public var all: Int
  /// Those of them that came with a production install or a trace in the sample, but for its reports.
  public var sampled: Int
  /// How many `sampled` would have been at a rate of 1.
  public var whole: Double

  public static let none = RowsWritten(all: 0, sampled: 0, whole: 0)

  public init(all: Int, sampled: Int, whole: Double) {
    self.all = all
    self.sampled = sampled
    self.whole = whole
  }

  /// Adds rows that came only as they were sampled at `rate`, nil for rows that come whatever it is.
  public mutating func add(_ rows: Int, sampledAt rate: SamplingRate?) {
    all += rows
    if let rate {
      sampled += rows
      whole += Double(rows) * Estimated(sampledAt: rate).weight
    }
  }
}

/// The rows a service's batches wrote on a day, by the service whose rate sampled them.
public struct DayOfRows: Equatable, Sendable {
  public struct Origin: Equatable, Sendable {
    public var service: String
    /// Its rate now, which need not be the one its rows were sampled at.
    public var rate: SamplingRate
    public var rows: RowsWritten

    public init(service: String, rate: SamplingRate, rows: RowsWritten) {
      self.service = service
      self.rate = rate
      self.rows = rows
    }
  }
  /// Days since the epoch, UTC.
  public var day: Int64
  /// The most sampled rows first.
  public var origins: [Origin]

  public init(day: Int64, origins: [Origin]) {
    self.day = day
    self.origins = origins
  }
}

public struct ToolCallCount: Equatable, Sendable {
  public var tool: String
  public var token: String
  public var calls: Int
  /// The bytes of the calls' answers, refusals among them.
  public var bytes: Int

  public init(tool: String, token: String, calls: Int, bytes: Int) {
    self.tool = tool
    self.token = token
    self.calls = calls
    self.bytes = bytes
  }
}

public struct GroupHour: Equatable, Sendable {
  public var hour: Int64
  public var events: Int

  public init(hour: Int64, events: Int) {
    self.hour = hour
    self.events = events
  }
}

public struct GroupInstalls: Equatable, Sendable, Codable {
  public var installs: Int
  /// An hour of a release held `installsPerHour`, so there were at least `installs`.
  public var isAtLeast: Bool

  public init(installs: Int, isAtLeast: Bool) {
    self.installs = installs
    self.isAtLeast = isAtLeast
  }
}
