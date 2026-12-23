public import Domain
import OneSQLite

/// What `ReadTx.operationParts` sums apart.
public enum OperationPartKind: Sendable {
  case release, hour

  fileprivate var column: SQL {
    switch self {
    case .release: "release_id"
    case .hour: "minute / 60"
    }
  }
}

/// The read of `ReadTx.operationNames`: the names are named, so that each one's minutes are sought and not all the
/// service's.
func operationNamesQuery(service: ServiceID, window: Window, skip: Int, limit: Int) -> SQL {
  """
  SELECT name, COUNT(*) OVER () AS among FROM operation_minutes WHERE service_id = \(service.rawValue)
  AND name IN (SELECT name FROM operation_names WHERE service_id = \(service.rawValue)
  UNION ALL SELECT \(otherOperations))
  AND minute BETWEEN \(window.minutes.lowerBound) AND \(window.minutes.upperBound)
  GROUP BY name ORDER BY SUM(problems) DESC, SUM(count) DESC, name LIMIT \(limit) OFFSET \(skip)
  """
}

/// The read of `ReadTx.problemReasons`.
func problemReasonsQuery(service: ServiceID, name: String, window: Window, limit: Int) -> SQL {
  """
  SELECT outcome, reason, COUNT(*) AS kept, MAX(id), trace_id FROM operations INDEXED BY operations_problems
  WHERE service_id = \(service.rawValue) AND name = \(name)
  AND release_id IN (SELECT id FROM releases WHERE service_id = \(service.rawValue)) AND problem AND counts
  AND received_at BETWEEN \(window.first.rawValue) AND \(window.last.rawValue)
  GROUP BY outcome, reason ORDER BY kept DESC, outcome, reason LIMIT \(limit)
  """
}

/// The three reads of `ReadTx.operationParts`: the newest parts with their problems, then of the parts from the oldest of
/// those on their runs and the weights of their durations.
func operationPartsQueries(
  service: ServiceID, name: String, window: Window, by kind: OperationPartKind, limit: Int
) -> (problems: SQL, runs: (_ oldest: Int64) -> SQL, weights: (_ oldest: Int64) -> SQL) {
  let rows: SQL = """
    service_id = \(service.rawValue) AND name = \(name)
    AND minute BETWEEN \(window.minutes.lowerBound) AND \(window.minutes.upperBound)
    """
  let part = kind.column
  return (
    """
    SELECT \(sql: part) AS part, SUM(problems) AS problems FROM operation_minutes WHERE \(sql: rows)
    GROUP BY part ORDER BY part DESC LIMIT \(limit)
    """,
    { oldest in
      """
      SELECT \(sql: part) AS part, origin_service_id, SUM(count) AS runs, SUM(failed) AS failed,
      SUM(over_budget) AS over_budget FROM operation_minutes
      WHERE \(sql: rows) AND \(sql: part) >= \(oldest) GROUP BY part, origin_service_id ORDER BY part, origin_service_id
      """
    },
    { oldest in
      """
      SELECT \(sql: part) AS part, origin_service_id, CAST(bucket.key AS INTEGER) AS bucket,
      SUM(bucket.value) AS weight FROM operation_minutes, json_each(operation_minutes.durations) AS bucket
      WHERE \(sql: rows) AND \(sql: part) >= \(oldest) GROUP BY part, origin_service_id, bucket.key
      ORDER BY part, origin_service_id, bucket.key
      """
    }
  )
}

extension ReadTx {
  /// The service's operations with a run or a problem in the window, those with most problems first, then most runs,
  /// past the first `skip`, at most `limit`; and how many there are in all.
  public func operationNames(service: ServiceID, window: Window, skip: Int, limit: Int) throws
    -> (names: [String], among: Int)
  {
    let rows = try db.rows(
      operationNamesQuery(service: service, window: window, skip: skip, limit: limit))
    return (
      try rows.map { try $0["name"] }, try rows.first.map { try $0["among"] } ?? 0
    )
  }

  public func hasOperation(_ name: String, service: ServiceID) throws -> Bool {
    try db.value(
      """
      SELECT \(name) = \(otherOperations) OR EXISTS (SELECT 1 FROM operation_names
      WHERE service_id = \(service.rawValue) AND name = \(name))
      """) ?? false
  }

  /// The operation's runs and problems in the window by release or by hour, the newest first, at most `limit`.
  public func operationParts(
    service: ServiceID, name: String, window: Window, by kind: OperationPartKind, limit: Int
  ) throws -> [OperationPart] {
    let queries = operationPartsQueries(
      service: service, name: name, window: window, by: kind, limit: limit)
    let problems = try db.rows(queries.problems).map {
      (part: try $0["part"] as Int64, problems: WholeCount(problems: try $0["problems"]))
    }
    guard let oldest = problems.last?.part else { return [] }
    let sums = try db.rows(queries.runs(oldest)).map { row in
      (
        part: try row["part"] as Int64, origin: try row.raw("origin_service_id") as ServiceID,
        runs: try row["runs"] as Int, failed: try row["failed"] as Int,
        overBudget: try row["over_budget"] as Int
      )
    }
    let weights = try db.rows(queries.weights(oldest)).map { row in
      (
        part: try row["part"] as Int64, origin: try row.raw("origin_service_id") as ServiceID,
        bucket: try row["bucket"] as Int, weight: Estimated(weight: try row["weight"])
      )
    }
    return problems.map { part, problems in
      var durations = DurationHistogram()
      for row in weights where row.part == part {
        durations.add(row.weight, toBucket: row.bucket)
      }
      return OperationPart(
        part: part,
        origins: sums.filter { $0.part == part }.map { row in
          let weight = weights.filter { $0.part == part && $0.origin == row.origin }
            .reduce(0) { $0 + $1.weight.weight }
          return OperationPart.Origin(
            count: Counted(
              sampled: Sampled(records: row.runs), estimated: Estimated(weight: weight)),
            failed: Sampled(records: row.failed), overBudget: Sampled(records: row.overBudget))
        }, problems: problems, durations: durations)
    }
  }

  /// Why the operation's kept problems that arrived in the window were ones, most first, at most `limit`.
  public func problemReasons(service: ServiceID, name: String, window: Window, limit: Int) throws
    -> [ProblemReason]
  {
    try db.rows(problemReasonsQuery(service: service, name: name, window: window, limit: limit)).map
    {
      row in
      ProblemReason(
        outcome: try row.raw("outcome"), reason: try row["reason"], kept: try row["kept"],
        newestTraceID: try row["trace_id"])
    }
  }
}
