public import Domain
import Foundation
import OneSQLite

/// A row a write needs is gone (another process, `project delete`, removed it since it was read), or a read took too
/// long.
public enum StoreError: Error, Equatable, Sendable {
  case noDeploy(DeployID)
  /// A read ran past its time limit and was interrupted.
  case timedOut(Duration)
  /// Every reader was held for the read's whole time limit, so it never ran.
  case noReader(waited: Duration)
  /// DATABASE_FAILS_WHILE's file is there: the tests' failing database.
  case failingByLever(path: String)
  /// No file is at the path a database is opened at.
  case noFile
  /// The file at the path is missing or empty, and the log (`-wal`) of the database that was there, which may hold its last
  /// writes, stands at `log`: beside the target, where a link is at the path. Nothing was touched.
  case logWithoutDatabase(log: String)
  /// Something is at the path a new database is made at.
  case fileExists
  /// The file at the path is not SQLite's, or is empty with no log beside it.
  case notADatabase
  /// The database is of another schema than this code's: 0 of a file vigil did not make.
  case otherSchema(version: Int)
  /// A report of a batch that is stored once has a dedupe key that is stored already: the batch is not stored.
  case storedTwice(dedupeKey: String)
  /// A column holds no value of the type it stores.
  case unknownValue(column: String, type: String)
}

/// What an upsert sets the count `column` of problems to: the row's with what was to be inserted, `maxStoredCount` at the
/// most.
func added(to column: String) -> SQL {
  "\(identifier: column) = MIN(\(identifier: column) + excluded.\(identifier: column), \(maxStoredCount))"
}

extension WriteTx {
  /// The group of the fingerprint, adding it with `release` as the release of its first production report.
  public func group(
    service: ServiceID, fingerprint: String, title: String, outcome: Outcome, release: ReleaseID
  ) throws -> GroupID {
    try db.execute(
      """
      INSERT INTO groups (service_id, fingerprint, title, outcome, first_release_id)
      VALUES (\(service.rawValue), \(fingerprint), \(title), \(outcome.rawValue), \(release.rawValue))
      ON CONFLICT DO NOTHING
      """)
    guard
      let id: GroupID = try db.row(
        """
        SELECT id FROM groups WHERE service_id = \(service.rawValue) AND fingerprint = \(fingerprint)
        """)?.raw("id")
    else {
      fatalError(
        "the service \(service.rawValue) has no group of the fingerprint \(fingerprint), which this "
          + "transaction inserted or found held")
    }
    return id
  }

  /// Puts the report in its group and counts it there, in the worker's transaction; answers the group's reports in the
  /// report's release, this one counted.
  public func countError(_ report: WaitingReport, in group: GroupID) throws -> Int {
    try db.execute(
      """
      UPDATE reports SET group_id = \(group.rawValue) WHERE id = \(report.id.rawValue)
      """)
    return try countErrors(
      1, in: group, release: report.releaseID, instance: report.instance, launch: report.launch,
      at: report.receivedAt)
  }

  /// Adds `count` errors of the instance to their group's counts; answers the group's in the release, these counted. A
  /// server's have no launch, and so no share of an OS version or a device model.
  public func countErrors(
    _ count: Int, in group: GroupID, release: ReleaseID, instance: String, launch: ReportLaunch?,
    at now: Timestamp
  ) throws -> Int {
    try db.execute(
      """
      INSERT INTO error_minutes (group_id, release_id, minute, count)
      VALUES (\(group.rawValue), \(release.rawValue), \(now.minute), \(count))
      ON CONFLICT DO UPDATE SET \(sql: added(to: "count"))
      """)
    try db.execute(
      """
      INSERT INTO group_releases (group_id, release_id, events)
      VALUES (\(group.rawValue), \(release.rawValue), \(count))
      ON CONFLICT DO UPDATE SET \(sql: added(to: "events"))
      """)
    try db.execute(
      """
      INSERT INTO group_installs (group_id, hour, release_id, instance)
      SELECT \(group.rawValue), \(now.hour), \(release.rawValue), \(instance)
      WHERE (SELECT COUNT(*) FROM group_installs WHERE group_id = \(group.rawValue)
      AND hour = \(now.hour) AND release_id = \(release.rawValue)) < \(installsPerHour)
      ON CONFLICT DO NOTHING
      """)
    let shares = launch.map { [("os_version", $0.osVersion), ("device_model", $0.deviceModel)] }
    for (dimension, value) in shares ?? [] {
      try db.execute(
        """
        INSERT INTO group_shares (group_id, dimension, value, count)
        VALUES (\(group.rawValue), \(dimension), \(value), \(count))
        ON CONFLICT DO UPDATE SET \(sql: added(to: "count"))
        """)
    }
    return try db.value(
      """
      SELECT events FROM group_releases WHERE group_id = \(group.rawValue)
      AND release_id = \(release.rawValue)
      """) ?? 0
  }

  /// Counts an error that made no group for its release, with the symbol files it lacked, sorted; answers the
  /// release's unsymbolicated errors still counted, this one among them, those past `enough` left uncounted: those of
  /// the kept days, as the sweep takes these minutes with the others, so a release keeps `keepFirstPerRelease` more bodies after each
  /// (no rule reads this count).
  public func countUnsymbolicated(_ report: WaitingReport, missing: [DebugID], enough: Int) throws
    -> Int
  {
    let listed = Listed(Array(missing.prefix(maxMissingListed)), of: missing.count)
    try db.execute(
      """
      INSERT INTO unsymbolicated_minutes (release_id, minute, missing, count)
      VALUES (\(report.releaseID.rawValue), \(report.receivedAt.minute), \(try storedJSON(listed)), 1)
      ON CONFLICT DO UPDATE SET count = count + 1
      """)
    return try db.value(
      """
      SELECT SUM(count) FROM (SELECT count FROM unsymbolicated_minutes
      WHERE release_id = \(report.releaseID.rawValue) LIMIT \(enough))
      """) ?? 0
  }

  /// Counts the session the report ended as crashed, with that session's weight, so crashed over sessions is a rate
  /// whichever of the two is read.
  public func countCrashedSession(_ report: WaitingReport, weight: Estimated) throws {
    try db.execute(
      """
      INSERT INTO exposure_minutes (service_id, release_id, minute, units_sampled, units_estimated,
      crashed_sampled, crashed_estimated)
      VALUES (\(report.serviceID.rawValue), \(report.releaseID.rawValue), \(report.receivedAt.minute), 0, 0, 1,
      \(weight.weight))
      ON CONFLICT DO UPDATE SET crashed_sampled = crashed_sampled + 1,
      crashed_estimated = crashed_estimated + excluded.crashed_estimated
      """)
  }

  /// Forgets the report's body, its file deleted once the transaction commits, and deletes the lines sent as its
  /// context: a problem past the keep rule is counted, and neither its body nor its context is kept.
  public func dropBodyAndContext(of report: ReportID) throws {
    try db.execute("UPDATE reports SET blob_key = NULL WHERE id = \(report.rawValue)")
    try db.execute("DELETE FROM lines WHERE context_of_report = \(report.rawValue)")
  }

  /// Adds debug ids of the app's own to the release, those it held kept; an id held without its binary's name takes
  /// the name a later report gives it.
  public func addDebugIDs(_ ids: [NamedDebugID], to release: ReleaseID) throws {
    for id in ids {
      try db.execute(
        """
        INSERT INTO release_debug_ids (release_id, kind, debug_id, binary)
        VALUES (\(release.rawValue), \(id.kind.rawValue), \(id.id), \(id.binary))
        ON CONFLICT DO UPDATE SET binary = excluded.binary WHERE binary IS NULL AND excluded.binary IS NOT NULL
        """)
    }
  }
}

extension ReadTx {
  /// The release's unsymbolicated errors in the minutes, as a look's evidence holds them: the files they lacked are ranked
  /// and counted by the query, as an app's key is enough to name any number of them. Of those that a row counts and does
  /// not name nobody knows which another row has too, so the most that one row has is the least there are.
  public func unsymbolicated(release: ReleaseID, minutes: ClosedRange<Int64>) throws
    -> Unsymbolicated
  {
    let ofWindow: SQL = """
      release_id = \(release.rawValue) AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)
      """
    guard
      let sums = try db.row(
        """
        SELECT SUM(count) AS errors, MAX(json_extract(missing, '$.count')) AS most
        FROM unsymbolicated_minutes WHERE \(sql: ofWindow)
        """), let errors = try sums["errors"] as Int?, let most = try sums["most"] as Int?
    else { return .none }
    let files = try db.rows(
      """
      WITH lacked AS MATERIALIZED (SELECT DISTINCT file.value AS file
      FROM unsymbolicated_minutes, json_each(unsymbolicated_minutes.missing, '$.rows') AS file WHERE \(sql: ofWindow))
      SELECT file, (SELECT COUNT(*) FROM lacked) AS files FROM lacked
      ORDER BY json_extract(file, '$.kind'), json_extract(file, '$.id') LIMIT \(maxMissingListed)
      """)
    return Unsymbolicated(
      errors: errors,
      missing: Listed(
        try files.map { try $0.json("file") }, of: max(most, try files.first?["files"] ?? 0)))
  }

  /// The unsymbolicated errors of every release of the service in the minutes, with the symbol files that their rows name,
  /// of the least there are, and the minute of the newest; nil where there is none.
  public func unsymbolicated(service: ServiceID, minutes: ClosedRange<Int64>) throws
    -> (errors: Int, missing: Listed<DebugID>, lastMinute: Int64)?
  {
    let rows = try db.rows(unsymbolicatedQuery(service: service, minutes: minutes))
    // lookup: stored sorted below
    var missing: Set<DebugID> = []
    var most = 0
    var errors = 0
    var last: Int64?
    for row in rows {
      let listed: Listed<DebugID> = try row.json("missing")
      missing.formUnion(listed.rows)
      most = max(most, listed.count)
      errors += try row["errors"] as Int
      last = max(last ?? .min, try row["last"])
    }
    let named = missing.sorted()
    return last.map { (errors, Listed(named, of: max(most, named.count)), $0) }
  }

  /// The release's unsymbolicated errors but `report` that arrived in `time`'s hour and keep their bodies, those past
  /// `enough` left uncounted: the read reports of an error that have a body and no group.
  public func keptUnsymbolicatedBodies(
    of release: ReleaseID, inHourOf time: Timestamp, besides report: ReportID, enough: Int
  ) throws -> Int {
    try db.value(
      keptUnsymbolicatedBodiesQuery(
        of: release, inHourOf: time, besides: report, enough: enough)) ?? 0
  }

  /// The group's reports that arrived in `time`'s hour and keep their bodies, those past `enough` left uncounted, as is
  /// `report`, the one asked for when it is in the group already.
  public func keptBodies(
    of group: GroupID, inHourOf time: Timestamp, besides report: ReportID?, enough: Int
  ) throws -> Int {
    try db.value(keptBodiesQuery(of: group, inHourOf: time, besides: report, enough: enough)) ?? 0
  }
}

/// The read of a service's `ReadTx.unsymbolicated`.
func unsymbolicatedQuery(service: ServiceID, minutes: ClosedRange<Int64>) -> SQL {
  """
  SELECT missing, SUM(count) AS errors, MAX(minute) AS last FROM unsymbolicated_minutes
  JOIN releases ON releases.id = unsymbolicated_minutes.release_id
  WHERE releases.service_id = \(service.rawValue)
  AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound) GROUP BY missing ORDER BY missing
  """
}

/// The read of `ReadTx.keptUnsymbolicatedBodies`, through an index that holds the kept ones alone.
func keptUnsymbolicatedBodiesQuery(
  of release: ReleaseID, inHourOf time: Timestamp, besides report: ReportID, enough: Int
) -> SQL {
  let start = time.hour * 3_600_000_000
  return """
    SELECT COUNT(*) FROM (SELECT 1 FROM reports WHERE release_id = \(release.rawValue) AND received_at >= \(start)
    AND received_at < \(start + 3_600_000_000) AND \(sql: isKeptUngrouped) AND id <> \(report.rawValue)
    LIMIT \(enough))
    """
}

/// The read of `ReadTx.keptBodies`. It ends at `enough`, as it is asked for each error of a loop while the writer is held:
/// the hour's first bodies are the kept ones, so it reads few rows past them. The report it is asked for is left out: it is
/// in the group already and has its body still, so to reach it the read would pass every one of the hour that lost its own.
func keptBodiesQuery(
  of group: GroupID, inHourOf time: Timestamp, besides report: ReportID?, enough: Int
) -> SQL {
  let start = time.hour * 3_600_000_000
  return """
    SELECT COUNT(*) FROM (SELECT 1 FROM reports WHERE group_id = \(group.rawValue) AND blob_key IS NOT NULL
    AND received_at >= \(start) AND received_at < \(start + 3_600_000_000) AND id IS NOT \(report?.rawValue)
    LIMIT \(enough))
    """
}
