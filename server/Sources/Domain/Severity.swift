/// The SDKs' four severities. A record of another word is none the server keeps: ingest counts it unreadable.
public enum Severity: String, Equatable, Sendable, Codable, CaseIterable {
  case info, warn, error, fatal
}

/// A key the app names and its value, kept in the order sent.
public struct Attribute: Equatable, Sendable, Codable {
  public var key: String
  public var value: String

  public init(key: String, value: String) {
    self.key = key
    self.value = value
  }
}
