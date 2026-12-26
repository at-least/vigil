public import Domain
import Foundation
import OneSQLite

/// A row a write needs is gone (another process, `project delete`, removed it since it was read), or a read took too
/// long.
public enum StoreError: Error, Equatable, Sendable, CustomStringConvertible {
  case noDeploy(DeployID)
  /// A read ran past its time limit and was interrupted.
  case timedOut(Duration)
  /// Every reader was held for the read's whole time limit, so it never ran.
  case noReader(waited: Duration)
  /// DATABASE_FAILS_WHILE's file is there: the tests' failing database.
  case failingByLever(path: String)
  /// No file is at the path a database is opened at.
  case noFile(path: String)
  /// The file at the path is missing or empty, and the log (`-wal`) of the database that was there, which may hold its last
  /// writes, stands at `log`: beside the target, where a link is at the path. Nothing was touched.
  case logWithoutDatabase(path: String, log: String)
  /// The log beside the database's file was deleted while the open was under way, or another was put in its place: refused
  /// once alone, as the next open finds no loss.
  case logLostInTheOpen(path: String, log: String, writes: LostLogsWrites)
  /// The database could not be opened otherwise.
  case cannotOpen(path: String, why: String, nextOpen: NextOpen)
  /// Something is at the path a new database is made at.
  case fileExists(path: String)
  /// The file at the path is not SQLite's.
  case notADatabase(path: String)
  /// The file at the path is empty, with no log beside it: a database's that was emptied, or one that no database was made in.
  case emptyFile(path: String)
  /// The database is of another schema than this code's: 0 of a file vigil did not make.
  case otherSchema(path: String, version: Int)
  /// A report of a batch that is stored once has a dedupe key that is stored already: the batch is not stored.
  case storedTwice(dedupeKey: String)
  /// A column holds no value of the type it stores.
  case unknownValue(column: String, type: String)

  /// What is known of an open that would come after a refused one. Whatever opens again by itself does so after `mayDo` alone.
  public enum NextOpen: Equatable, Sendable {
    /// It may well succeed though nobody does anything, as where another program held a lock.
    case mayDo
    /// The file, its log or its `-shm` was moved, deleted or replaced while the refused one was under way: it may succeed by another
    /// file, or without the last writes.
    case losesRows
    /// The refused one saw no such change, which does not say that there was none.
    case isNotKnown

    init(filesChanged: Bool, endsByItself: Bool) {
      self = filesChanged ? .losesRows : endsByItself ? .mayDo : .isNotKnown
    }
  }

  /// What became of the writes in a log that was lost while the database was being opened.
  public enum LostLogsWrites: Equatable, Sendable {
    /// Each is in the database's file.
    case inTheFile
    /// `copied` of the log's `pages` are in the file: another program's read held back the rest.
    case inPart(pages: Int, copied: Int)
    /// None is known to be in the file. The words are SQLite's.
    case notInTheFile(why: String)

    init(_ writes: SQLiteLostLog.Writes) {
      self =
        switch writes {
        case .copied: .inTheFile
        case .copiedInPart(let pages, let copied): .inPart(pages: pages, copied: copied)
        case .notCopied(let code, let message): .notInTheFile(why: "\(message) (\(code))")
        }
    }

    public var words: String {
      switch self {
      case .inTheFile:
        "the writes in it are in the database's file now, which is a mix of two where another was written over it before"
      case .inPart(let pages, let copied):
        "of its \(pages) pages \(copied) are in the database's file now, and a program that still has it open alone has the rest"
      case .notInTheFile(let why):
        "the writes in it are not in the database's file (\(why)): a program that still has it open alone has them"
      }
    }
  }

  public var description: String {
    switch self {
    case .noDeploy(let deploy):
      "the database has no deploy \(deploy.rawValue), which a look or its write was of: its project was deleted meanwhile "
        + "(vigil-admin project delete), and then nothing is to be done"
    case .timedOut(let limit):
      "a read of the database ran past its limit of \(limit) and was interrupted: ask for less at once, or look at what else "
        + "the machine does"
    case .noReader(let waited):
      "every reader of the database was held for the \(waited) that a read may wait, so it never ran: ask again, and look at "
        + "what else asks if it comes again"
    case .failingByLever(let path):
      "the database fails as the file \(path) is there, the tests' lever DATABASE_FAILS_WHILE: delete the file, and leave the "
        + "setting out where no test runs"
    case .noFile(let path):
      "no file is at \(path), where a database was to be opened: give the path of the one vigil made, or make one there "
        + "(vigil-admin init)"
    case .logWithoutDatabase(let path, let log):
      "the database at \(path) is missing or empty, and its log \(log), which may hold its last writes, is there: nothing was "
        + "touched. Put the database back beside its log, or move the log away to begin anew"
    case .logLostInTheOpen(let path, let log, let writes):
      "the log \(log) of the database at \(path) was deleted or replaced by another while it was opened, and \(writes.words): open "
        + "it no more, and end no program that has it open, before RUNBOOK.md's \"A log without its database\" was read"
    case .cannotOpen(let path, let why, .mayDo):
      "the database at \(path) could not be opened, which can end by itself: open it again. \(why)"
    case .cannotOpen(let path, let why, .losesRows):
      "the file of the database at \(path), or what is beside it, was moved, deleted or replaced while it was opened: "
        + "\(beforeThePageWasRead). \(why)"
    case .cannotOpen(let path, let why, .isNotKnown):
      "the database at \(path) could not be opened, and the file, or what is beside it, may have been moved, deleted or replaced "
        + "meanwhile: \(beforeThePageWasRead). \(why)"
    case .fileExists(let path):
      "a database was to be made at \(path), and something is there, which is not touched: give another path, or move it away"
    case .notADatabase(let path):
      "the file at \(path) is no SQLite database: give the path of the one vigil made, or put its file back"
    case .emptyFile(let path):
      "the file at \(path) is empty: where a database was in it, open it no more, and end no program that has it open, before "
        + "RUNBOOK.md's \"A log without its database\" was read; else give the path of the one vigil made"
    case .otherSchema(let path, let version):
      "the database at \(path) is of schema \(version), 0 where vigil did not make it, and this vigil reads \(schemaVersion) "
        + "alone: run the vigil that made it"
    case .storedTwice(let key):
      "a report of a batch not stored before has the key \(key), which a stored one has: the batch is not stored. The key is "
        + "made of the batch's id and the record's place in it, so look at who sends two batches of one id"
    case .unknownValue(let column, let type):
      "a row's \(column) holds what is no \(type): another version of vigil or a hand wrote it, or the file is damaged "
        + "(PRAGMA integrity_check says so). Look at the values of that column"
    }
  }
}

private let beforeThePageWasRead =
  "open it no more, and end no program that has it open, before RUNBOOK.md's \"A log without its database\" was read"

/// What an upsert sets the count `column` of problems to: the row's with what was to be inserted, `maxStoredCount` at the
/// most.
func added(to column: String) -> SQL {
  "\(identifier: column) = MIN(\(identifier: column) + excluded.\(identifier: column), \(maxStoredCount))"
}

extension WriteTx {
  /// The group of the fingerprint, nil where the service holds none and the project's day has made `maxNewGroupsPerDay`. One
  /// that is added has `release` as the release of its first production report, which arrived at `now`, and its day counts it.
  public func group(
    service: ServiceID, fingerprint: String, title: String, outcome: Outcome, release: ReleaseID,
    at now: Timestamp
  ) throws -> GroupID? {
    try group(
      service: service, fingerprint: fingerprint, title: title, outcome: outcome, release: release,
      at: now
    ) {
      try db.execute(
        """
        INSERT INTO project_days (project_id, day, rows, bytes, new_groups)
        SELECT project_id, \(now.day), 0, 0, 1 FROM services WHERE id = \(service.rawValue)
        ON CONFLICT DO UPDATE SET new_groups = new_groups + 1 WHERE new_groups < \(maxNewGroupsPerDay)
        """) == 1
    }
  }

  /// The group of the fingerprint, nil where the service holds none and `takingAPlace`, which counts one more in its day,
  /// found none left.
  func group(
    service: ServiceID, fingerprint: String, title: String, outcome: Outcome, release: ReleaseID,
    at now: Timestamp, takingAPlace: () throws -> Bool
  ) throws -> GroupID? {
    let held: GroupID? = try db.row(
      """
      SELECT id FROM groups WHERE service_id = \(service.rawValue) AND fingerprint = \(fingerprint)
      """)?.raw("id")
    if let held { return held }
    guard try takingAPlace() else { return nil }
    return try db.row(
      """
      INSERT INTO groups (service_id, fingerprint, title, outcome, first_release_id, made_at, seen_day)
      VALUES (\(service.rawValue), \(fingerprint), \(title), \(outcome.rawValue), \(release.rawValue),
      \(now.rawValue), \(now.day))
      RETURNING id
      """)?.raw("id")
  }

  /// Puts the report in the group that it was counted in.
  public func setGroup(_ group: GroupID, of report: ReportID) throws {
    try db.execute(
      "UPDATE reports SET group_id = \(group.rawValue) WHERE id = \(report.rawValue)")
  }

  /// Adds `count` errors of the instance to their group's counts; answers the group's in the release, these counted. A
  /// server's have no launch, and so no share of an OS version or a device model. A group holds `maxShareValues` values of
  /// each, the first that came, and counts the others as `otherShares`.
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
    // written once a day
    try db.execute(
      """
      UPDATE groups SET seen_day = \(now.day) WHERE id = \(group.rawValue) AND seen_day < \(now.day)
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
        INSERT INTO group_shares (group_id, dimension, value, count) SELECT \(group.rawValue), \(dimension),
        iif(EXISTS (SELECT 1 FROM group_shares WHERE group_id = \(group.rawValue) AND dimension = \(dimension)
            AND value = \(value))
          OR (SELECT COUNT(*) FROM group_shares WHERE group_id = \(group.rawValue) AND dimension = \(dimension)
            AND value <> \(otherShares)) < \(maxShareValues), \(value), \(otherShares)), \(count) WHERE true
        ON CONFLICT DO UPDATE SET \(sql: added(to: "count"))
        """)
    }
    return try db.value(
      """
      SELECT events FROM group_releases WHERE group_id = \(group.rawValue)
      AND release_id = \(release.rawValue)
      """) ?? 0
  }

  /// Counts `count` errors that made no group for their release, with the symbol files they lacked, sorted, none where their
  /// day had no room for the group. Files whose row would be one more than the day makes (`maxMissingListsPerDay`) are
  /// not named: the row then says that one was lacked at the least. Answers the release's unsymbolicated errors still counted, these among them, those past `enough` left uncounted: those of
  /// the kept days, as the sweep takes these minutes with the others, so a release keeps `keepFirstPerRelease` more bodies after each
  /// (no rule reads this count).
  public func countUnsymbolicated(
    _ count: Int, of release: ReleaseID, at now: Timestamp, missing: [NamedDebugID], enough: Int
  ) throws -> Int {
    var listed = Listed(Array(missing.prefix(maxMissingListed)), of: missing.count)
    if !missing.isEmpty, try !hasRoomToName(listed, of: release, at: now) {
      listed = Listed([], of: 1)
    }
    try db.execute(
      """
      INSERT INTO unsymbolicated_minutes (release_id, minute, missing, count)
      VALUES (\(release.rawValue), \(now.minute), \(try storedJSON(listed)), \(count))
      ON CONFLICT DO UPDATE SET \(sql: added(to: "count"))
      """)
    return try db.value(
      """
      SELECT SUM(count) FROM (SELECT count FROM unsymbolicated_minutes
      WHERE release_id = \(release.rawValue) LIMIT \(enough))
      """) ?? 0
  }

  /// Whether the minute has a row of the files, or the project's day has room for one more, which is then taken.
  private func hasRoomToName(
    _ files: Listed<NamedDebugID>, of release: ReleaseID, at now: Timestamp
  ) throws -> Bool {
    let isNamed = try db.row(
      """
      SELECT 1 FROM unsymbolicated_minutes WHERE release_id = \(release.rawValue) AND minute = \(now.minute)
      AND missing = \(try storedJSON(files))
      """)
    guard isNamed == nil else { return true }
    return try db.execute(
      """
      INSERT INTO project_days (project_id, day, rows, bytes, missing_lists)
      SELECT services.project_id, \(now.day), 0, 0, 1 FROM releases JOIN services ON services.id = releases.service_id
      WHERE releases.id = \(release.rawValue)
      ON CONFLICT DO UPDATE SET missing_lists = missing_lists + 1 WHERE missing_lists < \(maxMissingListsPerDay)
      """) == 1
  }

  /// Counts the session the report ended as crashed, with that session's weight, so crashed over sessions is a rate
  /// whichever of the two is read.
  public func countCrashedSession(_ report: ReportSender, weight: Estimated) throws {
    try db.execute(
      """
      INSERT INTO exposure_minutes (service_id, release_id, minute, units_sampled, units_estimated,
      crashed_sampled, crashed_estimated)
      VALUES (\(report.service.rawValue), \(report.release.rawValue), \(report.receivedAt.minute), 0, 0, 1,
      \(weight.weight))
      ON CONFLICT DO UPDATE SET crashed_sampled = crashed_sampled + 1,
      crashed_estimated = crashed_estimated + excluded.crashed_estimated
      """)
  }

  /// Forgets the report's body, its file deleted once the transaction commits, or its texts in its row, and deletes the lines
  /// sent as its context, which stay counted on its day: a problem past the keep rule is counted, and neither its body nor its context is kept.
  public func dropBodyAndContext(of report: ReportID) throws {
    try db.execute(
      """
      UPDATE reports SET blob_key = NULL, logged = NULL, attributes = NULL, before = NULL WHERE id = \(report.rawValue)
      """)
    try db.execute("DELETE FROM lines WHERE context_of_report = \(report.rawValue)")
  }

  /// Adds debug ids of the app's own to the release, those it held kept, while it has fewer than `maxDebugIDsPerRelease`:
  /// answers how many it has no room for. An id held without its binary's name takes the name a later report gives it.
  /// Each is sought by its key and counted in the release's row, so the last of a release costs what the first did.
  public func addDebugIDs(_ ids: [NamedDebugID], to release: ReleaseID) throws -> Int {
    var leftOut = 0
    for id in ids {
      if let held = try db.row(heldDebugIDQuery(id.debugID, of: release)) {
        let named: String? = try held["binary"]
        if named == nil, let binary = id.binary {
          try db.execute(
            """
            UPDATE release_debug_ids SET binary = \(binary) WHERE release_id = \(release.rawValue)
            AND kind = \(id.kind.rawValue) AND debug_id = \(id.id)
            """)
        }
        continue
      }
      guard try db.execute(debugIDRoomTaken(of: release)) == 1 else {
        leftOut += 1
        continue
      }
      try db.execute(
        """
        INSERT INTO release_debug_ids (release_id, kind, debug_id, binary)
        VALUES (\(release.rawValue), \(id.kind.rawValue), \(id.id), \(id.binary))
        """)
    }
    return leftOut
  }
}

/// The read by which `WriteTx.addDebugIDs` finds an id of the release's.
func heldDebugIDQuery(_ id: DebugID, of release: ReleaseID) -> SQL {
  """
  SELECT binary FROM release_debug_ids WHERE release_id = \(release.rawValue) AND kind = \(id.kind.rawValue)
  AND debug_id = \(id.id)
  """
}

/// The write by which `WriteTx.addDebugIDs` counts one more of the release's, of no row where it has the most.
func debugIDRoomTaken(of release: ReleaseID) -> SQL {
  """
  UPDATE releases SET debug_ids = debug_ids + 1
  WHERE id = \(release.rawValue) AND debug_ids < \(maxDebugIDsPerRelease)
  """
}

extension ReadTx {
  /// The release's unsymbolicated errors in the minutes, as a look's evidence holds them.
  public func unsymbolicated(release: ReleaseID, minutes: ClosedRange<Int64>) throws
    -> Unsymbolicated
  {
    try unsymbolicated(
      in: "release_id = \(release.rawValue)", minutes: minutes, missingFirst: "0"
    ).map {
      Unsymbolicated(errors: $0.errors, missing: $0.missing)
    } ?? .none
  }

  /// The unsymbolicated errors of every release of the project's service in the minutes, with the symbol files they lacked,
  /// those still missing first (`isMissingFile`), how many of them are, and the minute of the newest error; nil where there
  /// is none.
  public func unsymbolicated(
    service: ServiceID, of project: ProjectID, minutes: ClosedRange<Int64>
  ) throws -> (errors: Int, missing: LackedFiles, awaited: Int, lastMinute: Int64)? {
    try unsymbolicated(
      in: "release_id IN (SELECT id FROM releases WHERE service_id = \(service.rawValue))",
      minutes: minutes, missingFirst: isMissingLackedFile(of: project))
  }

  /// The files are ranked and counted by the query, as an app's key is enough to name any number of them. Of those that a
  /// row counts and does not name nobody knows which another row has too, so the most that one row has is the least there
  /// are.
  private func unsymbolicated(
    in releases: SQL, minutes: ClosedRange<Int64>, missingFirst isMissing: SQL
  ) throws -> (errors: Int, missing: LackedFiles, awaited: Int, lastMinute: Int64)? {
    let rows: SQL =
      "\(sql: releases) AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)"
    guard let sums = try db.row(unsymbolicatedQuery(rows)), let errors = try sums["errors"] as Int?
    else { return nil }
    let files = try db.rows(
      lackedFilesQuery(by: rows, first: isMissing, limit: maxMissingListed))
    return (
      errors: errors,
      missing: LackedFiles(
        try files.map { try $0.json("file") }, of: max(try sums["most"], try among(files)),
        isAtLeast: try sums["is_cut"]),
      awaited: try files.first?["awaited"] ?? 0, lastMinute: try sums["last"]
    )
  }

  /// The release's unsymbolicated errors but `report` that arrived in `time`'s hour and keep their bodies, those past
  /// `enough` left uncounted: the read reports of an error that have a body and no group.
  public func keptUnsymbolicatedBodies(
    of release: ReleaseID, inHourOf time: Timestamp, besides report: ReportID?, enough: Int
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

/// Whether the errors of a row of `unsymbolicated_minutes` lacked more files than the row names.
let isCut: SQL = "json_extract(missing, '$.count') > json_array_length(missing, '$.rows')"

/// Whether the errors of a row of `unsymbolicated_minutes` lacked a symbol file: those of any other lacked the room of
/// their day for one more group.
let lackedAFile: SQL = "(json_extract(missing, '$.count') > 0)"

/// The sums of the unsymbolicated errors that the `rows` of `unsymbolicated_minutes` count, of the most files that one of
/// them lacked, and whether one lacked more than its row names (`maxMissingListed`).
func unsymbolicatedQuery(_ rows: SQL) -> SQL {
  """
  SELECT SUM(count) AS errors, MAX(minute) AS last, MAX(json_extract(missing, '$.count')) AS most,
  MAX(\(sql: isCut)) AS is_cut
  FROM unsymbolicated_minutes WHERE \(sql: rows)
  """
}

/// Whether the project has no symbol file of the `kind` and the `id`, and has not declared the `binary` that a frame named
/// it by, NULL where none did, symbol-less: the one meaning of a missing file, for a release's debug id and for a file that
/// an error lacked, whose id its release may have no room for (`maxDebugIDsPerRelease`).
func isMissingFile(of project: ProjectID, kind: SQL, id: SQL, binary: SQL) -> SQL {
  """
  (NOT EXISTS (SELECT 1 FROM symbol_files WHERE project_id = \(project.rawValue) AND kind = \(sql: kind)
  AND debug_id = \(sql: id)) AND NOT EXISTS (SELECT 1 FROM symbolless_binaries
  WHERE project_id = \(project.rawValue) AND name = \(sql: binary)))
  """
}

/// Whether a file of `lackedFilesQuery` is missing still.
func isMissingLackedFile(of project: ProjectID) -> SQL {
  isMissingFile(
    of: project, kind: "json_extract(named, '$.kind')", id: "json_extract(named, '$.id')",
    binary: "json_extract(named, '$.binary')")
}

/// The file that `named`, a row's file with the binary's name that a frame said, is by its id alone, as JSON.
func fileAlone(_ named: SQL) -> SQL { "json_remove(\(sql: named), '$.binary')" }

/// The first `limit` of the different symbol files that the `rows` of `unsymbolicated_minutes` name and `asked` holds of
/// (of each, as `file.value`), those first of which `isMissing` holds (of each, as `named`), then by kind and id, with how
/// many there are and how many `isMissing` holds of. One that two errors named by two binaries is one file, missing where
/// either is.
func lackedFilesQuery(
  by rows: SQL, that asked: SQL = "TRUE", first isMissing: SQL = "0", limit: Int
) -> SQL {
  """
  WITH lacked AS MATERIALIZED (SELECT DISTINCT file.value AS named
  FROM unsymbolicated_minutes, json_each(unsymbolicated_minutes.missing, '$.rows') AS file
  WHERE \(sql: rows) AND \(sql: asked)),
  told AS (SELECT \(sql: fileAlone("named")) AS file, MAX(\(sql: isMissing)) AS is_awaited FROM lacked GROUP BY 1)
  SELECT file, COUNT(*) OVER () AS among, SUM(is_awaited) OVER () AS awaited FROM told
  ORDER BY is_awaited DESC, json_extract(file, '$.kind'), json_extract(file, '$.id') LIMIT \(limit)
  """
}

/// The read of `ReadTx.keptUnsymbolicatedBodies`, through an index that holds the kept ones alone.
func keptUnsymbolicatedBodiesQuery(
  of release: ReleaseID, inHourOf time: Timestamp, besides report: ReportID?, enough: Int
) -> SQL {
  let start = time.hour * 3_600_000_000
  return """
    SELECT COUNT(*) FROM (SELECT 1 FROM reports WHERE release_id = \(release.rawValue) AND received_at >= \(start)
    AND received_at < \(start + 3_600_000_000) AND \(sql: isKeptUngrouped) AND id IS NOT \(report?.rawValue)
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
