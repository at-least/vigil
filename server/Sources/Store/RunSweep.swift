public import Domain
import OneSQLite

/// Until when what the batches brought is kept, at a pass of the sweep.
public struct Keeping: Equatable, Sendable {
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
    batchesBefore = now.adding(-Int64(batchIDDays) * day)
    hoursBefore = ago(keptDays) * 24
    countsBefore = ago(countedDays) * 24
  }
}

/// Where a pass of `sweepRunsPage` goes on: each page gives the next one's. What goes by the end that it is of, or is an end, is
/// found by a walk of the ends in the order of their ids, a page of them at a time, so that no page passes again those that an
/// earlier one was through with: an app's key makes any number.
public enum SweepPlace: Equatable, Sendable {
  /// At the `ok` runs of what is no flow, of the ends after this one.
  case soundRuns(after: RunEndID)
  /// At what is found by its time.
  case byTime
  /// At the problems after this one, before the names and the groups that they hold.
  case problems(after: ProblemID)
  /// At the ends after this one, once nothing is left that would go first.
  case ends(after: RunEndID)

  /// No row has an id of 0.
  public static let start = SweepPlace.soundRuns(after: RunEndID(rawValue: 0))
}

extension WriteTx {
  /// Deletes or folds the next page of what the batches brought and that is past its keeping, and says where the next one
  /// goes on, or answers nil once none is left. A page takes `rows` rows at the most and passes as many ends. It is one
  /// transaction, and one that folds takes each hour's row away as it adds it to its day's: so after any page, and wherever a
  /// pass stops, each run, event and launch stands in one row. The groups and the releases go in `sweepReportsPage`, whose pass comes
  /// after this one's end: a release has none of its runs then.
  public func sweepRunsPage(
    _ keeping: Keeping, from place: SweepPlace, rows: Int
  ) throws -> (swept: Swept, next: SweepPlace)? {
    switch place {
    case .soundRuns(let passed):
      if let page = try ends(after: passed, atMost: rows) {
        var swept = Swept()
        swept.runs = try db.execute(
          soundRunsSwept(before: keeping.soundRunsBefore, of: page, limit: rows))
        // the ends of a page that is full may have more
        return (
          swept, .soundRuns(after: swept.runs < rows ? RunEndID(rawValue: page.upperBound) : passed)
        )
      }
      fallthrough
    case .byTime:
      if let swept = try sweepByTime(keeping, rows: rows) { return (swept, .byTime) }
      return try sweepRunsPage(keeping, from: .problems(after: ProblemID(rawValue: 0)), rows: rows)
    case .problems(let passed):
      if let page = try sweepProblems(keeping, after: passed, rows: rows) {
        return (page.swept, .problems(after: page.through))
      }
      return try sweepEnds(keeping, after: RunEndID(rawValue: 0), rows: rows)
    case .ends(let passed):
      return try sweepEnds(keeping, after: passed, rows: rows)
    }
  }

  /// The first and the last of the next `count` ends by their ids, nil where there is none.
  private func ends(after passed: RunEndID, atMost count: Int) throws -> ClosedRange<Int64>? {
    let ids: [Int64] = try db.values(
      "SELECT id FROM run_ends WHERE id > \(passed.rawValue) ORDER BY id LIMIT \(count)")
    guard let first = ids.first, let last = ids.last else { return nil }
    return first...last
  }

  /// The ends that no run and no count is left of, each of which gives its place to another, page by page, and after the last
  /// page what no page bounds.
  private func sweepEnds(
    _ keeping: Keeping, after passed: RunEndID, rows: Int
  ) throws -> (swept: Swept, next: SweepPlace)? {
    guard let page = try ends(after: passed, atMost: rows) else {
      for statement in lastOfRunsSwept(keeping) { try db.execute(statement) }
      return nil
    }
    var swept = Swept()
    swept.runEnds = try db.execute(endsSwept(among: page))
    return (swept, .ends(after: RunEndID(rawValue: page.upperBound)))
  }

  /// Nil once none is left.
  private func sweepByTime(_ keeping: Keeping, rows: Int) throws -> Swept? {
    var swept = Swept()
    swept.runs = try db.execute(runsSwept(before: keeping.runsBefore, limit: rows))
    if swept.runs > 0 { return swept }
    swept.batches = try db.execute(batchesSwept(before: keeping.batchesBefore, limit: rows))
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
    return swept.countedDays > 0 ? swept : nil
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
  /// written once for all the hours of the page, in the order of its key, the same in every process.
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
    let daysInOrder = days.sorted {
      ($0.key.end.rawValue, $0.key.release.rawValue, $0.key.hour)
        < ($1.key.end.rawValue, $1.key.release.rawValue, $1.key.hour)
    }
    for (day, durations) in daysInOrder {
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

/// The deletion of the `ok` runs of what is no flow, sought under each such one of `ends`, by their ids.
func soundRunsSwept(
  before time: Timestamp, of ends: ClosedRange<Int64>, limit: Int
) -> SQL {
  """
  DELETE FROM runs WHERE id IN (SELECT old.id FROM run_ends CROSS JOIN run_names ON run_names.id = run_ends.name_id
  CROSS JOIN runs AS old ON old.end_id = run_ends.id AND old.at < \(time.rawValue)
  WHERE run_ends.id BETWEEN \(ends.lowerBound) AND \(ends.upperBound)
  AND run_names.kind <> \(RunKind.flow.rawValue) AND run_ends.outcome = \(RunOutcome.ok.rawValue) LIMIT \(limit))
  """
}

func runsSwept(before time: Timestamp, limit: Int) -> SQL {
  "DELETE FROM runs WHERE id IN (SELECT id FROM runs WHERE at < \(time.rawValue) LIMIT \(limit))"
}

func batchesSwept(before time: Timestamp, limit: Int) -> SQL {
  """
  DELETE FROM batches WHERE rowid IN (SELECT rowid FROM batches INDEXED BY batches_by_arrival
  WHERE received_at < \(time.rawValue) LIMIT \(limit))
  """
}

func endsSwept(among ends: ClosedRange<Int64>) -> SQL {
  """
  DELETE FROM run_ends WHERE id BETWEEN \(ends.lowerBound) AND \(ends.upperBound)
  AND NOT EXISTS (SELECT 1 FROM runs WHERE end_id = run_ends.id)
  AND NOT EXISTS (SELECT 1 FROM run_hours WHERE end_id = run_ends.id)
  """
}

/// The deletions of a sweep's last transaction, which no page bounds: of the names without an end, but for a flow whose rule was
/// said in the days that are counted or that a problem is of; of the days' bounds; of the times in which vigil could not hear a server,
/// which no silence of a year and more reckons with; and of the servers' silences that ended before the runs that are kept; one that goes on has
/// no end and stays. All are few: a service
/// has `maxRunNames` names of production's, as many that debug builds alone ran, and `otherRuns`, a project two bounds for each kept day and one
/// absence a minute at the most, vigil as many of its own, and a service one silence at the most for each of its processes that was killed.
func lastOfRunsSwept(_ keeping: Keeping) -> [SQL] {
  [
    """
    DELETE FROM run_names WHERE NOT EXISTS (SELECT 1 FROM run_ends WHERE name_id = run_names.id)
    AND (rule_from IS NULL OR rule_from < \(keeping.countsBefore * 3_600_000_000))
    AND NOT EXISTS (SELECT 1 FROM problems WHERE name_id = run_names.id)
    """,
    "DELETE FROM sender_days WHERE day < \(keeping.runsBefore.day)",
    """
    DELETE FROM absences WHERE project_id IS NULL
    AND to_at < \(Timestamp(clampingHours: keeping.countsBefore).rawValue)
    """,
    """
    DELETE FROM absences WHERE project_id IN (SELECT id FROM projects)
    AND to_at < \(Timestamp(clampingHours: keeping.countsBefore).rawValue)
    """,
    """
    DELETE FROM silences WHERE service_id IN (SELECT id FROM services) AND from_at < \(keeping.runsBefore.rawValue)
    AND to_at < \(keeping.runsBefore.rawValue)
    """,
  ]
}
