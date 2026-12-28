public import Domain
import Foundation
import OneSQLite

/// A row a write needs is gone (another process, `project delete`, removed it since it was read), or a read took too
/// long.
public enum StoreError: Error, Equatable, Sendable, CustomStringConvertible {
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
  /// The system did not say whether a file of the database is lost, so it was not closed.
  case notClosed(path: String, why: String)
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
        + "it no more before RUNBOOK.md's \"A log without its database\" was read"
    case .cannotOpen(let path, let why, .mayDo):
      "the database at \(path) could not be opened, which can end by itself: open it again. \(why)"
    case .cannotOpen(let path, let why, .losesRows):
      "the file of the database at \(path), or what is beside it, was moved, deleted or replaced while it was opened: "
        + "\(beforeThePageWasRead). \(why)"
    case .cannotOpen(let path, let why, .isNotKnown):
      "the database at \(path) could not be opened, and the file, or what is beside it, may have been moved, deleted or replaced "
        + "meanwhile: \(beforeThePageWasRead). \(why)"
    case .notClosed(let path, let why):
      "the database at \(path) was not closed, as the system did not say whether its files are at their paths: nothing was copied "
        + "or deleted, and its last writes may be in its log beside it, which the next open reads too. Look at the disk it is on. "
        + why
    case .fileExists(let path):
      "a database was to be made at \(path), and something is there, which is not touched: give another path, or move it away"
    case .notADatabase(let path):
      "the file at \(path) is no SQLite database: give the path of the one vigil made, or put its file back"
    case .emptyFile(let path):
      "the file at \(path) is empty: where a database was in it, open it no more before "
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
  "open it no more before RUNBOOK.md's \"A log without its database\" was read"

/// What an upsert sets the count `column` to: the row's with what was to be inserted, `maxStoredCount` at the
/// most.
func added(to column: String) -> SQL {
  "\(identifier: column) = MIN(\(identifier: column) + excluded.\(identifier: column), \(maxStoredCount))"
}

extension WriteTx {
  /// The group of the fingerprint. One that is added has `release` as the release of its first event, and takes its place among
  /// those which the project's apps, or its servers, make in a day: nil where the service holds none, and the day has no place for
  /// one more or for the hour of its first event.
  public func group(
    fingerprint: String, title: String, outcome: Outcome, isAWarning: Bool, release: ReleaseID,
    on day: ArrivalDay
  ) throws -> GroupID? {
    let held: GroupID? = try db.row(
      """
      SELECT id FROM groups WHERE service_id = \(day.service.rawValue) AND fingerprint = \(fingerprint)
      """)?.raw("id")
    if let held { return held }
    let places = try db.execute(
      """
      INSERT INTO sender_days (project_id, day, sender, rows, bytes, new_groups)
      SELECT project_id, \(day.at.day), \(day.sender.rawValue), 0, 0, 1 FROM services WHERE id = \(day.service.rawValue)
      ON CONFLICT DO UPDATE SET new_groups = new_groups + 1 WHERE new_groups < \(maxNewGroupsPerDay)
      AND new_counts < \(maxNewCountsPerDay)
      """)
    guard places == 1 else { return nil }
    return try db.row(
      """
      INSERT INTO groups (service_id, fingerprint, title, outcome, is_warning, first_release_id, seen_day)
      VALUES (\(day.service.rawValue), \(fingerprint), \(title), \(outcome.rawValue), \(isAWarning),
      \(release.rawValue), \(day.at.day))
      RETURNING id
      """)?.raw("id")
  }

  /// Puts the report in the group that it was counted in.
  public func setGroup(_ group: GroupID, of report: ReportID) throws {
    try db.execute(
      "UPDATE reports SET group_id = \(group.rawValue) WHERE id = \(report.rawValue)")
  }

  /// Forgets the report's body, its file deleted once the transaction commits, or its texts in its row.
  public func dropBody(of report: ReportID) throws {
    try db.execute(
      """
      UPDATE reports SET blob_key = NULL, logged = NULL, attributes = NULL, before = NULL WHERE id = \(report.rawValue)
      """)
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
