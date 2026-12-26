/// The SDKs' four severities, in rising order. A record of another word is none the server keeps: ingest counts it
/// unreadable.
public enum Severity: String, Equatable, Sendable, Codable, Comparable, CaseIterable {
  case info, warn, error, fatal

  private var rank: Int {
    switch self {
    case .info: 0
    case .warn: 1
    case .error: 2
    case .fatal: 3
    }
  }

  public static func < (a: Severity, b: Severity) -> Bool {
    a.rank < b.rank
  }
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
