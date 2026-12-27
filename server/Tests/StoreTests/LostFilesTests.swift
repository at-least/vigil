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
        Issue.record("\(String(describing: error))")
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
        Issue.record("\(String(describing: error))")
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

/// A failure of SQLite's that a file gives which was written over or cut is the loss, met by a write or by a read.
@Test(arguments: [11, 26, 522, 267] as [Int32], [true, false])
func aFailureAsOfADamagedFileIsTheLossAndEndsAllUse(_ code: Int32, _ isAWrites: Bool) async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let told = Mutex<[DatabaseLost]>([])
    let store = try await Store(path: path, whenLost: { found in told.withLock { $0 += [found] } })
    let failure = try errorOfACall(.statement("SELECT 1"), extendedCode: code, onDatabaseAt: path)
    let lost = await #expect(throws: DatabaseLost.self) {
      if isAWrites {
        try await store.write { _ in throw failure }
      } else {
        try await store.read { _ in throw failure }
      }
    }
    #expect(lost?.files == [])
    #expect(lost?.error?.hasSuffix(" (\(code))") == true, "\(String(describing: lost))")
    let known = try #require(lost)
    await #expect(throws: known) { _ = try await store.read { tx in try tx.projects() } }
    await #expect(throws: known) { try await store.write { _ in } }
    await #expect(throws: known) { try await store.lookForItsFiles() }
    await #expect(throws: known) { try await store.close() }
    let found = told.withLock { $0 }
    #expect(found == [known])
    await store.closeGivingUpLostFiles()
  }
}

/// A full disk (13), a lock that another holds past the time that a call waits (5, 261), a disk that fails (10, 778), a want of
/// memory (7), a file system that is read-only (8): it fails, and the next is served.
@Test(arguments: [13, 5, 261, 10, 778, 7, 8] as [Int32], [true, false])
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

/// A look at the files that the system refuses finds no loss: the close says that it did not close, and why.
@Test func aCloseWhoseLookIsRefusedSaysSoAndIsNoLoss() async throws {
  try await withStore(losesItsFiles: true) { store, path in
    let refused = try await refusingTheLookForLostFiles(on: store.database) {
      await #expect(throws: StoreError.self) { try await store.close() }
    }
    guard case .notClosed(path, _)? = refused else {
      Issue.record("\(String(describing: refused))")
      return
    }
    #expect(store.lost == nil)
  }
}
