public import Domain
import Foundation
import OneSQLite

/// The rows that a page of a sweep deleted, or that its pages have so far.
public struct Swept: Equatable, Sendable {
  public var reports = 0
  public var batches = 0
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
  /// Those of an app that nobody marked and of which nothing was met for the kept days, with their logs.
  public var problems = 0

  public init() {}

  public static func += (sum: inout Swept, page: Swept) {
    sum.reports += page.reports
    sum.batches += page.batches
    sum.runs += page.runs
    sum.hoursFolded += page.hoursFolded
    sum.countedDays += page.countedDays
    sum.releases += page.releases
    sum.groups += page.groups
    sum.runEnds += page.runEnds
    sum.problems += page.problems
  }
}

/// The most rows a page of the sweep deletes of each table of what batches brought (`arrivedTables`), but for a batch of
/// more, which is a page of its own, or of the others together; and the most that a page of a project's deletion deletes of
/// all its tables together, of which it lists as many rows at the most to find those that refer to them. Measured on an
/// Intel Core Ultra 7 270K Plus, on groups with three rows of other tables beside each: 16 ms for a page of a sweep, and 60 ms for one of a
/// deletion, whose longest took 1,311 ms, most of them waits for the disk.
///
/// A release goes whole, with all its rows, so a page takes the next one only where all of it fits, and one that has more rows than a
/// page goes in pages of its own, as nobody can name it from the first on. Of such a one each group goes out whole, which has a row a day of
/// `countedDays` there.
public let rowsAPage = 2_000

extension WriteTx {
  /// Deletes the next page of what is past its keeping by the day on which it arrived, or was last met or named: the reports and their
  /// launches that arrived before `bound`, the start of a day, then the groups that no event was counted of since
  /// (`sweepGroups`), and the releases that nobody registered and no call named since (`sweepReleases`). A pass of
  /// `sweepRunsPage` comes before. Nil once no such row is left: that call deletes the tool calls of the days before it. A
  /// body's file is left for its day's directory to take.
  public func sweepReportsPage(before bound: Timestamp, rows: Int) throws -> Swept? {
    if let arrivedBefore = try read.pageOfArrivals(before: bound, rows: rows) {
      return try sweepArrivals(before: arrivedBefore)
    }
    if let groups = try sweepGroups(before: bound.day, rows: rows) { return groups }
    if let releases = try sweepReleases(before: bound.day, rows: rows) { return releases }
    try db.execute(toolDaysSwept(before: bound))
    return nil
  }

  /// Both tables' to one time, so what is left is what a whole sweep to that time leaves: a launch and its reports, which all
  /// have the time their batch arrived at, go together.
  private func sweepArrivals(before time: Timestamp) throws -> Swept {
    var swept = Swept()
    swept.reports = try db.execute(arrivalsSwept("reports", before: time))
    // a launch arrived with its reports, so none of them is left
    try db.execute(arrivalsSwept("batch_launches", before: time))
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

/// The tables of what batches brought that is kept by the time its batch arrived at, which each row has.
let arrivedTables: [SQL] = ["reports", "batch_launches"]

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

/// The deletion of the tools' days, a few rows each a day, which no page bounds.
func toolDaysSwept(before time: Timestamp) -> SQL {
  "DELETE FROM tool_days WHERE day < \(time.day)"
}
