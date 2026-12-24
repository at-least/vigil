/// The rows read of a list, its first or a later page's, and how many the whole of it has: what shows them says how many
/// it left out. A page past the list's end has none of either.
public struct Listed<Row> {
  public var rows: [Row]
  public var count: Int

  public init(_ rows: [Row], of count: Int) {
    self.rows = rows
    self.count = count
  }

  public func map<Other>(_ transform: (Row) throws -> Other) rethrows -> Listed<Other> {
    Listed<Other>(try rows.map(transform), of: count)
  }
}

extension Listed: Equatable where Row: Equatable {}
extension Listed: Sendable where Row: Sendable {}
extension Listed: Encodable where Row: Encodable {}
extension Listed: Decodable where Row: Decodable {}

/// A list held whole.
extension Listed: ExpressibleByArrayLiteral {
  public init(arrayLiteral rows: Row...) {
    self.init(rows, of: rows.count)
  }
}
