public import Domain
import OneSQLite

/// Until when what the timed batches brought is kept, at a pass of the sweep.
public struct TimedKeeping: Equatable, Sendable {
  /// The runs that began before are deleted, and the `ok` ones of what is no flow.
  public var runsBefore: Timestamp
  public var soundRunsBefore: Timestamp
  /// The ids of the batches that arrived before.
  public var batchesBefore: Timestamp
  /// The hours before are added into the first of their day.
  public var hoursBefore: Int64
  /// The days' rows before that hour are deleted, and the names of flows whose rule was said before.
  public var countsBefore: Int64

  public init(at now: Timestamp) {
    let day: Int64 = 86_400_000_000
    func ago(_ days: Int) -> Int64 { now.day - Int64(days) }
    runsBefore = Timestamp(rawValue: ago(keptDays) * day)
    soundRunsBefore = Timestamp(rawValue: ago(soundRunDays) * day)
    batchesBefore = now.adding(-Int64(timedBatchDays) * day)
    hoursBefore = ago(keptDays) * 24
    countsBefore = ago(countedDays) * 24
  }
}

extension WriteTx {
  /// Deletes or folds the next page of what the timed batches brought and that is past its keeping, `rows` rows at the most, or
  /// answers nil once none is left. A page is one transaction, and one that folds takes each hour's row away as it adds it to
  /// its day's: so after any page, and wherever a pass stops, each run, event and launch stands in one row. The groups and the
  /// releases go in `sweepPage`, whose pass comes after this one's end: a release has none of its runs then.
  public func sweepTimedPage(_ keeping: TimedKeeping, rows: Int) throws -> Swept? {
    var swept = Swept()
    for statement in [
      soundRunsSwept(before: keeping.soundRunsBefore, limit: rows),
      runsSwept(before: keeping.runsBefore, limit: rows),
    ] {
      swept.runs = try db.execute(statement)
      if swept.runs > 0 { return swept }
    }
    swept.batches = try db.execute(timedBatchesSwept(before: keeping.batchesBefore, limit: rows))
    if swept.batches > 0 { return swept }
    swept.hoursFolded = try foldRunHours(before: keeping.hoursBefore, limit: rows)
    if swept.hoursFolded > 0 { return swept }
    for table in [groupHours, launchHours] {
      swept.hoursFolded = try fold(table, before: keeping.hoursBefore, limit: rows)
      if swept.hoursFolded > 0 { return swept }
    }
    for table in [runHours, launchHours] {
      swept.countedDays = try db.execute(
        table.daysSwept(before: keeping.countsBefore, limit: rows))
      if swept.countedDays > 0 { return swept }
    }
    swept.countedDays = try deleteGroupHours(
      groupHours.daysSwept(before: keeping.countsBefore, limit: rows))
    if swept.countedDays > 0 { return swept }
    for statement in lastOfTimedSwept(keeping) { try db.execute(statement) }
    return nil
  }

  /// Runs a deletion of rows of `group_hours`, and says of each group that has none left so (`has_hours`), by which the sweep
  /// finds it: answers how many rows went.
  func deleteGroupHours(_ deletion: SQL) throws -> Int {
    let deleted: [Int64] = try db.values("\(sql: deletion) RETURNING group_id")
    guard !deleted.isEmpty else { return 0 }
    try db.execute(
      """
      UPDATE groups SET has_hours = 0 WHERE id IN (\(sql: idsListed(try storedJSON(deleted))))
      AND NOT EXISTS (SELECT 1 FROM group_hours WHERE group_id = groups.id)
      """)
    return deleted.count
  }

  /// Adds a page of the hours' runs into their days', and answers how many rows it took away. Each day's row is read and
  /// written once for all the hours of the page.
  private func foldRunHours(before hour: Int64, limit: Int) throws -> Int {
    let hours = try db.rows(runHours.unfolded(before: hour, limit: limit, reading: ", durations"))
    // lookup: what is added to a day's row, found by its key
    var days: [DayOfAnEnd: RunDurations] = [:]
    for row in hours {
      let hour: Int64 = try row["hour"]
      let day = DayOfAnEnd(
        end: try row.raw("end_id"), release: try row.raw("release_id"), hour: hour - hour % 24)
      let durations: RunDurations = try row.json("durations")
      days[day, default: RunDurations()] += durations
      try db.execute(
        """
        DELETE FROM run_hours WHERE end_id = \(day.end.rawValue) AND release_id = \(day.release.rawValue)
        AND hour = \(hour)
        """)
    }
    for (day, durations) in days {
      try addRuns(durations, of: day.end, release: day.release, hour: day.hour)
    }
    return hours.count
  }

  /// The same of a table whose counts SQLite adds up.
  private func fold(_ table: CountedHours, before hour: Int64, limit: Int) throws -> Int {
    guard try db.row(table.unfolded(before: hour, limit: 1)) != nil else { return 0 }
    // the rows that the first statement makes are of a day's first hour, so the second takes away those that the first added up
    try db.execute(table.folded(before: hour, limit: limit))
    return try db.execute(table.foldedAway(before: hour, limit: limit))
  }
}

private struct DayOfAnEnd: Hashable {
  var end: RunEndID
  var release: ReleaseID
  var hour: Int64
}

/// A table of counts by the hour. Its rows of a day's first hour hold, once the day is older than `keptDays`, the whole day.
struct CountedHours: Sendable {
  let name: String
  /// Its key's columns before the hour.
  let owner: SQL
  /// The columns that count.
  let counts: [String]

  /// The first rows before `hour` that are not in their day's: the same ones wherever it stands, and in an index of those alone.
  func unfolded(before hour: Int64, limit: Int, reading more: SQL = "") -> SQL {
    """
    SELECT \(sql: owner), hour\(sql: more) FROM \(identifier: name) WHERE \(sql: isNoDays) AND hour < \(hour)
    ORDER BY hour, \(sql: owner) LIMIT \(limit)
    """
  }

  func folded(before hour: Int64, limit: Int) -> SQL {
    let columns = list(counts) { "\(identifier: $0)" }
    let sums = list(counts) { "MIN(SUM(\(identifier: $0)), \(maxStoredCount))" }
    let additions = list(counts) { added(to: $0) }
    return """
      INSERT INTO \(identifier: name) (\(sql: owner), hour, \(sql: columns))
      SELECT \(sql: owner), hour - hour % 24, \(sql: sums) FROM \(identifier: name)
      WHERE (\(sql: owner), hour) IN (SELECT * FROM (\(sql: unfolded(before: hour, limit: limit))))
      GROUP BY \(sql: owner), hour - hour % 24
      ON CONFLICT DO UPDATE SET \(sql: additions)
      """
  }

  func foldedAway(before hour: Int64, limit: Int) -> SQL {
    """
    DELETE FROM \(identifier: name)
    WHERE (\(sql: owner), hour) IN (SELECT * FROM (\(sql: unfolded(before: hour, limit: limit))))
    """
  }

  func daysSwept(before hour: Int64, limit: Int) -> SQL {
    """
    DELETE FROM \(identifier: name) WHERE (\(sql: owner), hour) IN (SELECT * FROM (
    SELECT \(sql: owner), hour FROM \(identifier: name) WHERE \(sql: isADays) AND hour < \(hour) LIMIT \(limit)))
    """
  }

  private func list(_ columns: [String], _ written: (String) -> SQL) -> SQL {
    columns.dropFirst().reduce(written(columns[0])) { "\(sql: $0), \(sql: written($1))" }
  }
}

/// Whether a row of counts is not of its day's first hour, or is, as the partial indexes over both say it.
let isNoDays: SQL = "hour % 24 <> 0"
let isADays: SQL = "hour % 24 = 0"

let runHours = CountedHours(name: "run_hours", owner: "end_id, release_id", counts: ["runs"])
let groupHours = CountedHours(
  name: "group_hours", owner: "group_id, release_id", counts: ["events"])
let launchHours = CountedHours(
  name: "launch_hours", owner: "release_id", counts: ["launches", "crashed"])

/// The deletion of the `ok` runs of what is no flow, sought under each such end that there is.
func soundRunsSwept(before time: Timestamp, limit: Int) -> SQL {
  """
  DELETE FROM runs WHERE id IN (SELECT old.id FROM run_names CROSS JOIN run_ends ON run_ends.name_id = run_names.id
  CROSS JOIN runs AS old ON old.end_id = run_ends.id AND old.at < \(time.rawValue)
  WHERE run_names.kind <> \(RunKind.flow.rawValue) AND run_ends.outcome = \(RunOutcome.ok.rawValue) LIMIT \(limit))
  """
}

func runsSwept(before time: Timestamp, limit: Int) -> SQL {
  "DELETE FROM runs WHERE id IN (SELECT id FROM runs WHERE at < \(time.rawValue) LIMIT \(limit))"
}

func timedBatchesSwept(before time: Timestamp, limit: Int) -> SQL {
  """
  DELETE FROM batches WHERE rowid IN (SELECT rowid FROM batches INDEXED BY batches_timed
  WHERE is_timed AND received_at < \(time.rawValue) LIMIT \(limit))
  """
}

/// The deletions of a sweep's last transaction, which no page bounds: of the ends that no run and no count is left of, which
/// each give their place to another, then of the names without one, but for a flow whose rule was said in the days that are
/// counted; and of the days' bounds. A service's names and their ends are bounded (`RunEnds`).
func lastOfTimedSwept(_ keeping: TimedKeeping) -> [SQL] {
  [
    """
    DELETE FROM run_ends WHERE NOT EXISTS (SELECT 1 FROM runs WHERE end_id = run_ends.id)
    AND NOT EXISTS (SELECT 1 FROM run_hours WHERE end_id = run_ends.id)
    """,
    """
    DELETE FROM run_names WHERE NOT EXISTS (SELECT 1 FROM run_ends WHERE name_id = run_names.id)
    AND (rule_from IS NULL OR rule_from < \(keeping.countsBefore * 3_600_000_000))
    """,
    "DELETE FROM sender_days WHERE day < \(keeping.runsBefore.day)",
  ]
}
