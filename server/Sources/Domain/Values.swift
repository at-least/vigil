/// Microseconds since the epoch, so a nanosecond `Date` never meets a microsecond column.
public struct Timestamp: RawRepresentable, Hashable, Comparable, Sendable, Codable {
  public var rawValue: Int64

  public init(rawValue: Int64) {
    self.rawValue = rawValue
  }

  public static func < (a: Timestamp, b: Timestamp) -> Bool {
    a.rawValue < b.rawValue
  }

  /// The time of a millisecond count from outside, nil past what Int64 microseconds can say.
  public init?(exactMilliseconds milliseconds: Int64) {
    let (product, overflow) = milliseconds.multipliedReportingOverflow(by: 1_000)
    guard !overflow else { return nil }
    self.init(rawValue: product)
  }

  /// The time of a millisecond count a caller gave as a bound, held to what Int64 microseconds can say.
  public init(clampingMilliseconds milliseconds: Int64) {
    self.init(
      rawValue: Timestamp(exactMilliseconds: milliseconds)?.rawValue
        ?? (milliseconds < 0 ? .min : .max))
  }

  /// The start of an hour since the epoch, held to what Int64 microseconds can say.
  public init(clampingHours hours: Int64) {
    let (start, overflow) = hours.multipliedReportingOverflow(by: 3_600_000_000)
    self.init(rawValue: overflow ? (hours < 0 ? .min : .max) : start)
  }

  /// The time `span` microseconds later (earlier for a negative span), held to what Int64 microseconds can say.
  public func adding(_ span: Int64) -> Timestamp {
    let (sum, overflow) = rawValue.addingReportingOverflow(span)
    guard !overflow else { return Timestamp(rawValue: span < 0 ? .min : .max) }
    return Timestamp(rawValue: sum)
  }

  /// Milliseconds since the epoch, the wire's and the answers' unit, floored.
  public var milliseconds: Int64 { rawValue.floorDivided(by: 1_000) }
  /// Hours since the epoch, the counts' bucket.
  public var hour: Int64 { rawValue.floorDivided(by: 3_600_000_000) }
  /// Days since the epoch, UTC.
  public var day: Int64 { rawValue.floorDivided(by: 86_400_000_000) }
}

extension Int64 {
  public func floorDivided(by divisor: Int64) -> Int64 {
    let quotient = self / divisor
    return self % divisor < 0 ? quotient - 1 : quotient
  }
}

public struct ProjectID: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct ReleaseID: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct GroupID: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct CommitSHA: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: String
  public init(rawValue: String) { self.rawValue = rawValue }

  /// A commit's whole SHA as git prints it (`%H`, `rev-parse HEAD`): 40 hex digits, or 64 in a SHA-256 repository,
  /// lower-cased; nil for anything else, a short SHA among them, which matches no registered commit.
  public init?(sha text: String) {
    let hex = text.lowercased()
    guard hex.utf8.count == 40 || hex.utf8.count == 64,
      hex.utf8.allSatisfy({
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
          || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
      })
    else { return nil }
    rawValue = hex
  }
}

/// An API token's name: whose calls they are.
public struct TokenName: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: String
  public init(rawValue: String) { self.rawValue = rawValue }
}

public enum TokenScope: String, Sendable, Codable, CaseIterable {
  /// The release step: symbol files and registrations.
  case ci
  /// The agents' tools.
  case agent
}

public struct ReportID: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
}

/// A batch's launch, kept once for the reports it sent.
public struct BatchLaunchID: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
}

/// The bytes that `hex` writes in lower case, two digits each; nil for any other text.
public func bytes(ofHex hex: String) -> [UInt8]? {
  let digits = hex.utf8.compactMap { digit -> UInt8? in
    switch digit {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
    default: nil
    }
  }
  guard digits.count == hex.utf8.count, digits.count.isMultiple(of: 2) else { return nil }
  return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
}

/// Bytes as lower-case hex, two digits each: a secret, a hash.
public func lowercaseHex(_ bytes: some Sequence<UInt8>) -> String {
  bytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}
