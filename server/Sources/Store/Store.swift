public import Domain
import Foundation
import OneSQLite
import Synchronization

/// The SQLite file, the one way to it: a write is one transaction (`write`), a read one snapshot (`read`). Each write asks
/// last whether the files at the path are still those that are open here, and none is made from the first that finds one
/// lost, that one's own neither. Once a loss is known no call comes to the database, and one under way that fails throws the loss.
public final class Store: Sendable {
  /// Not private for this module's tests alone, which ask the plan of each statement that ran on it.
  let database: SQLiteDatabase
  /// As it was opened.
  public let path: String
  /// What was found lost first, which stands until the process ends, whatever comes back to the path. `SQLiteDatabase.damageMet` keeps
  /// damage by itself, but not a lost file, which a later look may not show, nor that `whenLost` was called. A lock, as the body of a
  /// write reads it, which the writer's thread calls and no task awaits.
  private let firstLoss = Mutex<DatabaseLost?>(nil)
  private let whenLost: @Sendable (DatabaseLost) -> Void
  /// The tests' lever on a database that fails, is slow, or holds its writes under a running server, while a file is at
  /// this path: its text picks which, as `leverText` says.
  private let failingWhileFileAt: String?
  let writesBegun = Mutex(0)

  /// Opens the database `make` made at `path`. `whenLost` is called once, as a loss is found, on the thread that found it.
  public init(
    path: String, failingWhileFileAt: String? = nil,
    whenLost: @escaping @Sendable (DatabaseLost) -> Void = { _ in }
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
      let refused = SQLiteError.cannotOpen(path: opened, log: log, failure)
      let nextOpen = StoreError.NextOpen(
        filesChanged: failure.filesChangedDuringTheOpen,
        endsByItself: refused.openAgain == .canGoThroughByItself)
      if nextOpen != .losesRows, failure.isNotADatabase {
        throw StoreError.notADatabase(path: path)
      }
      throw StoreError.cannotOpen(path: path, why: "\(refused)", nextOpen: nextOpen)
    }
    try await Self.readTheVersion(of: database, at: path) { [database] in await database.close() }
  }

  /// The first read of a database that was just opened: throws where it is of another version than this vigil's, or cannot be read,
  /// once `closing` has closed it. A test calls it with a database that was damaged since its open, and counts the closes.
  static func readTheVersion(
    of database: SQLiteDatabase, at path: String, closing: () async -> SQLiteClose
  ) async throws {
    do {
      let version = try await database.read { tx in try tx.value("PRAGMA user_version") ?? 0 }
      guard version == schemaVersion else {
        throw StoreError.otherSchema(path: path, version: version)
      }
    } catch {
      if let damage = await damageMet(by: database) {
        // left open, as a close of a damaged one is refused
        throw damage
      }
      if let open = await closing().whyItIsOpen(at: path) {
        throw NotClosedEither(first: error, close: open)
      }
      throw error
    }
  }

  /// Makes a database at `path`, where no file is; one that fails leaves no file and no log, but where its files changed under it
  /// or it could not be closed, and a file already there is never touched, so of two processes making one the second is refused.
  /// Nor is a log of a database whose file is missing or empty, nor what stands at the path beside it.
  public static func make(at path: String) async throws {
    let database: SQLiteDatabase
    do {
      database = try SQLiteDatabase(path: path, file: .mustBeNew)
    } catch .fileExists {
      throw StoreError.fileExists(path: path)
    } catch .logWithoutDatabase(_, let log) {
      throw StoreError.logWithoutDatabase(path: path, log: log)
    } catch .cannotOpen(let made, let log, let failure) where failure.filesChangedDuringTheOpen {
      // what is at the path may be another's by now, so nothing is deleted
      throw SQLiteError.cannotOpen(path: made, log: log, failure)
    } catch {
      deleteHalfMade(at: path)
      throw error
    }
    let made: Result<Void, any Error>
    do {
      try await database.write { tx in
        for statement in schema {
          try tx.execute(statement)
        }
        try tx.execute("PRAGMA user_version = \(literal: schemaVersion)")
      }
      made = .success(())
    } catch {
      made = .failure(error)
    }
    // of one that stays open what is at the path may be another's too
    let open = await database.close().whyItIsOpen(at: path)
    switch (made, open) {
    case (.success, nil): return
    case (.success, let open?): throw open
    case (.failure(let error), let open?): throw NotClosedEither(first: error, close: open)
    case (.failure(let error), nil):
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
  /// are left in the `-wal` file beside it, for the next open to read. Where it throws, the database is open still, and nothing
  /// of it was copied or deleted: `DatabaseLost` of one that is lost, which is asked no more, as a file that was put back at the
  /// path could be written then, and `StoreError.notClosed` where the system did not say whether one is.
  public func close() async throws { try await close { await database.close() } }

  /// `close`, by a `closing` that a test counts: it is called once, whatever it answers.
  func close(by closing: () async -> SQLiteClose) async throws {
    try await refuseALostOne()
    switch await closing().whyItIsOpen(at: path) {
    case nil: return
    case let found as DatabaseLost: throw lose(found)
    case let error?: throw lost ?? error
    }
  }

  /// Closes a database whose files a test deleted or damaged, which `close` leaves open: for tests alone, as the last writes go with it.
  func closeGivingUpLostFiles() async {
    await database.closeGivingUpLostFiles()
  }

  /// What was found lost of the database, nil while nothing was.
  public var lost: DatabaseLost? { firstLoss.withLock { $0 } }

  /// Throws what was found lost, by any call before.
  private func refuseALostOne() async throws {
    if let lost { throw lost }
    if let damage = await Self.damageMet(by: database) { throw lose(damage) }
  }

  /// `refuseALostOne` inside the body of a write, which is rolled back by it: `tellingALoss` then tells the damage as the loss.
  private func refuseALostOneInAWrite() throws {
    if let lost { throw lost }
    if let met = database.damageMet { throw met }
  }

  /// The damage that a call on the database has met, one whose body caught the error or whose caller had gone too, and nil where none
  /// has. `lostFiles()` sees nothing of a file that was written over or cut; what it sees beside it is told too, as where the file was
  /// emptied, or moved after it was written over.
  private static func damageMet(by database: SQLiteDatabase) async -> DatabaseLost? {
    guard let met = database.damageMet else { return nil }
    var found = DatabaseLost(files: [], error: met.wordsOfItsFailure)
    do {
      found.files = try await database.lostFiles().map(DatabaseLost.LostFile.init)
    } catch {
      found.error = "\(met.wordsOfItsFailure), and its files could not be looked at: \(error)"
    }
    return found
  }

  /// Asks the system whether the files at the path are those that are open here, for what comes before a write and is not to be
  /// done where they are not: a write asks by itself. It takes some microseconds, and waits where every reader has a read under
  /// way, as it is one of them that is asked.
  public func lookForItsFiles() async throws {
    try await refuseALostOne()
    try refuse(lost: try await tellingALoss { try await database.lostFiles() })
  }

  private func refuse(lost files: [SQLiteLostFile]) throws {
    guard files.isEmpty else {
      throw lose(DatabaseLost(files: files.map(DatabaseLost.LostFile.init), error: nil))
    }
  }

  /// Keeps `found` where nothing was found before, and answers what was found first.
  private func lose(_ found: DatabaseLost) -> DatabaseLost {
    let before = firstLoss.withLock { first in
      defer { first = first ?? found }
      return first
    }
    if let before { return before }
    whenLost(found)
    return found
  }

  /// `call`, in whose place the loss is told where the database has met damage by its end: what a damaged file answered is no answer.
  /// Where another call found a file lost meanwhile, a call that failed throws that loss, whatever its own error is, and one that
  /// returned keeps its answer: a write has asked for its files last, and a read's snapshot is of before. An error that says damage
  /// while the database has met none, as of a temporary file of SQLite's, is one like any other.
  private func tellingALoss<T>(_ call: () async throws -> T) async throws -> T {
    let ended: Result<T, any Error>
    do { ended = .success(try await call()) } catch { ended = .failure(error) }
    if database.damageMet != nil { try await refuseALostOne() }
    if case .failure = ended, let lost { throw lost }
    return try ended.get()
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
  /// cancels a stop. Once a loss is known it is refused before it comes to the writer, for which it could wait the whole
  /// `busyTimeout`, and no transaction is begun; the two looks inside the transaction are for a loss that was found since.
  public func writeAtAStop<T: Sendable>(_ body: @Sendable (WriteTx) throws -> T) async throws -> T {
    try await refuseALostOne()
    try failByLever(reading: false)
    return try await tellingALoss {
      try await database.write { tx in
        // on the writer's thread, so that a write that waited as the loss was found is not begun
        try refuseALostOneInAWrite()
        let result = try body(WriteTx(db: tx))
        // last, so that a loss that came while the body ran is seen, also one that a read met or this body caught, which SQLite
        // could commit after, and nothing is written
        try refuseALostOneInAWrite()
        try refuse(lost: try tx.lostFiles())
        return result
      }
    }
  }

  /// What DATABASE_FAILS_WHILE's file says while it is there: `writes` fails the writes alone, `late` no read or
  /// write but answers a read with a time limit as one that ran past it, `crowded` the same as one no reader was free
  /// for, `held <n>` none but keeps each write after the store's first n waiting until the file says otherwise or its task is
  /// cancelled, and any other text fails every one.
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
      !["late", "crowded"].contains(text),
      !text.hasPrefix("held ")
    else { return }
    if !reading || text != "writes" {
      throw StoreError.failingByLever(path: failingWhileFileAt)
    }
  }

  /// Runs `body` on a snapshot, beside the writer. None is begun once a loss was found.
  public func read<T: Sendable>(_ body: @Sendable (ReadTx) throws -> T) async throws -> T {
    try await refuseALostOne()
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
    try await refuseALostOne()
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

/// The error that ended the use of a database, `first`, and why it could not be closed after it.
public struct NotClosedEither: Error, CustomStringConvertible {
  public var first: any Error
  /// `DatabaseLost` or `StoreError.notClosed`.
  public var close: any Error

  public var description: String { "\(first). Nor was the database closed after it: \(close)" }
}

extension SQLiteClose {
  /// `DatabaseLost`, or `StoreError.notClosed` where the look for the files failed; nil of a database that is closed.
  fileprivate func whyItIsOpen(at path: String) -> (any Error)? {
    switch self {
    case .closed: nil
    case .stillOpen(let files):
      DatabaseLost(files: files.map(DatabaseLost.LostFile.init), error: nil)
    case .stillOpenAsAFileIsDamaged(let error):
      DatabaseLost(files: [], error: error.wordsOfItsFailure)
    case .stillOpenAsTheLookFailed(let error):
      StoreError.notClosed(path: path, why: error.wordsOfItsFailure)
    }
  }
}

extension SQLiteError {
  /// Without the package's advice, which is for a program that runs on.
  fileprivate var wordsOfItsFailure: String {
    if case .failed(let failure) = self { failure.words } else { "\(self)" }
  }
}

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
