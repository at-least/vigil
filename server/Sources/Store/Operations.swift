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

/// One release's operations of a name, as a brief lists them.
public struct OperationOfRelease: Equatable, Sendable {
  public var version: String
  public var build: String
  public var counts: OperationCounts
}

/// A problem operation, as a brief's sample shows it.
public struct SampledOperation: Equatable, Sendable {
  public var id: OperationID
  public var version: String
  public var build: String
  public var instance: String
  public var traceID: String
  public var spanID: String
  public var startedAt: Timestamp
  public var receivedAt: Timestamp
  public var durationMicroseconds: Int64
  public var outcome: OperationOutcome
  public var reason: String?
  public var attributes: [Attribute]
  /// It failed, or passed its time budget.
  public var isProblem: Bool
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
  /// those that arrived from the start of `now`'s hour on.
  public func keptProblems(
    service: ServiceID, name: String, release: ReleaseID, at now: Timestamp, enough: Int
  ) throws -> (inRelease: Int, thisHour: Int) {
    let start = now.hour * 3_600_000_000
    func kept(from: Int64) throws -> Int {
      try db.value(
        keptProblemsQuery(
          service: service, name: name, release: release, from: from, enough: enough)) ?? 0
    }
    return (
      try kept(from: 0), try kept(from: start)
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

/// The read of `ReadTx.keptProblems`: those that arrived at `from` or later.
func keptProblemsQuery(
  service: ServiceID, name: String, release: ReleaseID, from: Int64, enough: Int
) -> SQL {
  """
  SELECT COUNT(*) FROM (SELECT 1 FROM operations WHERE service_id = \(service.rawValue) AND name = \(name)
  AND release_id = \(release.rawValue) AND problem AND counts AND received_at >= \(from)
  LIMIT \(enough))
  """
}

/// The read of `ReadTx.failureReasons`: a failed operation is always a problem, so the index of those serves it, and the
/// name's every run that ended ok is not read.
func failureReasonsQuery(service: ServiceID, name: String, limit: Int) -> SQL {
  """
  SELECT reason, COUNT(*) AS count, COUNT(*) OVER () AS among FROM operations INDEXED BY operations_problems
  WHERE service_id = \(service.rawValue) AND name = \(name) AND problem AND counts
  AND outcome = \(OperationOutcome.failed.rawValue) AND reason IS NOT NULL
  GROUP BY reason ORDER BY count DESC, reason LIMIT \(limit)
  """
}

/// How many rows a read has whatever its limit, which each of its rows says as `among`.
func among(_ rows: [SQLiteRow]) throws -> Int {
  try rows.first.map { try $0["among"] } ?? 0
}

/// The sums of `operation_minutes` rows an `OperationCounts` is read from, its durations apart.
private let operationSums: SQL = """
  SUM(operation_minutes.count) AS runs, SUM(operation_minutes.failed + operation_minutes.over_budget) AS failed,
  SUM(operation_minutes.problems) AS problems
  """

/// The rows of `operation_minutes` a deploy's look compares of a name: the other releases' in the minutes `before`, and
/// `release`'s in the minutes `after`.
func operationSides(
  service: ServiceID, name: String, release: ReleaseID, before: ClosedRange<Int64>,
  after: ClosedRange<Int64>
) -> [SQL] {
  let of: SQL = """
    operation_minutes.service_id = \(service.rawValue) AND operation_minutes.name = \(name)
    """
  return [
    """
    \(sql: of) AND release_id <> \(release.rawValue)
    AND minute BETWEEN \(before.lowerBound) AND \(before.upperBound)
    """,
    """
    \(sql: of) AND release_id = \(release.rawValue)
    AND minute BETWEEN \(after.lowerBound) AND \(after.upperBound)
    """,
  ]
}

/// The rows of `operation_minutes` of a name in one release.
func ofRelease(_ release: ReleaseID, service: ServiceID, name: String) -> SQL {
  "service_id = \(service.rawValue) AND name = \(name) AND release_id = \(release.rawValue)"
}

/// The reads of an `OperationCounts` over the rows of `operation_minutes` that `rows` selects.
func operationSumsQuery(where rows: SQL) -> SQL {
  "SELECT \(sql: operationSums) FROM operation_minutes WHERE \(sql: rows)"
}

func operationDurationsQuery(where rows: SQL) -> SQL {
  """
  SELECT CAST(bucket.key AS INTEGER) AS bucket, SUM(bucket.value) AS weight
  FROM operation_minutes, json_each(operation_minutes.durations) AS bucket WHERE \(sql: rows)
  GROUP BY bucket.key ORDER BY 1
  """
}

/// The read of the runs by origin over the rows of `operation_minutes` that `rows` selects.
func originRunsQuery(where rows: SQL) -> SQL {
  """
  SELECT origin_service_id, \(sql: operationSums),
  SUM((SELECT COALESCE(SUM(value), 0.0) FROM json_each(operation_minutes.durations))) AS estimated
  FROM operation_minutes WHERE \(sql: rows) GROUP BY origin_service_id ORDER BY origin_service_id
  """
}

/// The operations that no finding of their failures names and no watching deploy is yet to judge, of those with a problem
/// in the minutes among `rows` of `operation_minutes`, as the daily pass takes them: the most problems first, then by
/// service and name. Those past the cap are one operation, which no deploy's verdict judges.
private func unnamedOperationsQuery(among rows: SQL, minutes: ClosedRange<Int64>, limit: Int) throws
  -> SQL
{
  """
  WITH week AS MATERIALIZED (SELECT service_id, name, SUM(problems) AS problems FROM operation_minutes
  WHERE \(sql: rows) AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)
  GROUP BY service_id, name HAVING SUM(problems) > 0)
  SELECT service_id, name FROM week WHERE (service_id, name) NOT IN (
  SELECT json_extract(subject, '$.operation.service'), json_extract(subject, '$.operation.name') FROM findings
  WHERE json_extract(subject, '$.operation.rule')
    IN (SELECT value FROM json_each(\(try storedJSON(OperationRule.untracked.ofTheSameFault)))))
  AND (name = \(otherOperations) OR NOT EXISTS (SELECT 1 FROM deploys JOIN operation_minutes AS judged
  ON judged.release_id = deploys.release_id WHERE judged.service_id = week.service_id
  AND judged.name = week.name AND judged.problems > 0 AND deploys.previous_id IS NOT NULL
  AND judged.minute >= \(sql: firstMinuteJudged)
  AND \(sql: isYetToJudge)))
  ORDER BY week.problems DESC, service_id, name LIMIT \(limit)
  """
}

/// The read of `ReadTx.unnamedOperations`: the names of operations are sought first, as the table's key has them before
/// the minute.
func unnamedOperationsQuery(project: ProjectID, minutes: ClosedRange<Int64>, limit: Int) throws
  -> SQL
{
  try unnamedOperationsQuery(
    among: """
      service_id IN (\(sql: servicesOf(project)))
      AND name IN (SELECT name FROM operation_names WHERE service_id IN (\(sql: servicesOf(project)))
      UNION SELECT \(otherOperations))
      """, minutes: minutes, limit: limit)
}

/// The read of `ReadTx.unnamedWeek` of an operation, in the transaction the daily pass opens its finding in.
func unnamedOperationQuery(_ operation: OperationName, minutes: ClosedRange<Int64>) throws -> SQL {
  try unnamedOperationsQuery(
    among: "service_id = \(operation.service.rawValue) AND name = \(operation.name)",
    minutes: minutes, limit: 1)
}

/// The reads of `ReadTx.newestPastTheOperationNames`.
func isPastTheOperationNamesQuery(service: ServiceID, minutes: ClosedRange<Int64>) -> SQL {
  """
  SELECT EXISTS (SELECT 1 FROM operation_minutes WHERE service_id = \(service.rawValue)
  AND name = \(otherOperations) AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound))
  """
}

func newestPastTheOperationNamesQuery(service: ServiceID) -> SQL {
  """
  SELECT attributes FROM operations WHERE service_id = \(service.rawValue)
  AND name = \(otherOperations) AND counts ORDER BY id DESC LIMIT 200
  """
}

/// The read of the releases of `ReadTx.operationByRelease`: the name's minutes are read once, and not again for each
/// release the service ever had that ran nothing of the name.
func operationReleasesQuery(service: ServiceID, name: String, limit: Int) -> SQL {
  """
  SELECT id, version, build, COUNT(*) OVER () AS among FROM releases WHERE id IN (SELECT release_id
  FROM operation_minutes WHERE service_id = \(service.rawValue) AND name = \(name)) ORDER BY id DESC LIMIT \(limit)
  """
}

/// The reads of `ReadTx.sampleOperations`.
func sampleOperationsQueries(service: ServiceID, name: String, problemsAlone: Bool, newest: Int)
  -> (first: SQL, newest: SQL)
{
  let read: SQL = """
    SELECT operations.id, releases.version, releases.build, operations.instance, operations.trace_id,
    operations.span_id, operations.started_at, operations.received_at, operations.duration_us, operations.outcome,
    operations.reason, operations.attributes, operations.problem FROM operations
    JOIN releases ON releases.id = operations.release_id
    WHERE operations.service_id = \(service.rawValue) AND operations.name = \(name) AND operations.counts
    AND (operations.problem OR (\(!problemsAlone) AND operations.sampled))
    """
  return (
    "\(sql: read) ORDER BY operations.id LIMIT 1",
    "\(sql: read) ORDER BY operations.id DESC LIMIT \(newest)"
  )
}

extension ReadTx {
  /// The service's operations with a run in either window, by name: the other releases' in the minutes `before`,
  /// `release`'s in the minutes `after`. Those past the cap are left out, as no deploy rule judges them.
  public func operationWindows(
    service: ServiceID, release: ReleaseID, before: ClosedRange<Int64>, after: ClosedRange<Int64>
  ) throws -> [OperationWindow] {
    let names = try db.rows(
      """
      SELECT name FROM operation_names WHERE service_id = \(service.rawValue) ORDER BY name
      """
    ).map { try $0["name"] as String }
    return try names.compactMap { name -> OperationWindow? in
      let sides = operationSides(
        service: service, name: name, release: release, before: before, after: after)
      let counts = try sides.map { try operationCounts(where: $0) }
      guard counts != [.none, .none] else { return nil }
      let byOrigin = try sides.map { try originRuns(where: $0) }
      let origins = Set(byOrigin.joined().map(\.origin)).sorted { $0.rawValue < $1.rawValue }
      func runs(_ side: Int, _ origin: ServiceID) -> OriginRuns {
        byOrigin[side].first { $0.origin == origin }?.runs ?? .none
      }
      return OperationWindow(
        name: name, before: counts[0], after: counts[1],
        origins: try origins.map {
          OriginWindow(
            before: runs(0, $0), after: try seen($0, runs(1, $0), since: after.lowerBound))
        })
    }
  }

  /// The release's operations of the name in the minutes by origin: those with a run there, and each of `origins`.
  public func operationOrigins(
    service: ServiceID, name: String, release: ReleaseID, minutes: ClosedRange<Int64>,
    origins: [ServiceID]
  ) throws -> [OriginSeen] {
    let runs = try originRuns(
      where: """
        service_id = \(service.rawValue) AND name = \(name) AND release_id = \(release.rawValue)
        AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)
        """)
    return try Set(runs.map(\.origin) + origins).sorted { $0.rawValue < $1.rawValue }.map {
      origin in
      try seen(
        origin, runs.first { $0.origin == origin }?.runs ?? .none, since: minutes.lowerBound)
    }
  }

  private func seen(_ origin: ServiceID, _ runs: OriginRuns, since minute: Int64) throws
    -> OriginSeen
  {
    let settings: ServiceSettings? = try db.row(
      "SELECT settings FROM services WHERE id = \(origin.rawValue)")?.json("settings")
    guard let settings else {
      fatalError(
        "origin \(origin.rawValue) of an operation's runs has no row in services, which operation_minutes' foreign key names"
      )
    }
    return OriginSeen(
      origin: origin, runs: runs,
      leastRate: settings.leastRate(since: Timestamp(rawValue: minute * 60_000_000)))
  }

  private func originRuns(where rows: SQL) throws -> [(origin: ServiceID, runs: OriginRuns)] {
    try db.rows(originRunsQuery(where: rows)).map { row in
      (
        try row.raw("origin_service_id"),
        OriginRuns(
          count: Counted(
            sampled: Sampled(records: try row["runs"]),
            estimated: Estimated(weight: try row["estimated"])),
          failed: Sampled(records: try row["failed"]))
      )
    }
  }

  /// The release's operations of the name in the minutes.
  public func operationCounts(
    service: ServiceID, name: String, release: ReleaseID, minutes: ClosedRange<Int64>
  ) throws -> OperationCounts {
    try operationCounts(
      where: """
        service_id = \(service.rawValue) AND name = \(name) AND release_id = \(release.rawValue)
        AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)
        """)
  }

  private func operationCounts(where rows: SQL) throws -> OperationCounts {
    guard
      let sums = try db.row(operationSumsQuery(where: rows)),
      let runs = try sums["runs"] as Int?
    else { return .none }
    var durations = DurationHistogram()
    if runs > 0 {
      for row in try db.rows(operationDurationsQuery(where: rows)) {
        durations.add(Estimated(weight: try row["weight"]), toBucket: try row["bucket"])
      }
    }
    return OperationCounts(
      count: Counted(sampled: Sampled(records: runs), estimated: durations.total),
      failed: Sampled(records: try sums["failed"]),
      problems: WholeCount(problems: try sums["problems"]), durations: durations)
  }

  /// The first `limit` of the project's operations with a problem in the minutes that the daily pass is to open findings
  /// of: those no finding of their failures names and no watching deploy is yet to judge, in the order it opens them.
  func unnamedOperations(project: ProjectID, minutes: ClosedRange<Int64>, limit: Int) throws
    -> [OperationName]
  {
    try db.rows(unnamedOperationsQuery(project: project, minutes: minutes, limit: limit)).map {
      OperationName(service: try $0.raw("service_id"), name: try $0["name"])
    }
  }

  /// The operation's week from `from` to `to`, while it is one of `unnamedOperations`: nil once a finding of its failures
  /// names it or a deploy is to judge it.
  func unnamedWeek(of operation: OperationName, from: Timestamp, to: Timestamp) throws
    -> Untracked?
  {
    let minutes = from.minute...to.minute
    guard try db.row(unnamedOperationQuery(operation, minutes: minutes)) != nil else { return nil }
    let counts = try operationCounts(
      where: """
        service_id = \(operation.service.rawValue) AND name = \(operation.name)
        AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)
        """)
    return Untracked(
      subject: .operation(service: operation.service, name: operation.name),
      events: counts.problems.problems, exposure: counts.count, from: from, to: to)
  }

  /// The names of the service's operations past `maxOperationNames` that came last, newest first, at most `limit`; nil
  /// when none was past them in the minutes.
  public func newestPastTheOperationNames(
    of service: ServiceID, minutes: ClosedRange<Int64>, limit: Int
  ) throws -> [String]? {
    let isPast: Bool? = try db.value(
      isPastTheOperationNamesQuery(service: service, minutes: minutes))
    guard isPast == true else { return nil }
    // one name may fill the newest rows, so they are read past the limit; the names are for a person to know them by
    let recent = try db.rows(newestPastTheOperationNamesQuery(service: service)).compactMap { row in
      try (row.json("attributes") as [Attribute]).first { $0.key == ownNameAttribute }?.value
    }
    var newest: [String] = []
    for name in recent where newest.count < limit && !newest.contains(name) {
      newest.append(name)
    }
    return newest
  }

  /// The operation's counts by release, the newest release last, at most the `limit` newest of them.
  public func operationByRelease(service: ServiceID, name: String, limit: Int) throws
    -> Listed<OperationOfRelease>
  {
    let releases = try db.rows(operationReleasesQuery(service: service, name: name, limit: limit))
    let counted = try releases.map { row in
      OperationOfRelease(
        version: try row["version"], build: try row["build"],
        counts: try operationCounts(
          where: ofRelease(try row.raw("id"), service: service, name: name)))
    }
    return Listed(counted.reversed(), of: try among(releases))
  }

  /// The reasons the kept failed operations of the name gave, most first, at most `limit` of them.
  public func failureReasons(service: ServiceID, name: String, limit: Int) throws -> Listed<
    (reason: String, count: Int)
  > {
    let rows = try db.rows(failureReasonsQuery(service: service, name: name, limit: limit))
    return Listed(
      try rows.map { (reason: try $0["reason"], count: try $0["count"]) }, of: try among(rows))
  }

  /// The kept problem operations of the name, or with them the sampled ones when `problemsAlone` is false (never one sent as
  /// a problem's context, which no rule read): the first and the newest
  /// `newest`, oldest first.
  public func sampleOperations(
    service: ServiceID, name: String, problemsAlone: Bool, newest: Int
  ) throws -> [SampledOperation] {
    let read = sampleOperationsQueries(
      service: service, name: name, problemsAlone: problemsAlone, newest: newest)
    let rows = try db.rows(read.first) + db.rows(read.newest).reversed()
    var samples: [SampledOperation] = []
    for row in rows {
      let id: OperationID = try row.raw("id")
      guard !samples.contains(where: { $0.id == id }) else { continue }
      samples.append(
        SampledOperation(
          id: id, version: try row["version"], build: try row["build"],
          instance: try row["instance"], traceID: try row["trace_id"],
          spanID: try row["span_id"],
          startedAt: try row.raw("started_at"), receivedAt: try row.raw("received_at"),
          durationMicroseconds: try row["duration_us"], outcome: try row.raw("outcome"),
          reason: try row["reason"], attributes: try row.json("attributes"),
          isProblem: try row["problem"]))
    }
    return samples
  }
}
