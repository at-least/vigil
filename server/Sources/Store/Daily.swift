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
  /// Those nobody registered and no call named for the kept days.
  public var releases = 0
  /// Those that no event was counted of for the kept days and that no finding names.
  public var groups = 0

  public init() {}

  public static func += (sum: inout Swept, page: Swept) {
    sum.reports += page.reports
    sum.operations += page.operations
    sum.lines += page.lines
    sum.batches += page.batches
    sum.minutes += page.minutes
    sum.installs += page.installs
    sum.releases += page.releases
    sum.groups += page.groups
  }
}

/// The most rows a page of the sweep deletes of each table of what batches brought (`arrivedTables`), but for a batch of
/// more, which is a page of its own, or of the counts together; and the most that a page of a project's deletion deletes of
/// all its tables together, of which it lists as many rows at the most to find those that refer to them. Measured on the
/// machine that `passRunsLongAfter` names: a page of a sweep took 16 ms. Of the deletion of a project of a million groups, each with
/// two shares and a release, in a traced run beside other work: a page took 60 ms, 40 of them with the write lock held and 19 in
/// the checkpoint after it. The longest, 735 ms, held it for 229 ms and was in the checkpoint for 506, and 679 ms of it were
/// waits for the disk's syncs, on both sides. That of a run without the tracer was 1,311 ms.
///
/// A group or a release that the sweep takes goes whole in one page, so such a page takes no other once those that it has come to
/// the bound, and passes it by the rows of one at the most. Of a group these are its shares (`maxShareValues` and one of each
/// dimension) and a row for each release that met it; of a release its installs (`liveInstalls`), its ids
/// (`maxDebugIDsPerRelease`), and two for each group that was met in it, the row that goes and the group's own, which may change.
/// Those last are any number in time, by whoever has an app's key: it makes `maxNewReleasesPerDay` releases and
/// `maxNewGroupsPerDay` groups a day, and keeps each by one call or one error in the kept days. In one transaction, for which every
/// other write waits, a release that 30,000 groups were met in took 0.2 s, one of 365,000, a year's, 4.4 to 5 s, and a group that
/// 73,000 releases met, a year's, 0.05 s: on that machine, with the database in memory. So one with more of them than the bound
/// goes in pages of its own, after the first of which nobody can name it: the longest of that release's took 0.15 s.
public let rowsAPage = 2_000

/// The deploys, no baseline, that are yet to judge what their releases met, so a group or an operation of theirs is left to
/// their looks: `first_minute` is the minute the window after begins at. An app's release is a deploy once it is registered
/// and live, so what its installs met before that is in no window, and no verdict judges it. Each other column is whether
/// the deploy may find something of a kind. `judges`: one that holds its verdict back for a fix alone (`waitsFor`) has had
/// sessions enough and found nothing, and may wait past the week the daily pass reads. `opens_…`: a group new in its
/// release its next look opens, with the commits that may have brought it, whatever the verdict waits for, but where its
/// last look left one of the group's kind out, as then none of its looks opens another (`maxNamedOfARule`).
let yetToJudge: SQL = """
  yet_to_judge AS MATERIALIZED (SELECT release_id, at / 60000000 AS first_minute,
  json_array_length(verification, '$.watching.waitsFor') = 0 AS judges,
  json_extract(verification, '$.watching.newErrorsLeftOut.loggedErrors') = 0 AS opens_new_logged_errors,
  json_extract(verification, '$.watching.newErrorsLeftOut.crashesAndHangs') = 0 AS opens_new_crashes_and_hangs
  FROM deploys INDEXED BY deploys_watching WHERE \(sql: isWatching) AND previous_id IS NOT NULL)
  """

/// Whether a row of `groups` is of the kind `FaultKind.loggedError`; each other is a crash's or a hang's.
let isLoggedError: SQL = "groups.outcome = \(Outcome.loggedError.rawValue)"

/// Whether a row of `groups` is new in the release: it met the group first, and no release that is no longer kept did before
/// it, whose errors no commit of a later one brought.
func isNewIn(_ release: SQL) -> SQL {
  "(groups.first_release_id = \(sql: release) AND NOT groups.first_release_is_swept)"
}

/// Whether no finding names a row of `groups` and no deploy of `yetToJudge` is to judge it, which goes before. The `+` lets
/// a finding be sought in `findings_by_group`, whose values are of no column.
private let isGroupLeftToTheDailyPass: SQL = """
  NOT EXISTS (SELECT 1 FROM findings WHERE json_extract(subject, '$.group.id') = +groups.id)
  AND NOT EXISTS (SELECT 1 FROM yet_to_judge CROSS JOIN error_minutes
  ON error_minutes.group_id = groups.id AND error_minutes.release_id = yet_to_judge.release_id
  AND error_minutes.minute >= yet_to_judge.first_minute
  WHERE CASE WHEN NOT \(sql: isNewIn("yet_to_judge.release_id")) THEN judges
  WHEN \(sql: isLoggedError) THEN opens_new_logged_errors ELSE opens_new_crashes_and_hangs END)
  """

/// The read of `ReadTx.unnamedGroups`. The events of the minutes are added up first, and by themselves.
func unnamedGroupsQuery(project: ProjectID, minutes: ClosedRange<Int64>, limit: Int) -> SQL {
  """
  WITH week AS MATERIALIZED (SELECT group_id, SUM(count) AS events FROM error_minutes
  WHERE release_id IN (SELECT id FROM releases WHERE service_id IN (\(sql: servicesOf(project))))
  AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound) GROUP BY group_id),
  \(sql: yetToJudge)
  SELECT groups.id, groups.service_id, week.events FROM week JOIN groups ON groups.id = week.group_id
  WHERE \(sql: isGroupLeftToTheDailyPass)
  ORDER BY \(sql: isLoggedError), week.events DESC, groups.id LIMIT \(limit)
  """
}

/// The read of `ReadTx.isLeftToTheDailyPass` of a group.
func isGroupLeftQuery(_ group: GroupID) -> SQL {
  """
  WITH \(sql: yetToJudge) SELECT 1 FROM groups
  WHERE groups.id = \(group.rawValue) AND \(sql: isGroupLeftToTheDailyPass)
  """
}

extension ReadTx {
  /// What the daily pass is to open findings of: the first of the project's groups and operations of the week from `from`
  /// to `to`, each with its week, as many as there is room for under `mostOpen`, in the order of `FaultKind`; where there
  /// is none, none of the week is read. An existing crash is an agent's work as much as a new one: `mostOpen` bounds the
  /// backlog, not a threshold of age or count.
  public func untracked(
    of project: ProjectID, from: Timestamp, to: Timestamp, mostOpen: Int
  ) throws -> [Untracked] {
    let minutes = from.minute...to.minute
    let hours = from.hour...to.hour
    let room = mostOpen - (try openUntrackedCount(project: project))
    guard room > 0 else { return [] }
    // read once for all its groups: an app's key makes any number of its rows, one a minute of each release
    // lookup: by the group's service
    var exposures: [ServiceID: Counted] = [:]
    func exposure(of service: ServiceID) throws -> Counted {
      if let read = exposures[service] { return read }
      let read = try exposedUnits(service: service, minutes: minutes)
      exposures[service] = read
      return read
    }
    let groups = try unnamedGroups(project: project, minutes: minutes, limit: room).map {
      Untracked(
        subject: .group($0.group, installs: try groupInstalls($0.group, hours: hours)),
        events: $0.events, exposure: try exposure(of: $0.service), from: from, to: to)
    }
    guard groups.count < room else { return groups }
    let operations = try unnamedOperations(
      project: project, minutes: minutes, limit: room - groups.count
    ).map { operation in
      let counts = try operationCounts(
        where: """
          service_id = \(operation.service.rawValue) AND name = \(operation.name)
          AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)
          """)
      return Untracked(
        subject: .operation(service: operation.service, name: operation.name),
        events: counts.problems.problems, exposure: counts.count, from: from, to: to)
    }
    return groups + operations
  }

  /// The first `limit` of the project's groups with events in the minutes that are left to the daily pass, crashes and
  /// hangs before logged errors, then the most events first, then the oldest.
  func unnamedGroups(project: ProjectID, minutes: ClosedRange<Int64>, limit: Int) throws
    -> [(group: GroupID, service: ServiceID, events: Int)]
  {
    try db.rows(unnamedGroupsQuery(project: project, minutes: minutes, limit: limit)).map {
      (group: try $0.raw("id"), service: try $0.raw("service_id"), events: try $0["events"])
    }
  }

  /// Whether the group or the operation is still there, no finding names it and no deploy is yet to judge it.
  func isLeftToTheDailyPass(_ subject: Untracked.Subject) throws -> Bool {
    let query =
      switch subject {
      case .group(let group, _): isGroupLeftQuery(group)
      case .operation(let service, let name):
        try isOperationLeftQuery(OperationName(service: service, name: name))
      }
    return try db.row(query) != nil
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
  /// Opens the findings of `weeks`, what `ReadTx.untracked` answered, at the end of each. Since they were read a deploy may
  /// have been made that is to judge one, an agent may have reopened a finding, and a deletion may have taken the project:
  /// so the room is asked for again, and then of each alone whether it is still left to the daily pass. No count of a week is
  /// added up here, as an app's key makes any number of its rows and every other write waits. Of a release that is still
  /// watched, minutes are read from the deploy on: of a group up to its first, of an operation up to its first with a problem.
  public func openUntracked(
    _ weeks: [Untracked], of project: ProjectID, mostOpen: Int, by author: String
  ) throws -> [(finding: FindingID, subject: Untracked.Subject)] {
    var room = mostOpen - (try read.openUntrackedCount(project: project))
    var opened: [(finding: FindingID, subject: Untracked.Subject)] = []
    for week in weeks where room > 0 {
      guard try read.isLeftToTheDailyPass(week.subject) else { continue }
      let finding = try openUntracked(project: project, week, by: author, at: week.to)
      opened.append((finding, week.subject))
      room -= 1
    }
    return opened
  }

  /// Deletes the next page of what is past its keeping: the reports, their launches, operations, lines and batches that
  /// arrived before `eventsBefore`, and after the last of them the counts of the minutes before `aggregatesBefore`
  /// (installs by its hour), and then the groups that no event was counted of since both times (`sweepGroups`), and the releases
  /// that nobody registered and no call named since (`sweepReleases`). Nil once no such row is left: that call deletes the tool calls and what the projects and the
  /// services stored of the days before its day, and the operations' names that no count is left of. A body's file is left for its day's
  /// directory to take.
  public func sweepPage(eventsBefore: Timestamp, aggregatesBefore: Timestamp, rows: Int) throws
    -> Swept?
  {
    if let arrivedBefore = try read.pageOfArrivals(before: eventsBefore, rows: rows) {
      return try sweepArrivals(before: arrivedBefore)
    }
    let counts = try sweepCounts(before: aggregatesBefore, rows: rows)
    if counts != Swept() { return counts }
    let named = min(eventsBefore, aggregatesBefore).day
    if let groups = try sweepGroups(before: named, rows: rows) { return groups }
    if let releases = try sweepReleases(before: named, rows: rows) { return releases }
    for statement in lastSwept(before: aggregatesBefore) { try db.execute(statement) }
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

/// The read of `ReadTx.watchingDeploys`, which the daily pass and each status make.
let watchingDeploysQuery: SQL = """
  SELECT \(sql: watchedColumns) FROM deploys JOIN releases ON releases.id = deploys.release_id
  JOIN services ON services.id = releases.service_id WHERE \(sql: isWatching) ORDER BY deploys.at
  """
