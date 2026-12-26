public import Domain
import Foundation
import OneSQLite

/// Whose an app's production report is and when it arrived, which it is counted under.
public struct ReportSender: Equatable, Sendable {
  public var service: ServiceID
  public var release: ReleaseID
  public var instance: String
  public var receivedAt: Timestamp
  /// Its batch's, with the binaries its frames are told by (`reportLaunch`).
  public var launch: ReportLaunch

  public init(
    service: ServiceID, release: ReleaseID, instance: String, receivedAt: Timestamp,
    launch: ReportLaunch
  ) {
    self.service = service
    self.release = release
    self.instance = instance
    self.receivedAt = receivedAt
    self.launch = launch
  }
}

/// Where what a waiting report is read from lies.
public enum WaitingBody: Equatable, Sendable {
  case file(key: String)
  /// In its row: an app's logged error that a timed batch brought, as JSON.
  case row(String)
}

/// A report the worker has not read, with what reading it takes.
public struct WaitingReport: Equatable, Sendable {
  public var id: ReportID
  public var projectID: ProjectID
  public var serviceID: ServiceID
  public var releaseID: ReleaseID
  public var instance: String
  public var receivedAt: Timestamp
  public var kind: ReportKind
  public var body: WaitingBody
  /// When it happened, by its sender's corrected clock, where a timed batch brought it, which is counted by the hour; nil of
  /// any other.
  public var timedAt: Timestamp?
  /// Whether its sender was in production: no other report counts toward sessions, groups and rules.
  public var counts: Bool
  /// Its batch's, with the binaries its frames are told by (`reportLaunch`).
  public var launch: ReportLaunch
  /// The reads of it that failed so far.
  public var attempts: Int
  /// The readings of it that began and that vigil ended before they did.
  public var unendedReadings: Int

  public var sender: ReportSender {
    ReportSender(
      service: serviceID, release: releaseID, instance: instance, receivedAt: receivedAt,
      launch: launch)
  }
}

extension WaitingReport {
  init(row: SQLiteRow) throws {
    self.init(
      id: try row.raw("id"), projectID: try row.raw("project_id"),
      serviceID: try row.raw("service_id"), releaseID: try row.raw("release_id"),
      instance: try row["instance"], receivedAt: try row.raw("received_at"),
      kind: try row.raw("kind"),
      body: try (row["logged"] as String?).map(WaitingBody.row)
        ?? .file(key: try row["blob_key"]),
      timedAt: try row.rawIfAny("at"), counts: try row["counts"], launch: try reportLaunch(row),
      attempts: try row["attempts"], unendedReadings: try row["unended_readings"])
  }
}

public struct StoredSymbolFile: Equatable, Sendable {
  public var debugID: DebugID
  public var blobKey: String
}

/// What `reportLaunch` reads of a row of `reports`.
let reportLaunchColumns: SQL = """
  (SELECT launch FROM batch_launches WHERE batch_launches.id = reports.launch_id) AS launch,
  (SELECT app_binaries FROM releases WHERE releases.id = reports.release_id AND releases.id <>
  (SELECT release_id FROM batch_launches WHERE batch_launches.id = reports.launch_id)) AS own_app_binaries
  """

/// What the launch of the report's batch said of where it ran. A report of another release than its launch's, as a
/// diagnostic of the build before an update is, has its frames in that build's binaries: they are the app's own in place of
/// the launch's, where a launch of that build listed them.
func reportLaunch(_ row: SQLiteRow) throws -> ReportLaunch {
  var launch: ReportLaunch = try row.json("launch")
  if let own: [String] = try row.jsonIfAny("own_app_binaries") {
    launch.appBinaries = own
  }
  return launch
}

private let waitingReportColumns: SQL = """
  id, (SELECT project_id FROM services WHERE services.id = reports.service_id) AS project_id, service_id,
  release_id, instance, received_at, at, kind, blob_key, logged, counts, \(sql: reportLaunchColumns),
  COALESCE(\(sql: failedAttempts), 0) AS attempts, unended_readings
  """

/// The oldest report the worker has not read.
let waitingReport: SQL = """
  SELECT \(sql: waitingReportColumns) FROM reports WHERE symbolication = \(sql: waitingLiteral) ORDER BY id LIMIT 1
  """

/// The oldest report whose failed read is due again at `now`.
func failedReport(dueAt now: Timestamp) -> SQL {
  """
  SELECT \(sql: waitingReportColumns) FROM reports WHERE next_try_at <= \(now.rawValue) ORDER BY id LIMIT 1
  """
}

/// The read of `ReadTx.reportBeingRead`.
let reportBeingReadQuery: SQL = "SELECT id FROM reports WHERE is_being_read"

/// The write of `WriteTx.takeBackReading`.
let noReportBeingRead: SQL = "UPDATE reports SET is_being_read = 0 WHERE is_being_read"

/// The write of `WriteTx.countUnendedReading`.
let unendedReadingCounted: SQL = """
  UPDATE reports SET is_being_read = 0, unended_readings = unended_readings + 1 WHERE is_being_read
  RETURNING id, unended_readings
  """

extension ReadTx {
  /// The oldest report the worker has not read, or whose failed read is due again at `now`.
  public func nextDueReport(now: Timestamp) throws -> WaitingReport? {
    let waiting = try db.row(waitingReport).map(WaitingReport.init(row:))
    let failed = try db.row(failedReport(dueAt: now)).map(WaitingReport.init(row:))
    return [waiting, failed].compactMap { $0 }.min { $0.id.rawValue < $1.id.rawValue }
  }

  /// The project's symbol files of `ids` that were uploaded, by id.
  public func symbolFiles(project: ProjectID, ids: [DebugID]) throws -> [StoredSymbolFile] {
    try ids.compactMap { id in
      try db.value(
        """
        SELECT blob_key FROM symbol_files WHERE project_id = \(project.rawValue) AND debug_id = \(id.id)
        AND kind = \(id.kind.rawValue)
        """
      ).map { StoredSymbolFile(debugID: id, blobKey: $0) }
    }
  }

  /// The report whose reading began and neither ended nor was taken back.
  public func reportBeingRead() throws -> ReportID? {
    try db.row(reportBeingReadQuery).map { try $0.raw("id") }
  }

  /// The binaries of its own that a launch of the release listed, nil where none did.
  public func appBinaries(of release: ReleaseID) throws -> [String]? {
    try db.row("SELECT app_binaries FROM releases WHERE id = \(release.rawValue)")?
      .jsonIfAny("app_binaries")
  }

  /// Whether a report of the service is stored under the key.
  public func hasReport(_ dedupeKey: String, of service: ServiceID) throws -> Bool {
    try db.value(
      """
      SELECT EXISTS (SELECT 1 FROM reports WHERE service_id = \(service.rawValue) AND dedupe_key = \(dedupeKey))
      """) ?? false
  }

  public func hasReport(_ id: ReportID) throws -> Bool {
    try db.value("SELECT EXISTS (SELECT 1 FROM reports WHERE id = \(id.rawValue))")
      ?? false
  }

  public func report(_ id: ReportID) throws -> StoredReport? {
    guard
      let row = try db.row(
        """
        SELECT reports.id, projects.slug, services.name AS service, releases.version, releases.build, reports.instance,
        reports.received_at, reports.logged_at, reports.at, reports.trace_id, reports.group_id, reports.kind, reports.blob_key,
        reports.logged, reports.request_id, reports.attributes, reports.before, reports.symbolication FROM reports
        JOIN services ON services.id = reports.service_id JOIN projects ON projects.id = services.project_id
        JOIN releases ON releases.id = reports.release_id WHERE reports.id = \(id.rawValue)
        """)
    else { return nil }
    let logged: String? = try row["logged"]
    return StoredReport(
      id: try row.raw("id"), project: try row["slug"], service: try row["service"],
      version: try row["version"], build: try row["build"], instance: try row["instance"],
      receivedAt: try row.raw("received_at"), loggedAt: try row.rawIfAny("logged_at"),
      at: try row.rawIfAny("at"), traceID: try row["trace_id"], group: try row.rawIfAny("group_id"),
      kind: try row.raw("kind"),
      blobKey: try row["blob_key"],
      texts: textsOfARow([
        ("logged", logged),
        ("requestID", try (row["request_id"] as String?).map { try storedJSON($0) }),
        ("attributes", try row["attributes"]), ("before", try row["before"]),
      ]), textsHoldTheError: logged != nil,
      symbolication: try row.json("symbolication"))
  }

  /// The project's newest reports the worker read that joined no group and kept their bodies, newest first, at
  /// most `limit`: the unsymbolicated errors someone can still read. A server's key names any number of services, so what
  /// is held follows `limit` alone: the ids that each service's index holds, cut to `limit` after each, and then the
  /// symbolications of those that stay.
  public func keptUngroupedReports(project: ProjectID, limit: Int) throws -> [(
    id: ReportID, symbolication: Symbolication
  )] {
    var newest: [Int64] = []
    for service in try services(project: project) {
      newest += try db.values(newestKeptUngroupedQuery(service: service.id, limit: limit))
      newest = Array(newest.sorted(by: >).prefix(limit))
    }
    return try db.rows(symbolicationsQuery(of: newest)).map {
      (try $0.raw("id"), try $0.json("symbolication"))
    }
  }

  /// The service's newest report since the minute that the worker read, that joined no group and kept its body, and that
  /// has a frame whose symbol file was there and could not be read (`Naming.unreadable`).
  public func newestReportOfAnUnreadableFile(service: ServiceID, since minute: Int64) throws
    -> ReportID?
  {
    try db.row(newestReportOfAnUnreadableFileQuery(service: service, since: minute)).map {
      try $0.raw("id")
    }
  }
}

/// Whether the row holds anything of a report's body, which `ReadTx.report` answers: its file, or a text of its own. A server's
/// logged error that was sent with nothing beside its site and message, which were read into its row, has none.
let isBodyKept: SQL = """
  COALESCE(reports.blob_key, reports.logged, reports.request_id, reports.attributes, reports.before) IS NOT NULL
  """

/// The JSON texts of a row's columns as one object, by their names, those that are not NULL: nil where none is.
private func textsOfARow(_ columns: [(name: String, json: String?)]) -> String? {
  let held = columns.compactMap { column in column.json.map { "\"\(column.name)\":\($0)" } }
  return held.isEmpty ? nil : "{\(held.joined(separator: ","))}"
}

/// A row of `reports` that `ReadTx.keptUngroupedReports` reads, as the partial index over them says it: none of a timed batch's
/// (`at`), which is counted by the hour alone. The JSON is asked
/// last, so that it is parsed of no report that is in a group or lost its body.
let isKeptUngrouped: SQL = """
  group_id IS NULL AND blob_key IS NOT NULL AND at IS NULL AND json_type(symbolication, '$.done') IS NOT NULL
  """

/// The ids that `ReadTx.keptUngroupedReports` asks of one service, newest first, which the index alone answers.
func newestKeptUngroupedQuery(service: ServiceID, limit: Int) -> SQL {
  """
  SELECT id FROM reports WHERE service_id = \(service.rawValue) AND \(sql: isKeptUngrouped)
  ORDER BY id DESC LIMIT \(limit)
  """
}

/// What was read of the reports that `ReadTx.keptUngroupedReports` answers, newest first.
func symbolicationsQuery(of reports: [Int64]) throws -> SQL {
  """
  SELECT id, symbolication FROM reports WHERE id IN (SELECT value FROM json_each(\(try storedJSON(reports))))
  ORDER BY id DESC
  """
}

/// A row of `reports` that `ReadTx.newestReportOfAnUnreadableFile` reads, as the partial index over them says it:
/// `Naming.unreadable` as `storedJSON` writes it. A key of the stored JSON is a name of Domain's alone, and what an app sent
/// is a value of it, whose quotes are escaped, so only a frame's naming has these bytes. The index is asked as a
/// report is written, so the read parses no report's JSON, which of a crafted one is 5 MB.
let hasAnUnreadableFile: SQL = """
  group_id IS NULL AND blob_key IS NOT NULL AND at IS NULL AND instr(symbolication, '"unreadable":{') > 0
  """

/// The read of `ReadTx.newestReportOfAnUnreadableFile`.
func newestReportOfAnUnreadableFileQuery(service: ServiceID, since minute: Int64) -> SQL {
  """
  SELECT id FROM reports WHERE service_id = \(service.rawValue) AND \(sql: hasAnUnreadableFile)
  AND received_at >= \(minute * 60_000_000) ORDER BY id DESC LIMIT 1
  """
}

extension WriteTx {
  /// Says that the worker begins to read the report, stored before it does: a reading may end the process, and then nothing
  /// else tells the next one of it. It is the one report being read: another still said to be is one whose reading ended
  /// and could not be stored.
  public func beginReading(of report: ReportID) throws {
    try takeBackReading()
    try db.execute("UPDATE reports SET is_being_read = 1 WHERE id = \(report.rawValue)")
  }

  /// Takes back that a reading began, where it is stopped in order.
  public func takeBackReading() throws {
    try db.execute(noReportBeingRead)
  }

  /// Counts the reading that the process before this one began and neither ended nor took back; answers its report, and
  /// how many of its readings ended so. There is one at the most, as `beginReading` keeps it.
  public func countUnendedReading() throws -> (report: ReportID, times: Int)? {
    try db.row(unendedReadingCounted).map {
      (report: try $0.raw("id"), times: try $0["unended_readings"])
    }
  }

  /// Stores what the worker read of a waiting report, whose reading so ended, and answers its bytes.
  public func setSymbolication(_ symbolication: Symbolication, of report: ReportID) throws -> Int {
    let nextTryAt: Timestamp? =
      switch symbolication {
      case .failed(let failed): failed.nextTryAt
      case .waiting, .done, .raw, .nothingToRead: nil
      }
    let stored = try storedJSON(symbolication)
    try db.execute(
      """
      UPDATE reports SET symbolication = \(stored), next_try_at = \(nextTryAt?.rawValue),
      is_being_read = 0 WHERE id = \(report.rawValue)
      """)
    return stored.utf8.count
  }
}
