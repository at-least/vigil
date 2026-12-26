/// The sum of the weights of the records sampled: what they stand for, which a rate's exposure reads (6.3).
public struct Estimated: Equatable, Sendable, Codable {
  public var weight: Double

  public init(weight: Double) {
    self.weight = weight
  }

  /// The weight of one record sampled at `rate`, which stands for 1/rate records.
  public init(sampledAt rate: SamplingRate) {
    self.weight = 1 / rate.rawValue
  }

  // a bare number wherever it is written
  public init(from decoder: any Decoder) throws {
    weight = try decoder.singleValueContainer().decode(Double.self)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(weight)
  }
}

/// The most a row of counts holds of the problems counted: what is added past it leaves the row at it. SQLite's SUM fails
/// past an Int64, and with it what asked it: it takes nine billion rows of this many to come
/// there.
public let maxStoredCount = 1_000_000_000

/// Whether `count` problems, of one row or summed over some, may be fewer than came, as a row that holds the most was added
/// no more: what shows it says it as at least that many, which is true of a sum of whole rows as well.
public func isAtLeast(_ count: Int) -> Bool {
  count >= maxStoredCount
}
