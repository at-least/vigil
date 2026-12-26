public import Domain
import Foundation
import OneSQLite

/// One operation as ingest counts it.
public struct CountedOperation: Equatable, Sendable {
  /// The name it is stored under (`WriteTx.operationName`).
  public var name: String
  public var durationMicroseconds: Int64
  public var failed: Bool
  public var overBudget: Bool
  /// What it stands for; nil of one from an install or a trace outside the sample, which is a problem alone.
  public var weight: Estimated?
  /// The service whose rate sampled it.
  public var origin: ServiceID

  public init(
    name: String, durationMicroseconds: Int64, failed: Bool, overBudget: Bool, weight: Estimated?,
    origin: ServiceID
  ) {
    self.name = name
    self.durationMicroseconds = durationMicroseconds
    self.failed = failed
    self.overBudget = overBudget
    self.weight = weight
    self.origin = origin
  }
}

extension WriteTx {
  /// The name an operation of the service is stored and counted under: its own while the service has fewer than
  /// `maxOperationNames` others, else `otherOperations`.
  public func operationName(_ name: String, service: ServiceID) throws -> String {
    try db.execute(
      """
      INSERT INTO operation_names (service_id, name) SELECT \(service.rawValue), \(name)
      WHERE \(name) <> \(otherOperations)
      AND (SELECT COUNT(*) FROM operation_names WHERE service_id = \(service.rawValue)) < \(maxOperationNames)
      ON CONFLICT DO NOTHING
      """)
    let held: Bool =
      try db.value(
        """
        SELECT EXISTS (SELECT 1 FROM operation_names WHERE service_id = \(service.rawValue)
        AND name = \(name))
        """) ?? false
    return held ? name : otherOperations
  }

  /// Counts a production operation in the minute `now` falls in: as one run with its duration when it was sampled, and
  /// as a problem when it failed, passed its budget or came from outside the sample.
  public func countOperation(
    _ operation: CountedOperation, service: ServiceID, release: ReleaseID, at now: Timestamp
  ) throws {
    let isSampled = operation.weight != nil
    let isProblem = operation.failed || operation.overBudget || !isSampled
    let bucket = "$.\"\(durationBucket(of: operation.durationMicroseconds))\""
    let weight = operation.weight?.weight ?? 0
    let durations: SQL = isSampled ? "json_set('{}', \(bucket), \(weight))" : "'{}'"
    let durationsAdded: SQL =
      isSampled
      ? """
      json_set(durations, \(bucket), COALESCE(json_extract(durations, \(bucket)), 0) + \(weight))
      """ : "durations"
    try db.execute(
      """
      INSERT INTO operation_minutes (service_id, name, minute, release_id, origin_service_id, count, failed,
      over_budget, durations, problems)
      VALUES (\(service.rawValue), \(operation.name), \(now.minute), \(release.rawValue),
      \(operation.origin.rawValue), \(isSampled ? 1 : 0), \(isSampled && operation.failed ? 1 : 0),
      \(isSampled && operation.overBudget && !operation.failed ? 1 : 0), \(sql: durations), \(isProblem ? 1 : 0))
      ON CONFLICT DO UPDATE SET count = count + excluded.count, failed = failed + excluded.failed,
      over_budget = over_budget + excluded.over_budget, durations = \(sql: durationsAdded),
      \(sql: added(to: "problems"))
      """)
  }
}

extension WriteTx {
  /// Adds `count` problems of the name in the minute `now` falls in: those from outside the sample a server counted and
  /// sent no record of.
  public func countProblems(
    _ count: Int, of name: String, origin: ServiceID, service: ServiceID, release: ReleaseID,
    at now: Timestamp
  ) throws {
    try db.execute(
      """
      INSERT INTO operation_minutes (service_id, name, minute, release_id, origin_service_id, count, failed,
      over_budget, durations, problems)
      VALUES (\(service.rawValue), \(name), \(now.minute), \(release.rawValue), \(origin.rawValue), 0, 0, 0,
      '{}', \(count))
      ON CONFLICT DO UPDATE SET \(sql: added(to: "problems"))
      """)
  }
}

extension ReadTx {
  /// The name's problem operations of the release whose rows are kept, those past `enough` left uncounted, and of them
  /// those that arrived in `now`'s hour: after a step back of the clock some may have come in a later one.
  public func keptProblems(
    service: ServiceID, name: String, release: ReleaseID, at now: Timestamp, enough: Int
  ) throws -> (inRelease: Int, thisHour: Int) {
    let start = now.hour * 3_600_000_000
    func kept(in arrivals: Range<Int64>) throws -> Int {
      try db.value(
        keptProblemsQuery(
          service: service, name: name, release: release, in: arrivals, enough: enough)) ?? 0
    }
    return (
      try kept(in: 0..<Int64.max), try kept(in: start..<start + 3_600_000_000)
    )
  }

  /// Whether the service's span is stored.
  public func isStored(_ span: SpanRef, of service: ServiceID) throws -> Bool {
    try db.value(
      """
      SELECT EXISTS (SELECT 1 FROM operations WHERE service_id = \(service.rawValue)
      AND trace_id = \(span.traceID) AND span_id = \(span.spanID))
      """) ?? false
  }
}

/// The read of `ReadTx.keptProblems`: those that arrived in the microseconds `arrivals`.
func keptProblemsQuery(
  service: ServiceID, name: String, release: ReleaseID, in arrivals: Range<Int64>, enough: Int
) -> SQL {
  """
  SELECT COUNT(*) FROM (SELECT 1 FROM operations WHERE service_id = \(service.rawValue) AND name = \(name)
  AND release_id = \(release.rawValue) AND problem AND counts
  AND received_at >= \(arrivals.lowerBound) AND received_at < \(arrivals.upperBound)
  LIMIT \(enough))
  """
}
