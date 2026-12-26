/// The most that each count of a row holds: what is added past it leaves the row at it. SQLite's SUM fails
/// past an Int64, and with it what asked it: it takes nine billion rows of this many to come
/// there.
public let maxStoredCount = 1_000_000_000

/// Whether `count`, of one row or summed over some, may be fewer than came, as a row that holds the most was added
/// no more: what shows it says it as at least that many, which is true of a sum of whole rows as well.
public func isAtLeast(_ count: Int) -> Bool {
  count >= maxStoredCount
}
