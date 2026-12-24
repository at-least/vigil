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
