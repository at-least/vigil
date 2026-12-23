public import Domain

/// The operations a service's status names as those a deploy moved most: a guess, measured on no app.
public let maxMovedOperations = 3

/// An operation's share of failures and its p95, before a deploy and after it.
public struct MovedOperation: Equatable, Sendable {
  public struct Side: Equatable, Sendable {
    public var runs: Counted
    /// Of its runs, those that failed or passed their budget; nil of no run.
    public var failed: Double?
    /// In microseconds; nil of no run.
    public var p95: Int64?
  }
  public var name: String
  public var before: Side
  public var after: Side
}

/// Of `runs` by origin, the share that failed or passed their budget; nil of none. Each origin's failures sampled stand for
/// as many as its runs do, as each is sampled at a rate of its own (server/SPEC.md 6.3).
public func failureShare(of runs: [OriginRuns]) -> Double? {
  var all = 0.0
  var failed = 0.0
  for origin in runs where origin.count.sampled.records > 0 {
    let weight = origin.count.estimated.weight
    all += weight
    failed += weight * origin.failed.amount / origin.count.sampled.amount
  }
  return all > 0 ? failed / all : nil
}

/// The operations whose share of failures or p95 the deploy moved most, at most `limit`, the most moved first. A move
/// is the larger of the change of the share and the change of the p95 as a share of the larger p95, times the square
/// root of the runs sampled on the side that has fewer, as the noise of both shrinks with it: a rare operation's one
/// failure is no larger move than a tenth of a busy one's. A p95 that no rule calls slower either way (`isSlower`) did
/// not move, as it is read somewhere in its bucket; one with no run after the deploy moved neither.
public func movedMost(_ operations: [OperationWindow], limit: Int) -> [MovedOperation] {
  func side(_ counts: OperationCounts, _ origins: [OriginRuns]) -> MovedOperation.Side {
    MovedOperation.Side(
      runs: counts.count, failed: failureShare(of: origins),
      p95: counts.durations.percentile(0.95))
  }
  let moves = operations.compactMap { operation -> (size: Double, MovedOperation)? in
    let before = side(operation.before, operation.origins.map(\.before))
    let after = side(operation.after, operation.origins.map(\.after.runs))
    guard let failed = after.failed else { return nil }
    let sampled =
      before.failed == nil
      ? after.runs.sampled : min(before.runs.sampled, after.runs.sampled)
    var change = abs(failed - (before.failed ?? 0))
    if let one = before.p95, let other = after.p95,
      isSlower(one, than: other) || isSlower(other, than: one)
    {
      change = max(change, Double(abs(one - other)) / Double(max(one, other)))
    }
    let size = change * sampled.amount.squareRoot()
    guard size > 0 else { return nil }
    return (size, MovedOperation(name: operation.name, before: before, after: after))
  }
  return moves.sorted { ($1.size, $0.1.name) < ($0.size, $1.1.name) }.prefix(limit).map(\.1)
}
