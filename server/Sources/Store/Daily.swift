public import Domain
import Foundation
import OneSQLite

/// The groups and the operations of a project's week to open untracked findings of, in the order they are opened in.
public struct UntrackedCandidates: Equatable, Sendable {
  var project: ProjectID
  var from: Timestamp
  var to: Timestamp
  var groups: [GroupID] = []
  var operations: [OperationName] = []

  public var isEmpty: Bool { groups.isEmpty && operations.isEmpty }
}

/// The rows that a page of a sweep deleted, or that its pages have so far.
public struct Swept: Equatable, Sendable {
  public var reports = 0
  public var operations = 0
  public var lines = 0
  public var batches = 0
  public var minutes = 0
  /// Of `group_installs`: an install that met a group in an hour.
  public var installs = 0

  public init() {}

  public static func += (sum: inout Swept, page: Swept) {
    sum.reports += page.reports
    sum.operations += page.operations
    sum.lines += page.lines
    sum.batches += page.batches
    sum.minutes += page.minutes
    sum.installs += page.installs
  }
}

/// The most rows a page of the sweep deletes of each table of what batches brought (`arrivedTables`), but for a batch of
/// more, which is a page of its own, or of the counts together, and the most a page of a project's deletion does. Measured
/// where `passRunsLongAfter` says: a page of a sweep took 16 ms.
public let rowsAPage = 2_000

/// Whether a row of `deploys` has a verdict to come that may find something: one that holds its verdict back for a fix
/// alone (`waitsFor`) has had sessions enough and found nothing, and may wait past the week the daily pass reads.
let isYetToJudge: SQL = """
  json_array_length(deploys.verification, '$.watching.waitsFor') = 0
  """

/// Whether a row of `deploys` may yet open a row of `groups` new in its release: its next look does, with the commits that
/// may have brought it, whatever the verdict waits for, but where its last look left one of its kind out, as then none of
/// its looks opens another (`maxNamedOfARule`).
let isYetToOpenItsNew: SQL = """
  CASE WHEN \(sql: isLoggedError)
  THEN json_extract(deploys.verification, '$.watching.newErrorsLeftOut.loggedErrors')
  ELSE json_extract(deploys.verification, '$.watching.newErrorsLeftOut.crashesAndHangs') END = 0
  """

/// Whether a row of `groups` is of the kind `FaultKind.loggedError`; each other is a crash's or a hang's.
let isLoggedError: SQL = "groups.outcome = \(Outcome.loggedError.rawValue)"

/// The minute a deploy's window after begins at. An app's release is a deploy once it is registered and live, so what its
/// installs met before that is in no window, and no verdict judges it.
let firstMinuteJudged: SQL = "deploys.at / 60000000"

/// The groups that no finding names and no watching deploy is yet to judge, of those with events in the minutes among
/// `rows` of `error_minutes`, as the daily pass takes them: crashes and hangs before logged errors, then the most events
/// first, then the oldest. Those events are added up first, and by themselves; the `+` lets a finding be sought in
/// `findings_by_group`, whose values are of no column.
private func unnamedGroupsQuery(among rows: SQL, minutes: ClosedRange<Int64>, limit: Int) -> SQL {
  """
  WITH week AS MATERIALIZED (SELECT group_id, SUM(count) AS events FROM error_minutes
  WHERE \(sql: rows) AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound) GROUP BY group_id)
  SELECT groups.id, groups.service_id, week.events FROM week JOIN groups ON groups.id = week.group_id
  WHERE NOT EXISTS (SELECT 1 FROM findings WHERE json_extract(subject, '$.group.id') = +groups.id)
  AND NOT EXISTS (SELECT 1 FROM error_minutes JOIN deploys ON deploys.release_id = error_minutes.release_id
  WHERE error_minutes.group_id = groups.id AND deploys.previous_id IS NOT NULL
  AND error_minutes.minute >= \(sql: firstMinuteJudged)
  AND CASE WHEN groups.first_release_id = deploys.release_id THEN \(sql: isYetToOpenItsNew)
  ELSE \(sql: isYetToJudge) END)
  ORDER BY \(sql: isLoggedError), week.events DESC, groups.id LIMIT \(limit)
  """
}

/// The read of `ReadTx.unnamedGroups`.
func unnamedGroupsQuery(project: ProjectID, minutes: ClosedRange<Int64>, limit: Int) -> SQL {
  unnamedGroupsQuery(
    among:
      "release_id IN (SELECT id FROM releases WHERE service_id IN (\(sql: servicesOf(project))))",
    minutes: minutes, limit: limit)
}

/// The read of `ReadTx.unnamedWeek` of a group, in the transaction the daily pass opens its finding in.
func unnamedGroupQuery(_ group: GroupID, minutes: ClosedRange<Int64>) -> SQL {
  unnamedGroupsQuery(
    among: """
      group_id = \(group.rawValue)
      AND release_id IN (SELECT release_id FROM group_releases WHERE group_id = \(group.rawValue))
      """, minutes: minutes, limit: 1)
}

extension ReadTx {
  /// The project's first groups and operations of the week from `from` to `to` to open findings of, as many as it has
  /// room for under `mostOpen`, in the order of `FaultKind`; where it has none, none of its week is read. An existing
  /// crash is an agent's work as much as a new one: `mostOpen` bounds the backlog, not a threshold of age or count.
  public func untrackedCandidates(
    of project: ProjectID, from: Timestamp, to: Timestamp, mostOpen: Int
  ) throws -> UntrackedCandidates {
    let minutes = from.minute...to.minute
    var candidates = UntrackedCandidates(project: project, from: from, to: to)
    let room = mostOpen - (try openUntrackedCount(project: project))
    if room > 0 {
      candidates.groups = try unnamedGroups(project: project, minutes: minutes, limit: room)
    }
    let left = room - candidates.groups.count
    if left > 0 {
      candidates.operations = try unnamedOperations(project: project, minutes: minutes, limit: left)
    }
    return candidates
  }

  /// The first `limit` of the project's groups with events in the minutes that the daily pass is to open findings of:
  /// those no finding names and no watching deploy is yet to judge, in the order it opens them.
  func unnamedGroups(project: ProjectID, minutes: ClosedRange<Int64>, limit: Int) throws
    -> [GroupID]
  {
    try db.rows(unnamedGroupsQuery(project: project, minutes: minutes, limit: limit)).map {
      try $0.raw("id")
    }
  }

  /// The group's week from `from` to `to`, while it is one of `unnamedGroups`: nil once a finding names it or a deploy
  /// is to judge it.
  func unnamedWeek(of group: GroupID, from: Timestamp, to: Timestamp) throws -> Untracked? {
    let minutes = from.minute...to.minute
    return try db.row(unnamedGroupQuery(group, minutes: minutes)).map { row in
      Untracked(
        subject: .group(
          group,
          installs: try groupInstalls(
            group,
            hours: minutes.lowerBound.floorDivided(by: 60)...minutes.upperBound.floorDivided(by: 60)
          )),
        events: try row["events"],
        exposure: try exposedUnits(service: try row.raw("service_id"), minutes: minutes),
        from: from, to: to)
    }
  }

  /// The project's open untracked findings.
  func openUntrackedCount(project: ProjectID) throws -> Int {
    try db.value(
      """
      SELECT COUNT(*) FROM findings WHERE project_id = \(project.rawValue)
      AND 'untracked' IN (json_extract(subject, '$.group.rule'), json_extract(subject, '$.operation.rule'))
      AND \(sql: isOpen)
      """) ?? 0
  }

  /// The deploys still watching, oldest first.
  public func watchingDeploys() throws -> [WatchedDeploy] {
    try db.rows(watchingDeploysQuery).map(WatchedDeploy.init(row:))
  }
}

extension WriteTx {
  /// Opens the findings of the candidates at the end of their week, each looked at again: since they were read a deploy
  /// may have been made that is to judge one, or an agent may have reopened a finding.
  public func openUntracked(_ candidates: UntrackedCandidates, mostOpen: Int, by author: String)
    throws -> [(finding: FindingID, subject: Untracked.Subject)]
  {
    let (project, from, to) = (candidates.project, candidates.from, candidates.to)
    let room = max(0, mostOpen - (try read.openUntrackedCount(project: project)))
    let weeks =
      try candidates.groups.compactMap { try read.unnamedWeek(of: $0, from: from, to: to) }
      + candidates.operations.compactMap { try read.unnamedWeek(of: $0, from: from, to: to) }
    return try weeks.prefix(room).map { week in
      (try openUntracked(project: project, week, by: author, at: to), week.subject)
    }
  }

  /// Deletes the next page of what is past its keeping: the reports, their launches, operations, lines and batches that
  /// arrived before `eventsBefore`, and after the last of them the counts of the minutes before `aggregatesBefore`
  /// (installs by its hour). Nil once no such row is left: that call deletes the tool calls and the services' rows of the
  /// days before its day, and the operations' names that no count is left of. A body's file is left for its day's
  /// directory to take.
  public func sweepPage(eventsBefore: Timestamp, aggregatesBefore: Timestamp, rows: Int) throws
    -> Swept?
  {
    if let arrivedBefore = try read.pageOfArrivals(before: eventsBefore, rows: rows) {
      return try sweepArrivals(before: arrivedBefore)
    }
    let counts = try sweepCounts(before: aggregatesBefore, rows: rows)
    if counts != Swept() { return counts }
    // a name no operation came under for the kept days gives its place to another
    try db.execute(
      """
      DELETE FROM operation_names WHERE NOT EXISTS (SELECT 1 FROM operation_minutes
      WHERE service_id = operation_names.service_id AND name = operation_names.name)
      """)
    try db.execute("DELETE FROM service_days WHERE day < \(aggregatesBefore.day)")
    try db.execute("DELETE FROM tool_days WHERE day < \(aggregatesBefore.day)")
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

/// The read of `ReadTx.watchingDeploys`, which the daily pass and each status make.
let watchingDeploysQuery: SQL = """
  SELECT \(sql: watchedColumns) FROM deploys JOIN releases ON releases.id = deploys.release_id
  JOIN services ON services.id = releases.service_id WHERE \(sql: isWatching) ORDER BY deploys.at
  """
