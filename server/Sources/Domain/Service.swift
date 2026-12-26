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
}

/// Which ingest key a client sent: every app binary holds an `app` key, and only a project's servers' environments a
/// `server` key, so one forged record from an app's key can neither make a server's service nor its release.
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
  /// When its newest batch arrived, nil of one that never sent: a registration makes one too.
  public var lastBatchAt: Timestamp?

  public init(
    id: ServiceID, project: ProjectID, name: String, kind: ServiceKind,
    lastBatchAt: Timestamp?
  ) {
    self.id = id
    self.project = project
    self.name = name
    self.kind = kind
    self.lastBatchAt = lastBatchAt
  }
}
