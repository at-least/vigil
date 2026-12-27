public import Domain
import Foundation
import OneSQLite
import Synchronization

/// The SQLite file, the one way to it: a write is one transaction (`write`), a read one snapshot (`read`). Each write asks
/// last whether the files at the path are still those that are open here, and none is made from the first that finds one
/// lost, that one's own neither.
public final class Store: Sendable {
  /// Not private for this module's tests alone, which ask the plan of each statement that ran on it.
  let database: SQLiteDatabase
  /// As it was opened.
  public let path: String
  /// What was found lost first, which stands until the process ends: a file that comes back lacks what was written since. A
  /// lock, as the body of a write reads it, which the writer's thread calls and no task awaits.
  private let firstLoss = Mutex<DatabaseLost?>(nil)
  private let whenLost: @Sendable () -> Void
  /// The tests' lever on a database that fails, is slow, or holds its writes under a running server, while a file is at
  /// this path: its text picks which, as `leverText` says.
  private let failingWhileFileAt: String?
  let writesBegun = Mutex(0)

  /// Opens the database `make` made at `path`. `whenLost` is called as a file of it is found lost, and again as a read
  /// first fails of the lost one, by which a copy made before may lack rows.
  public init(
    path: String, failingWhileFileAt: String? = nil,
    whenLost: @escaping @Sendable () -> Void = {}
  ) async throws {
    self.path = path
    self.failingWhileFileAt = failingWhileFileAt
    self.whenLost = whenLost
    do {
      database = try SQLiteDatabase(path: path, file: .mustExist)
    } catch .noFile {
      throw StoreError.noFile(path: path)
    } catch .logWithoutDatabase(_, let log) {
      throw StoreError.logWithoutDatabase(path: path, log: log)
    } catch .emptyFile {
      throw StoreError.emptyFile(path: path)
    } catch .cannotOpen(let opened, let log, let failure) {
      if let lost = failure.lostLog {
        throw StoreError.logLostInTheOpen(path: path, log: lost.path, writes: .init(lost.writes))
      }
      // before what else the failure is: beside a change of the files its code may be any other's
      let nextOpen = StoreError.NextOpen(
        filesChanged: failure.filesChangedDuringTheOpen, endsByItself: failure.endsByItself)
      if nextOpen != .losesRows, failure.isNotADatabase {
        throw StoreError.notADatabase(path: path)
      }
      throw StoreError.cannotOpen(
        path: path, why: "\(SQLiteError.cannotOpen(path: opened, log: log, failure))",
        nextOpen: nextOpen)
    }
    do {
      let version = try await database.read { tx in try tx.value("PRAGMA user_version") ?? 0 }
      guard version == schemaVersion else {
        throw StoreError.otherSchema(path: path, version: version)
      }
    } catch {
      await database.close()
      throw error
    }
  }

  /// Makes a database at `path`, where no file is; one that fails leaves no file and no log, but where its files changed under it,
  /// and a file already there is never touched, so of two processes making one the second is refused. Nor is a log of a database whose file is missing
  /// or empty, nor what stands at the path beside it.
  public static func make(at path: String) async throws {
    do {
      let database = try SQLiteDatabase(path: path, file: .mustBeNew)
      do {
        try await database.write { tx in
          for statement in schema {
            try tx.execute(statement)
          }
          try tx.execute("PRAGMA user_version = \(literal: schemaVersion)")
        }
      } catch {
        await database.close()
        throw error
      }
      await database.close()
    } catch SQLiteError.fileExists {
      throw StoreError.fileExists(path: path)
    } catch SQLiteError.logWithoutDatabase(_, let log) {
      throw StoreError.logWithoutDatabase(path: path, log: log)
    } catch SQLiteError.cannotOpen(let made, let log, let failure)
      where failure.filesChangedDuringTheOpen
    {
      // what is at the path may be another's by now, so nothing is deleted
      throw SQLiteError.cannotOpen(path: made, log: log, failure)
    } catch {
      deleteHalfMade(at: path)
      throw error
    }
  }

  /// Deletes what a making that failed left: the file, and then the log, which the close may leave, as on a full disk. Where no file
  /// is there none was made, as an open is refused before that for what lies beside the path: that stays. The
  /// log goes only once the file is gone: a log alone is refused by the next open, while a file whose log was deleted can
  /// open as if it were whole.
  static func deleteHalfMade(at path: String) {
    guard unsafe unlink(path) == 0 else { return }
    unsafe unlink(path + "-wal")
  }

  /// Returns once the calls already made have run and the file alone is the whole database: without it the last writes
  /// are left in the `-wal` file beside it, for the next open to read. A database that was found lost stays open until the
  /// process ends: its close would write the log into a file that was emptied, and delete the log at the path, which may be
  /// another's.
  public func close() async {
    guard lost == nil else {
      // held for good, as the end of its last holder closes it too
      _ = unsafe Unmanaged.passRetained(database)
      return
    }
    await database.close()
  }

  /// What was found lost of the database, nil while nothing was.
  public var lost: DatabaseLost? { firstLoss.withLock { $0 } }

  private func refuseALostOne() throws {
    if let lost { throw lost }
  }

  /// Asks the system whether the files at the path are those that are open here, for what comes before a write and is not to be
  /// done where they are not: a write asks by itself. It takes some microseconds, and waits where every reader has a read under
  /// way, as it is one of them that is asked.
  public func lookForItsFiles() async throws {
    try refuseALostOne()
    try refuse(lost: try await database.lostFiles())
  }

  private func refuse(lost files: [SQLiteLostFile]) throws {
    guard files.isEmpty else {
      throw lose(DatabaseLost(files: files.map(DatabaseLost.LostFile.init), error: nil))
    }
  }

  /// Keeps `found` where nothing was found before, and answers what was found first, with the error of a read that failed since:
  /// a copy may lack rows by it.
  private func lose(_ found: DatabaseLost) -> DatabaseLost {
    let (lost, isNews) = firstLoss.withLock { first in
      var lost = first ?? found
      lost.error = lost.error ?? found.error
      defer { first = lost }
      return (lost, first != lost)
    }
    if isNews { whenLost() }
    return lost
  }

  /// `call`, whose failure is the loss where it is one that a file gives which was written over or cut, as `lostFiles()` sees
  /// neither. What they see is told with it, as where the file was emptied too, or moved after it was written over.
  private func tellingALoss<T>(_ call: () async throws -> T) async throws -> T {
    do {
      return try await call()
    } catch SQLiteError.failed(let failure) where failure.isOfNoDatabasesPages {
      var found = DatabaseLost(files: [], error: failure.words)
      do {
        found.files = try await database.lostFiles().map(DatabaseLost.LostFile.init)
      } catch {
        found.error = "\(failure.words), and its files could not be looked at: \(error)"
      }
      throw lose(found)
    }
  }

  /// Writes the whole of a database that was found lost into a new file at `path`, once the writes under way have ended; those
  /// that wait are refused. Reads go on beside it, by one reader less. Answers why its folder could not be flushed where the
  /// copy is whole all the same: a later flush that succeeds tells nothing of what that one lost. Where a read or a write has
  /// failed of the lost file by the time that those writes have ended, one is made `evenAfterAFailedRead` alone.
  public func writeCopy(to path: String, evenAfterAFailedRead: Bool) async throws(CopyFailed)
    -> String?
  {
    do {
      // the writer answers it once each write called before has ended, and takes no lock for it that another process may hold
      _ = try await database.pagesWritten()
    } catch {
      throw CopyFailed(reason: String(describing: error), cause: .other)
    }
    while leverText == copyHeld {
      // nothing cancels a copy, and where something did, it would go on
      try? await Task.sleep(for: .milliseconds(10))
    }
    if !evenAfterAFailedRead, let error = lost?.error {
      throw CopyFailed(reason: error, cause: .aReadFailed)
    }
    do {
      try await database.writeCopy(to: path)
      return nil
    } catch SQLiteError.cannotWriteCopy(_, let failure)
      where failure.extendedCode == folderNotFlushed
    {
      return failure.words
    } catch SQLiteError.cannotWriteCopy(_, let failure) {
      throw CopyFailed(
        reason: failure.words, cause: failure.isOfNoDatabasesPages ? .pagesAreGone : .other)
    } catch {
      throw CopyFailed(reason: String(describing: error), cause: .other)
    }
  }

  /// Why the copy just made of the lost database may lack rows: by what was found first, which stands whatever comes to the
  /// path, or by another file that has come there since.
  public func doubtOfTheCopy() async -> String? {
    if let doubt = lost?.doubt { return doubt }
    do {
      let files = try await database.lostFiles()
      // none where a folder that was moved is back: the files at the paths are those that are open
      guard !files.isEmpty else { return nil }
      return DatabaseLost(files: files.map(DatabaseLost.LostFile.init), error: nil).doubt
    } catch {
      return
        "whether another file has come to the database's path could not be looked at (\(error))"
    }
  }

  /// Runs `body` in one write transaction, committed when it returns and rolled back when it throws. Its closure is
  /// synchronous, so nothing in it waits on the network while it holds the writer. `lookingFirst` is for a body that does what no
  /// rollback takes back: the database's files are looked for before it too, once the writer is its own.
  public func write<T: Sendable>(
    lookingFirst: Bool = false, _ body: @Sendable (WriteTx) throws -> T
  ) async throws -> T {
    try await waitWhileHeld()
    return try await writeAtAStop { tx in
      if lookingFirst { try refuse(lost: try tx.db.lostFiles()) }
      return try body(tx)
    }
  }

  /// `write` for what a stop stores once it has cancelled the sweep and the worker: the lever's `held` holds it not, as nothing
  /// cancels a stop.
  public func writeAtAStop<T: Sendable>(_ body: @Sendable (WriteTx) throws -> T) async throws -> T {
    try failByLever(reading: false)
    return try await tellingALoss {
      try await database.write { tx in
        // on the writer's thread: the copy lacks a write that waited for those before it until it was begun
        try refuseALostOne()
        let result = try body(WriteTx(db: tx))
        // last, so that a loss that came while the body ran is seen, and nothing is written
        try refuse(lost: try tx.lostFiles())
        return result
      }
    }
  }

  /// What DATABASE_FAILS_WHILE's file says while it is there: `writes` fails the writes alone, `late` no read or
  /// write but answers a read with a time limit as one that ran past it, `crowded` the same as one no reader was free
  /// for, `copy held` none but keeps the copy of a lost database waiting, `held <n>` none but keeps each write after
  /// the store's first n waiting until the file says otherwise or its task is cancelled, and any other text fails
  /// every one.
  private var leverText: String? {
    guard let failingWhileFileAt,
      let text = try? String(contentsOfFile: failingWhileFileAt, encoding: .utf8)
    else { return nil }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func waitWhileHeld() async throws {
    let write = writesBegun.withLock { begun in
      begun += 1
      return begun
    }
    while let text = leverText, text.hasPrefix("held "), let free = Int(text.dropFirst(5)),
      write > free
    {
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  private func failByLever(reading: Bool) throws {
    guard let failingWhileFileAt, let text = leverText,
      !["late", "crowded", copyHeld].contains(text),
      !text.hasPrefix("held ")
    else { return }
    if !reading || text != "writes" {
      throw StoreError.failingByLever(path: failingWhileFileAt)
    }
  }

  /// Runs `body` on a snapshot, beside the writer.
  public func read<T: Sendable>(_ body: @Sendable (ReadTx) throws -> T) async throws -> T {
    try failByLever(reading: true)
    return try await tellingALoss {
      try await database.read { tx in try body(ReadTx(db: tx)) }
    }
  }

  /// Runs `body` on a snapshot, interrupted past `limit`, counted from the call: an agent's question that would hold a
  /// reader for long is refused with `StoreError.timedOut`, and one no reader was free for with `.noReader`.
  public func read<T: Sendable>(
    within limit: Duration, _ body: @Sendable (ReadTx) throws -> T
  ) async throws -> T {
    switch leverText {
    case "late": throw StoreError.timedOut(limit)
    case "crowded": throw StoreError.noReader(waited: limit)
    default: break
    }
    try failByLever(reading: true)
    do {
      return try await tellingALoss {
        try await database.read(within: limit) { tx in try body(ReadTx(db: tx)) }
      }
    } catch SQLiteError.timedOut(let sql, _) {
      throw sql == nil ? StoreError.noReader(waited: limit) : .timedOut(limit)
    }
  }

  /// The `columns` of each row of a query, each value as its storage class and its text (`INTEGER 7`), for tests that
  /// pin the stored format.
  func storedValues(_ columns: [String], _ sql: SQL) async throws -> [[String]] {
    try await database.read { tx in
      try tx.rows(ofATest(sql)).map { row in
        try columns.map { column in
          switch try row[column] as SQLiteValue {
          case .null: "NULL"
          case .integer(let number): "INTEGER \(number)"
          case .real(let number): "REAL \(number)"
          case .text(let text): "TEXT \(text)"
          case .blob(let bytes): "BLOB \(bytes.count) bytes"
          }
        }
      }
    }
  }

  /// The `columns` of every row of a table in the order of its rowid, or of its `first` column where it names one, as
  /// `storedValues` writes them: for the tests of a target that may write no SQL.
  func storedRows(_ table: String, _ columns: [String], by first: String = "rowid") async throws
    -> [[String]]
  {
    try await storedValues(
      columns, "SELECT * FROM \(identifier: table) ORDER BY \(identifier: first)")
  }

  /// Every column of every table, for the test that holds hazard 7's allow-list.
  public func columns() async throws -> [SchemaColumn] {
    try await database.read { tx in
      try tx.rows(
        ofATest(
          """
          SELECT made.name AS "table", held.name, held.type
          FROM sqlite_schema AS made, pragma_table_info(made.name) AS held
          WHERE made.type = 'table' AND made.name NOT LIKE 'sqlite_%' ORDER BY made.name, held.cid
          """)
      ).map {
        SchemaColumn(table: try $0["table"], name: try $0["name"], declaredType: try $0["type"])
      }
    }
  }
}

/// `sql` marked as a statement of a test's own, by which the store's tests tell it from vigil's, whose plans they judge.
func ofATest(_ sql: SQL) -> SQL { "\(sql: sql) \(sql: testsMark)" }

/// What stands at the end of a test's own statement.
let testsMark: SQL = "/* a test's own */"

/// What DATABASE_FAILS_WHILE's file says for a copy that waits.
private let copyHeld = "copy held"

/// No whole copy of the database was written.
public struct CopyFailed: Error {
  public enum Cause: Sendable {
    /// Pages of the database are gone that no other call gives back, so that the next copy fails as this one did.
    case pagesAreGone
    /// None was begun, as a read or a write had failed of the lost file.
    case aReadFailed
    case other
  }

  public var reason: String
  public var cause: Cause
}

/// SQLite's SQLITE_IOERR_DIR_FSYNC, which the package gives a copy that is whole and stays.
private let folderNotFlushed: Int32 = 1_290

/// SQLite's SQLITE_IOERR_SHORT_READ: the file ends before a page that it is to hold.
private let shortRead: Int32 = 522

/// SQLite's SQLITE_NOMEM.
private let noMemory: Int32 = 7
/// SQLite's SQLITE_PROTOCOL: others held the locks of the log too long in turn.
private let noLocks: Int32 = 15
/// SQLite's SQLITE_CANTOPEN, which the package gives with the step `openCheck` where the system started no thread.
private let cannotBeOpened: Int32 = 14

extension DatabaseLost.LostFile {
  fileprivate init(_ file: SQLiteLostFile) {
    let loss: Loss =
      switch file.loss {
      case .missing: .missing
      case .replaced: .replaced
      case .emptied: .emptied
      }
    self.init(name: String(file.path.split(separator: "/").last ?? ""), loss: loss)
  }
}

extension SQLiteFailure {
  /// Whether it is one that a file gives which something else than SQLite wrote over or cut.
  fileprivate var isOfNoDatabasesPages: Bool {
    isCorrupt || isNotADatabase || extendedCode == shortRead
  }

  /// Whether another program held a lock, or the machine had no memory or no thread to give, of an open that this refused.
  fileprivate var endsByItself: Bool {
    busyTimeout != nil || code == noMemory || code == noLocks
      || (code == cannotBeOpened && step == .openCheck)
  }

  /// SQLite's words or the package's own, without the package's advice: RUNBOOK.md has what is done here.
  fileprivate var words: String { "\(message) (\(extendedCode))" }
}

public struct SchemaColumn: Hashable, Sendable {
  public var table: String
  public var name: String
  public var declaredType: String
}

/// A write transaction: only `Store.write` makes one, and it is not Sendable, so it stays in its closure.
public struct WriteTx {
  let db: SQLiteWriteTx

  /// The reads, inside this transaction.
  public var read: ReadTx { ReadTx(db: db) }
}

/// A read on one snapshot: only `Store.read` and a `WriteTx` make one.
public struct ReadTx {
  let db: SQLiteReadTx

  /// The one integer a query answers, for tests.
  func count(_ sql: SQL) throws -> Int {
    try db.value(ofATest(sql)) ?? 0
  }
}
