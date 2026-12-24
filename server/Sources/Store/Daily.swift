public import Domain
import Foundation
import OneSQLite

/// A group no finding named, with its counts over a week.
public struct GroupWeek: Equatable, Sendable {
  public var group: GroupID
  public var events: Int
  public var installs: GroupInstalls
  /// Its service's exposure over the week: an app's sessions, a server's root operations.
  public var units: Counted
  /// A crash, a hang or a logged error.
  public var outcome: Outcome
  /// It has events in a release whose deploy, no baseline, may yet open a finding of it (`isYetToJudge`, `isYetToOpenItsNew`).
  public var isJudgedByAWatchingDeploy: Bool
}

/// What one sweep deleted.
public struct Swept: Equatable, Sendable {
  public var reports: Int
  public var operations: Int
  public var lines: Int
  public var batches: Int
  public var minutes: Int
}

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

/// The read of the groups of `ReadTx.unnamedGroupWeeks`, in the transaction the daily pass opens findings in. The groups
/// with events in the week are read first, and by themselves, and the findings once for all of them.
func unnamedGroupsQuery(project: ProjectID, minutes: ClosedRange<Int64>) -> SQL {
  """
  WITH week AS MATERIALIZED (SELECT group_id, SUM(count) AS events FROM error_minutes
  WHERE release_id IN (SELECT id FROM releases WHERE service_id IN (\(sql: servicesOf(project))))
  AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound) GROUP BY group_id)
  SELECT groups.id, groups.service_id, groups.outcome, week.events,
  EXISTS (SELECT 1 FROM error_minutes JOIN deploys ON deploys.release_id = error_minutes.release_id
  WHERE error_minutes.group_id = groups.id AND deploys.previous_id IS NOT NULL
  AND error_minutes.minute >= \(sql: firstMinuteJudged)
  AND CASE WHEN groups.first_release_id = deploys.release_id THEN \(sql: isYetToOpenItsNew)
  ELSE \(sql: isYetToJudge) END) AS judged
  FROM week JOIN groups ON groups.id = week.group_id
  WHERE groups.id NOT IN (SELECT json_extract(subject, '$.group.id') FROM findings
  WHERE json_extract(subject, '$.group.id') IS NOT NULL)
  ORDER BY groups.id
  """
}

extension ReadTx {
  /// The project's groups no finding named with events in the minutes from `fromMinute` to `toMinute`, by id.
  public func unnamedGroupWeeks(project: ProjectID, fromMinute: Int64, toMinute: Int64) throws
    -> [GroupWeek]
  {
    // lookup: a service's exposure of the week, one read for all its groups
    var unitsOf: [ServiceID: Counted] = [:]
    return try db.rows(
      unnamedGroupsQuery(project: project, minutes: fromMinute...toMinute)
    ).map { row in
      let service: ServiceID = try row.raw("service_id")
      let read =
        try unitsOf[service] ?? exposedUnits(service: service, minutes: fromMinute...toMinute)
      unitsOf[service] = read
      return GroupWeek(
        group: try row.raw("id"), events: try row["events"],
        installs: try groupInstalls(
          try row.raw("id"),
          hours: fromMinute.floorDivided(by: 60)...toMinute.floorDivided(by: 60)),
        units: read,
        outcome: try row.raw("outcome"), isJudgedByAWatchingDeploy: try row["judged"])
    }
  }

  /// The project's open untracked findings.
  public func openUntrackedCount(project: ProjectID) throws -> Int {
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
  /// Deletes reports, their launches, operations, lines and batches that arrived before `eventsBefore`; the counts of the minutes before
  /// `aggregatesBefore` (installs by its hour) and the tool calls and the services' rows of the days before its day. A body's file is left for
  /// its day's directory to take.
  public func sweep(eventsBefore: Timestamp, aggregatesBefore: Timestamp) throws -> Swept {
    // lines first: a context line goes with its report or operation by cascade, which `execute` does not count
    let lines = try db.execute("DELETE FROM lines WHERE received_at < \(eventsBefore.rawValue)")
    let reports = try db.execute("DELETE FROM reports WHERE received_at < \(eventsBefore.rawValue)")
    // a launch arrived with its reports, so none of them is left
    try db.execute(launchesSwept(before: eventsBefore))
    let operations = try db.execute(
      "DELETE FROM operations WHERE received_at < \(eventsBefore.rawValue)")
    let batches = try db.execute("DELETE FROM batches WHERE received_at < \(eventsBefore.rawValue)")
    let minute = aggregatesBefore.minute
    let minutes =
      try db.execute("DELETE FROM exposure_minutes WHERE minute < \(minute)")
      + db.execute("DELETE FROM error_minutes WHERE minute < \(minute)")
      + db.execute("DELETE FROM unsymbolicated_minutes WHERE minute < \(minute)")
      + db.execute("DELETE FROM operation_minutes WHERE minute < \(minute)")
    // a name no operation came under for the kept days gives its place to another
    try db.execute(
      """
      DELETE FROM operation_names WHERE NOT EXISTS (SELECT 1 FROM operation_minutes
      WHERE service_id = operation_names.service_id AND name = operation_names.name)
      """)
    try db.execute("DELETE FROM group_installs WHERE hour < \(aggregatesBefore.hour)")
    try db.execute("DELETE FROM service_days WHERE day < \(aggregatesBefore.day)")
    try db.execute("DELETE FROM tool_days WHERE day < \(aggregatesBefore.day)")
    return Swept(
      reports: reports, operations: operations, lines: lines, batches: batches, minutes: minutes)
  }
}

/// The read of `ReadTx.watchingDeploys`, which the daily pass and each status make.
let watchingDeploysQuery: SQL = """
  SELECT \(sql: watchedColumns) FROM deploys JOIN releases ON releases.id = deploys.release_id
  JOIN services ON services.id = releases.service_id WHERE \(sql: isWatching) ORDER BY deploys.at
  """

/// The write of `WriteTx.sweep` that deletes the launches: SQLite looks for a report of each, by its foreign key.
func launchesSwept(before time: Timestamp) -> SQL {
  "DELETE FROM batch_launches WHERE received_at < \(time.rawValue)"
}
