public import Domain
import Foundation
import OneSQLite

/// The rows that a page of a sweep deleted, or that its pages have so far.
public struct Swept: Equatable, Sendable {
  public var reports = 0
  public var operations = 0
  public var lines = 0
  public var batches = 0
  public var minutes = 0
  /// Of `group_installs`: an install that met a group in an hour.
  public var installs = 0
  /// Of `runs`.
  public var runs = 0
  /// The rows of an hour's counts that were added to their day's.
  public var hoursFolded = 0
  /// The rows of a whole day's counts, past `countedDays`.
  public var countedDays = 0
  /// Those nobody registered and no call named for the kept days, whose counts by the hour go with them.
  public var releases = 0
  /// Those that no event was counted of for the kept days, with no count by the hour left.
  public var groups = 0
  /// Of `run_ends`: those that no run and no count by the hour is left of.
  public var runEnds = 0

  public init() {}

  public static func += (sum: inout Swept, page: Swept) {
    sum.reports += page.reports
    sum.operations += page.operations
    sum.lines += page.lines
    sum.batches += page.batches
    sum.minutes += page.minutes
    sum.installs += page.installs
    sum.runs += page.runs
    sum.hoursFolded += page.hoursFolded
    sum.countedDays += page.countedDays
    sum.releases += page.releases
    sum.groups += page.groups
    sum.runEnds += page.runEnds
  }
}

/// The most rows a page of the sweep deletes of each table of what batches brought (`arrivedTables`), but for a batch of
/// more, which is a page of its own, or of the counts together; and the most that a page of a project's deletion deletes of
/// all its tables together, of which it lists as many rows at the most to find those that refer to them. Measured on the
/// machine that `passRunsLongAfter` names: a page of a sweep took 16 ms. Of the deletion of a project of a million groups, each with
/// two shares and a release, in a traced run beside other work: a page took 60 ms, 40 of them with the write lock held and 19 in
/// the checkpoint after it. The longest, 735 ms, held it for 229 ms and was in the checkpoint for 506, and 679 ms of it were
/// waits for the disk's syncs, on both sides. That of a run without the tracer was 1,311 ms.
public let rowsAPage = 2_000

extension WriteTx {
  /// Deletes the next page of what is past its keeping: the reports, their launches, operations, lines and batches that
  /// arrived before `bound`, the start of a day, and after the last of them the counts of the minutes before it
  /// (installs by its hour), and then the groups that no event was counted of since (`sweepGroups`), and the releases
  /// that nobody registered and no call named since (`sweepReleases`), which both hold what timed batches brought too: a pass
  /// of `sweepTimedPage` comes before. Nil once no such row is left: that call deletes the tool calls and what the projects and the
  /// services stored of the days before it, and the operations' names that no count is left of. A body's file is left for its day's
  /// directory to take.
  public func sweepPage(before bound: Timestamp, rows: Int) throws -> Swept? {
    if let arrivedBefore = try read.pageOfArrivals(before: bound, rows: rows) {
      return try sweepArrivals(before: arrivedBefore)
    }
    let counts = try sweepCounts(before: bound, rows: rows)
    if counts != Swept() { return counts }
    if let groups = try sweepGroups(before: bound.day, rows: rows) { return groups }
    if let releases = try sweepReleases(before: bound.day, rows: rows) { return releases }
    for statement in lastSwept(before: bound) { try db.execute(statement) }
    return nil
  }

  /// Every table's to one time, so what is left is what a whole sweep to that time leaves: a batch's rows, which all have
  /// the time it arrived at, go together.
  private func sweepArrivals(before time: Timestamp) throws -> Swept {
    var swept = Swept()
    // lines first: a context line goes with its report or operation by cascade, which `execute` does not count
    swept.lines = try db.execute(arrivalsSwept("lines", before: time))
    swept.reports = try db.execute(arrivalsSwept("reports", before: time))
    // a launch arrived with its reports, so none of them is left
    try db.execute(arrivalsSwept("batch_launches", before: time))
    swept.operations = try db.execute(arrivalsSwept("operations", before: time))
    swept.batches = try db.execute(arrivalsSwept("batches", before: time))
    return swept
  }

  /// In no order of their minutes: a row holds all that was counted in its minute, and what reads minutes one by one asks
  /// for none before the bound.
  private func sweepCounts(before time: Timestamp, rows: Int) throws -> Swept {
    var swept = Swept()
    for table in minuteTables where swept.minutes < rows {
      swept.minutes += try db.execute(
        countsSwept(table, before: time.minute, limit: rows - swept.minutes))
    }
    if swept.minutes < rows {
      swept.minutes += try db.execute(
        operationMinutesSwept(before: time.minute, limit: rows - swept.minutes))
    }
    if swept.minutes < rows {
      swept.installs = try db.execute(
        installsSwept(before: time.hour, limit: rows - swept.minutes))
    }
    return swept
  }
}

extension ReadTx {
  /// The time up to which a page of the sweep deletes the rows that arrived before `bound`: at most `rows` of each table,
  /// but one batch whole, however many it brought. Nil where none is left.
  func pageOfArrivals(before bound: Timestamp, rows: Int) throws -> Timestamp? {
    func arrival(after skipped: Int) throws -> Int64? {
      try arrivedTables.compactMap { table -> Int64? in
        try db.value(arrivalQuery(table, before: bound, after: skipped))
      }.min()
    }
    guard let oldest = try arrival(after: 0) else { return nil }
    guard let next = try arrival(after: rows) else { return bound }
    return Timestamp(rawValue: max(next, oldest + 1))
  }
}

/// The tables of what batches brought, each row with the time its batch arrived at.
let arrivedTables: [SQL] = ["lines", "reports", "batch_launches", "operations", "batches"]

/// When the row that `skipped` others came before arrived.
func arrivalQuery(_ table: SQL, before bound: Timestamp, after skipped: Int) -> SQL {
  """
  SELECT received_at FROM \(sql: table) WHERE received_at < \(bound.rawValue)
  ORDER BY received_at LIMIT 1 OFFSET \(skipped)
  """
}

/// The deletion of one of `arrivedTables`' rows. SQLite looks for what refers to each, by its foreign key.
func arrivalsSwept(_ table: SQL, before time: Timestamp) -> SQL {
  "DELETE FROM \(sql: table) WHERE received_at < \(time.rawValue)"
}

/// The tables of counts a minute that are read by release and minute. `operation_minutes` is read by its names.
let minuteTables: [SQL] = ["exposure_minutes", "error_minutes", "unsymbolicated_minutes"]

/// The deletion of one of `minuteTables`' rows, sought in each release that there is.
func countsSwept(_ table: SQL, before minute: Int64, limit: Int) -> SQL {
  """
  DELETE FROM \(sql: table) WHERE rowid IN (SELECT rowid FROM \(sql: table)
  WHERE release_id IN (SELECT id FROM releases) AND minute < \(minute) LIMIT \(limit))
  """
}

/// The deletion of `group_installs`' rows, sought in each release that there is.
func installsSwept(before hour: Int64, limit: Int) -> SQL {
  """
  DELETE FROM group_installs WHERE rowid IN (SELECT rowid FROM group_installs
  WHERE release_id IN (SELECT id FROM releases) AND hour < \(hour) LIMIT \(limit))
  """
}

/// The deletion of `operation_minutes`' rows, sought under each name that there is. The limit is a query deeper, as SQLite
/// seeks no row by a list of whole keys that has one.
func operationMinutesSwept(before minute: Int64, limit: Int) -> SQL {
  """
  DELETE FROM operation_minutes WHERE (service_id, name, minute, release_id, origin_service_id) IN (SELECT * FROM (
  SELECT kept.service_id, kept.name, kept.minute, kept.release_id, kept.origin_service_id
  FROM (SELECT service_id, name FROM operation_names UNION ALL SELECT id, \(otherOperations) FROM services) AS named
  CROSS JOIN operation_minutes AS kept ON kept.service_id = named.service_id AND kept.name = named.name
  AND kept.minute < \(minute) LIMIT \(limit)))
  """
}

/// The deletions of the sweep's last transaction, which no page bounds: of the names that no operation came under for the
/// kept days, each of which gives its place to another, a service having `maxOperationNames` at the most; and of the days
/// of the services, of the projects and of the tools, a few rows each a day.
func lastSwept(before time: Timestamp) -> [SQL] {
  [
    """
    DELETE FROM operation_names WHERE NOT EXISTS (SELECT 1 FROM operation_minutes
    WHERE service_id = operation_names.service_id AND name = operation_names.name)
    """,
    "DELETE FROM service_days WHERE day < \(time.day)",
    "DELETE FROM project_days WHERE day < \(time.day)",
    "DELETE FROM tool_days WHERE day < \(time.day)",
  ]
}
