import Dispatch
import Domain
import Foundation
import OneSQLite
import OneSQLiteTesting
import Synchronization
import Testing
import VigilHarness

@testable import Store

/// Runs `body` while a second connection holds the database's one writer, and ends that write once `body` has ended.
private func whileAnotherWrites<T>(at path: String, _ body: () async throws -> T) async throws -> T
{
  let other = try SQLiteDatabase(path: path, file: .mustExist)
  let holding = AsyncStream<Void>.makeStream()
  let release = DispatchSemaphore(value: 0)
  let held = Task {
    // one that fails begins nothing, and is waited for no longer
    defer { holding.continuation.finish() }
    try await other.write { _ in
      holding.continuation.yield()
      release.wait()
    }
  }
  for await _ in holding.stream { break }
  let ended: Result<T, any Error>
  do { ended = .success(try await body()) } catch { ended = .failure(error) }
  release.signal()
  let wasHeld = await held.result
  // the database's file may be gone by then
  await other.closeGivingUpLostFiles()
  try wasHeld.get()
  return try ended.get()
}

/// The next open finds a whole database without what was in that log, so the refused one alone tells of it. Here the writes went
/// into the file, as the open itself still had the log.
@Test func anOpenDuringWhichTheLogGoesSaysWhatBecameOfItsWrites() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let refused = StoreError.logLostInTheOpen(
      path: path, log: try pathOfTheLog(of: path), writes: .inTheFile)
    try await losing(.log, duringTheOpenOf: path) {
      _ = await #expect(throws: refused) { _ = try await Store(path: path) }
    }
    #expect("\(refused)".contains("the writes in it are in the database's file now"))
    try await withStore(at: path) { store in
      let projects = try await store.read { tx in try tx.projects() }
      #expect(projects == [])
    }
  }
}

/// The writer would go on in a `-shm` that no later connection sees, so the open is refused, as one whose files changed: vigil's
/// command says then that a file went, and has no start made.
@Test func anOpenDuringWhichTheSharedMemoryGoesHasNoneAfterIt() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    try await losing(.sharedMemory, duringTheOpenOf: path) {
      let error = await #expect(throws: StoreError.self) { _ = try await Store(path: path) }
      guard case .cannotOpen(path, let why, .losesRows)? = error else {
        Issue.record(
          "Store(path:) as the -shm file went gave \(String(describing: error)), wanted StoreError.cannotOpen with .losesRows"
        )
        return
      }
      #expect(why.contains("-shm"), "\(why)")
    }
  }
}

/// A lock that another program held, or a want of memory, is met by the same open as a change of the files, and hides it by its code.
@Test func anOpenWhoseFilesChangedHasNoneAfterItWhateverElseRefusedIt() {
  #expect(StoreError.NextOpen(filesChanged: true, endsByItself: true) == .losesRows)
  #expect(StoreError.NextOpen(filesChanged: true, endsByItself: false) == .losesRows)
  #expect(StoreError.NextOpen(filesChanged: false, endsByItself: true) == .mayDo)
  #expect(StoreError.NextOpen(filesChanged: false, endsByItself: false) == .isNotKnown)
}

/// What is at the path by then may be another's, so a making that lost its files deletes none.
@Test func aMakingDuringWhichItsFilesChangeDeletesNothing() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await losing(.sharedMemory, duringTheOpenOf: path) {
      let error = await #expect(throws: SQLiteError.self) { try await Store.make(at: path) }
      guard case .cannotOpen(_, _, let failure)? = error else {
        Issue.record(
          "Store.make(at:) as the -shm file went gave \(String(describing: error)), wanted SQLiteError.cannotOpen"
        )
        return
      }
      #expect(failure.filesChangedDuringTheOpen)
    }
    #expect(FileManager.default.fileExists(atPath: path))
  }
}

/// A write that waits for the writer as the loss is found is refused before its body runs.
@Test func aWriteThatWaitedAsTheDatabaseWasFoundLostIsRefusedUnbegun() async throws {
  try await withStore(losesItsFiles: true) { store, path in
    let isBegun = Mutex(false)
    let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)
    let refused = try await whileAnotherWrites(at: path) {
      let waiting = try await callWaitingForALock {
        try await store.write { tx in
          isBegun.withLock { $0 = true }
          _ = try tx.insertProject(slug: "waited")
        }
      }
      try FileManager.default.moveItem(atPath: path, toPath: path + ".away")
      await #expect(throws: lost) { try await store.lookForItsFiles() }
      return waiting
    }
    await #expect(throws: lost) { try await refused.value }
    let hasBegun = isBegun.withLock { $0 }
    #expect(!hasBegun)
  }
}

/// A write that comes once the loss is known does not come to the lock that another connection holds: it would wait there for the
/// whole `busyTimeout`, past the time that its caller has for the answer.
@Test func aWriteAfterALossThatIsKnownIsRefusedWithoutAWaitForTheWriter() async throws {
  try await withStore(losesItsFiles: true) { store, path in
    let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)
    let begun = Mutex<[String]>([])
    try await whileAnotherWrites(at: path) {
      try FileManager.default.moveItem(atPath: path, toPath: path + ".away")
      await #expect(throws: lost) { try await store.lookForItsFiles() }
      let clock = ContinuousClock()
      let ofAWrite = await clock.measure {
        await #expect(throws: lost) {
          try await store.write { _ in begun.withLock { $0 += ["write"] } }
        }
      }
      #expect(ofAWrite < store.database.busyTimeout)
      let ofOneAtAStop = await clock.measure {
        await #expect(throws: lost) {
          try await store.writeAtAStop { _ in begun.withLock { $0 += ["writeAtAStop"] } }
        }
      }
      #expect(ofOneAtAStop < store.database.busyTimeout)
    }
    let bodies = begun.withLock { $0 }
    #expect(bodies == [])
  }
}

/// Runs a call of `store` whose body goes on to its end, `body`, only once another call has found the file at `path` lost.
private func findingTheFileLost(
  at path: String, duringACallOf store: Store, isAWrite: Bool,
  _ body: @escaping @Sendable () throws -> String
) async throws -> Result<String, any Error> {
  let begun = AsyncStream<Void>.makeStream()
  let isFound = DispatchSemaphore(value: 0)
  let call = Task {
    // one that begins no body is waited for no longer
    defer { begun.continuation.finish() }
    let waiting: @Sendable () throws -> String = {
      begun.continuation.yield()
      isFound.wait()
      return try body()
    }
    return isAWrite
      ? try await store.write { _ in try waiting() } : try await store.read { _ in try waiting() }
  }
  for await _ in begun.stream { break }
  let moved = Result { try FileManager.default.moveItem(atPath: path, toPath: path + ".away") }
  // what it found is in `store.lost`; the body goes on whatever it says
  try? await store.lookForItsFiles()
  isFound.signal()
  let ended = await call.result
  try moved.get()
  return ended
}

/// The call's own error would have its caller take it for one that is to be mended, or not to be sent again.
@Test(arguments: [true, false])
func aCallThatFailsOnceAnotherFoundTheFileLostThrowsTheLoss(_ isAWrite: Bool) async throws {
  try await withStore(losesItsFiles: true) { store, path in
    let ended = try await findingTheFileLost(at: path, duringACallOf: store, isAWrite: isAWrite) {
      throw Planted()
    }
    let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)
    #expect(throws: lost) { try ended.get() }
  }
}

/// Its snapshot is of before the loss, so what it answers is whole.
@Test func aReadThatReturnsOnceAnotherCallFoundTheFileLostKeepsItsAnswer() async throws {
  try await withStore(losesItsFiles: true) { store, path in
    let ended = try await findingTheFileLost(at: path, duringACallOf: store, isAWrite: false) {
      "read"
    }
    #expect(try ended.get() == "read")
    #expect(store.lost != nil)
  }
}

/// The close was asked for before the loss was found, and its look at the files failed by another cause.
@Test func aCloseThatFailsOnceAnotherCallFoundTheLossThrowsTheLoss() async throws {
  try await withNotes { store, path, told in
    let failure = try errorOfACall(.statement("SELECT 1"), extendedCode: 10, onDatabaseAt: path)
    try cut(path)
    let thrown = await #expect(throws: DatabaseLost.self) {
      try await store.close {
        _ = try? await store.read { tx in try readTheNotes(tx) }
        return .stillOpenAsTheLookFailed(failure)
      }
    }
    #expect(told() == [try #require(thrown)])
  }
}

/// The file may go while a body runs, and what that write stores would be in no file that the next start opens: so it is refused as
/// it ends, once for all that come after it.
@Test func aWriteDuringWhichTheFileGoesIsRefusedAndStoresNothing() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let told = Mutex<[DatabaseLost]>([])
    let store = try await Store(path: path, whenLost: { found in told.withLock { $0 += [found] } })
    let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)
    // in the log alone
    _ = try await store.write { tx in try tx.insertProject(slug: "before") }
    await #expect(throws: lost) {
      try await store.write { tx in
        _ = try tx.insertProject(slug: "during")
        try FileManager.default.moveItem(atPath: path, toPath: path + ".away")
      }
    }
    await #expect(throws: lost) {
      try await store.write { tx in _ = try tx.insertProject(slug: "after") }
    }
    // a read's answer would lack what the next start has
    await #expect(throws: lost) { _ = try await store.read { tx in try tx.projects() } }
    // the file is back, into which the close would move the log
    try FileManager.default.moveItem(atPath: path + ".away", toPath: path)
    let log = URL(filePath: path + "-wal")
    let before = try Data(contentsOf: log)
    await #expect(throws: lost) { try await store.close() }
    #expect(try Data(contentsOf: log) == before)
    #expect(!before.isEmpty)
    let found = told.withLock { $0 }
    #expect(found == [lost])
    await store.closeGivingUpLostFiles()
    try await withStore(at: path) { store in
      let stored = try await store.read { tx in try tx.projects() }
      #expect(stored.map(\.slug) == ["before"])
    }
  }
}

/// Runs `body` with a store on a database of vigil's that has a table `notes` of 300 rows on many pages, none of them read, and what
/// `whenLost` was told. `prepare` has the database before, closed again as the store opens it.
private func withNotes(
  _ prepare: (_ path: String) async throws -> Void = { _ in },
  _ body: (Store, _ path: String, _ told: () -> [DatabaseLost]) async throws -> Void
) async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let made = try SQLiteDatabase(path: path, file: .mustExist)
    try await made.write { tx in
      try tx.execute(
        "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL, key TEXT) STRICT")
      try tx.execute("CREATE INDEX notes_by_key ON notes (key)")
      for _ in 0..<300 {
        try tx.execute("INSERT INTO notes (body) VALUES (\(String(repeating: "n", count: 900)))")
      }
      try tx.execute("INSERT INTO notes (id, body, key) VALUES (2000, 'x', 'the key of a row')")
    }
    try #require(await made.close() == .closed)
    try await prepare(path)
    let told = Mutex<[DatabaseLost]>([])
    let store = try await Store(path: path, whenLost: { found in told.withLock { $0 += [found] } })
    let ended: Result<Void, any Error>
    do {
      // a write of the log's own, by which a transaction begins without a word of a file that was cut
      _ = try await store.write { tx in try tx.insertProject(slug: "before") }
      ended = .success(try await body(store, path) { told.withLock { $0 } })
    } catch { ended = .failure(error) }
    await store.closeGivingUpLostFiles()
    try ended.get()
  }
}

/// Cuts the file by its last ten pages, which are of the notes: `lostFiles()` sees nothing of it.
private func cut(_ path: String) throws {
  let file = try FileHandle(forUpdating: URL(filePath: path))
  defer { try? file.close() }
  try file.truncate(atOffset: try file.seekToEnd() - 10 * 4096)
}

/// Writes over the key of the one note that has one, in the index alone, which has the note's number behind it.
private func breakTheIndex(_ path: String) throws {
  var bytes = try Data(contentsOf: URL(filePath: path))
  let key = Data("the key of a row".utf8)
  let places = bytes.ranges(of: key + [0x07, 0xd0])
  try #require(places.count == 1)
  bytes.replaceSubrange(
    places[0].lowerBound..<places[0].lowerBound + key.count, with: Data("the key of none!".utf8))
  try bytes.write(to: URL(filePath: path))
}

/// Reads every page of the notes.
private func readTheNotes(_ tx: ReadTx) throws -> Int {
  try tx.count("SELECT sum(length(body)) FROM notes")
}

/// What was written over or cut is the loss once a call has met it, a write's or a read's.
@Test(arguments: [true, false])
func aDamagedFileThatACallMetIsTheLossAndEndsAllUse(_ isAWrites: Bool) async throws {
  try await withNotes { store, path, told in
    try cut(path)
    let lost = await #expect(throws: DatabaseLost.self) {
      if isAWrites {
        try await store.write { tx in _ = try readTheNotes(tx.read) }
      } else {
        try await store.read { tx in _ = try readTheNotes(tx) }
      }
    }
    #expect(lost?.files == [])
    #expect(lost?.error?.hasSuffix(" (11)") == true, "\(String(describing: lost))")
    let known = try #require(lost)
    await #expect(throws: known) { _ = try await store.read { tx in try tx.projects() } }
    await #expect(throws: known) { try await store.write { _ in } }
    await #expect(throws: known) { try await store.lookForItsFiles() }
    await #expect(throws: known) { try await store.close() }
    #expect(told() == [known])
  }
}

/// The calls by which a loss is found that the call which met it told nobody of.
enum NextCall: CaseIterable, Sendable {
  case read, readWithin, write, look, close

  func run(on store: Store) async throws {
    switch self {
    case .read: _ = try await store.read { tx in try tx.projects() }
    case .readWithin: _ = try await store.read(within: .seconds(10)) { tx in try tx.projects() }
    case .write: _ = try await store.write { tx in try tx.insertProject(slug: "after") }
    case .look: try await store.lookForItsFiles()
    case .close: try await store.close()
    }
  }
}

/// The error of the call that met the damage reached nobody, as of one whose caller had gone.
@Test(arguments: NextCall.allCases)
func damageWhoseErrorReachedNobodyIsFoundByTheNextCall(_ next: NextCall) async throws {
  try await withNotes { store, path, told in
    try cut(path)
    // past the store, which is so told nothing
    await #expect(throws: SQLiteError.self) {
      _ = try await store.database.read { tx in try readTheNotes(ReadTx(db: tx)) }
    }
    #expect(told() == [])
    let lost = await #expect(throws: DatabaseLost.self) { try await next.run(on: store) }
    #expect(lost?.error?.hasSuffix(" (11)") == true, "\(String(describing: lost))")
    #expect(told() == [try #require(lost)])
    #expect(store.lost == lost)
  }
}

/// SQLite ends the transaction itself at a log that was cut (522), and what a call throws then has a code that says no damage.
@Test(arguments: [true, false])
func damageThatABodyCaughtIsTheLossOfThatCall(_ isAWrites: Bool) async throws {
  try await withNotes { store, path, told in
    // by another connection, as the store's own writer would have the page in memory
    let other = try SQLiteDatabase(path: path, file: .mustExist)
    try await other.write { tx in try tx.execute("UPDATE notes SET body = 'x' WHERE id = 300") }
    let log = try FileHandle(forUpdating: URL(filePath: path + "-wal"))
    try log.truncate(atOffset: 100)
    try log.close()
    let caught = Mutex<[SQLiteError]>([])
    let reading: @Sendable (ReadTx) -> Void = { tx in
      do { _ = try readTheNotes(tx) } catch let error as SQLiteError {
        caught.withLock { $0 += [error] }
      } catch {}
    }
    let lost = await #expect(throws: DatabaseLost.self) {
      if isAWrites {
        try await store.write { tx in reading(tx.read) }
      } else {
        try await store.read(reading)
      }
    }
    let errors = caught.withLock { $0 }
    #expect(errors.count == 1)
    #expect(lost?.error?.hasSuffix(" (522)") == true, "\(String(describing: lost))")
    #expect(told() == [try #require(lost)])
    await other.closeGivingUpLostFiles()
  }
}

/// The open itself reads the first page, so the damage comes between the two: another connection writes that page anew, which its
/// version stands in, and the log that holds it is cut.
@Test func damageThatTheFirstReadOfAnOpenMeetsIsTheLossAndAsksForNoClose() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let opened = try SQLiteDatabase(path: path, file: .mustExist)
    let other = try SQLiteDatabase(path: path, file: .mustExist)
    try await other.write { tx in
      try tx.execute(ofATest("PRAGMA user_version = \(literal: schemaVersion)"))
    }
    let log = try FileHandle(forUpdating: URL(filePath: path + "-wal"))
    try log.truncate(atOffset: 100)
    try log.close()
    #expect(opened.damageMet == nil)
    var closes = 0
    let lost = await #expect(throws: DatabaseLost.self) {
      try await Store.readTheVersion(of: opened, at: path) {
        closes += 1
        return await opened.close()
      }
    }
    #expect(lost?.files == [])
    #expect(lost?.error?.hasSuffix(" (522)") == true, "\(String(describing: lost))")
    #expect(closes == 0)
    await opened.closeGivingUpLostFiles()
    await other.closeGivingUpLostFiles()
  }
}

/// SQLite would commit it (779, an index without its row): what is written after the loss is stored nowhere, and its caller is told so.
@Test func aWriteWhoseBodyCaughtTheDamageAndReturnedStoresNothing() async throws {
  try await withNotes(breakTheIndex) { store, path, told in
    let caught = Mutex<[SQLiteError]>([])
    let lost = await #expect(throws: DatabaseLost.self) {
      try await store.write { tx in
        _ = try tx.insertProject(slug: "during")
        do { try tx.db.execute(ofATest("DELETE FROM notes WHERE id = 2000")) } catch let error
          as SQLiteError
        { caught.withLock { $0 += [error] } }
      }
    }
    let errors = caught.withLock { $0 }
    #expect(errors.count == 1)
    #expect(lost?.error?.hasSuffix(" (779)") == true, "\(String(describing: lost))")
    #expect(told() == [try #require(lost)])
    let other = try SQLiteDatabase(path: path, file: .mustExist)
    let slugs = try await other.read { tx in
      try tx.values("SELECT slug FROM projects ORDER BY id") as [String]
    }
    #expect(slugs == ["before"])
    await other.closeGivingUpLostFiles()
  }
}

/// A full disk (13), a lock that another holds past the time that a call waits (5, 261), a disk that fails (10, 778), a want of
/// memory (7), a file system that is read-only (8), and one that says damage while the database's own files are whole: a temporary file
/// cut short (522), a full-text index that does not fit its table (267). It fails, and the next is served.
@Test(arguments: [13, 5, 261, 10, 778, 7, 8, 522, 267] as [Int32], [true, false])
func anOrdinaryFailureIsNoLossAndTheNextCallIsServed(_ code: Int32, _ isAWrites: Bool)
  async throws
{
  try await withStore { store, path in
    let failure = try errorOfACall(.statement("SELECT 1"), extendedCode: code, onDatabaseAt: path)
    await #expect(throws: SQLiteError.self) {
      if isAWrites {
        try await store.write { _ in throw failure }
      } else {
        try await store.read { _ in throw failure }
      }
    }
    #expect(store.lost == nil)
    let made = try await store.write { tx in try tx.insertProject(slug: "after") }
    #expect(made != nil)
  }
}

#if os(Linux)
  /// The disk takes no more of the log in the midst of a write: that write fails and is no loss, and once there is room again the
  /// next is stored.
  @Test func aDiskThatTakesNoMoreIsNoLossAndTheNextWriteIsStored() async throws {
    try await withFolder { folder in
      _ = await #expect(processExitsWith: .success) { [folder = folder as URL] in
        let path = folder.appending(path: "vigil.db").path
        try await Store.make(at: path)
        let store = try await Store(path: path)
        // no file of this process may be longer, as on a full disk
        signal(SIGXFSZ, SIG_IGN)
        func mayBe(_ bytes: rlim_t) throws {
          var limit = rlimit(rlim_cur: bytes, rlim_max: rlim_t.max)
          try #require(unsafe setrlimit(__rlimit_resource_t(RLIMIT_FSIZE.rawValue), &limit) == 0)
        }
        try mayBe(4096)
        await #expect(throws: SQLiteError.self) {
          try await store.write { tx in _ = try tx.insertProject(slug: "full") }
        }
        #expect(store.lost == nil)
        try mayBe(rlim_t.max)
        _ = try await store.write { tx in _ = try tx.insertProject(slug: "after") }
        let stored = try await store.read { tx in try tx.projects() }
        #expect(stored.map(\.slug) == ["after"])
        try await store.close()
      }
    }
  }
#endif

/// A look at the files that the system refuses finds no loss: the close says that it did not close, and why, and leaves the database
/// open, as a second one right after it would meet the same.
@Test func aCloseWhoseLookIsRefusedSaysSoAndIsNoLoss() async throws {
  try await withStore(losesItsFiles: true) { store, path in
    var closes = 0
    let refused = try await refusingTheLookForLostFiles(on: store.database) {
      await #expect(throws: StoreError.self) {
        try await store.close {
          closes += 1
          return await store.database.close()
        }
      }
    }
    guard case .notClosed(path, _)? = refused else {
      Issue.record(
        "store.close() gave \(String(describing: refused)), wanted StoreError.notClosed of \(path)")
      return
    }
    #expect(closes == 1)
    #expect(store.lost == nil)
    let projects = try await store.read { tx in try tx.projects() }
    #expect(projects == [])
  }
}

/// SQLite follows no link there, so the open is refused: its words name the link and what to do, what it leads to stays as it is, and
/// it is no loss.
@Test(arguments: ["-wal", "-shm", "-journal"])
func anOpenBesideALinkInTheLogsPlaceSaysWhatToDo(_ name: String) async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let target = folder.appending(path: "elsewhere")
    try Data("another's".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(
      atPath: path + name, withDestinationPath: target.path)
    let error = await #expect(throws: StoreError.self) { _ = try await Store(path: path) }
    guard case .cannotOpen(path, let why, let nextOpen)? = error else {
      Issue.record(
        "Store(path:) beside a link at \(name) gave \(String(describing: error)), wanted StoreError.cannotOpen of \(path)"
      )
      return
    }
    #expect(nextOpen == .isNotKnown)
    #expect(why.contains(path + name), "\(why)")
    #expect(why.contains("link"), "\(why)")
    #expect(try Data(contentsOf: target) == Data("another's".utf8))
  }
}

/// systemd kills vigil past the unit's `TimeoutStopSec`. A third of it is for the bodies under way (`bodyStretch`), and the reads
/// under way end in that time. What the last body brought is then stored, behind a page of the sweep: that write can wait
/// `busyTimeout` for a lock of another program, and SQLite's own tries for the log's index last some ten seconds more. The close
/// waits for no lock.
@Test func theUnitsStopTimeHoldsTheWaitsOfTheLastWrite() async throws {
  let unit = try String(
    contentsOf: URL(filePath: #filePath).deletingLastPathComponent()
      .appending(path: "../../../deploy/vigil.service"), encoding: .utf8)
  let waits = try #require(unit.firstMatch(of: /\nTimeoutStopSec=([0-9]+)s\n/)?.1)
  let stop = Duration.seconds(try #require(Int64(waits)))
  try await withStore { store, _ in
    let aPageOfTheSweep = Duration.seconds(1)
    let triesForTheLogsIndex = Duration.seconds(10)
    let lastWrite = aPageOfTheSweep + store.database.busyTimeout + triesForTheLogsIndex
    #expect(stop - stop / 3 >= lastWrite)
  }
}
