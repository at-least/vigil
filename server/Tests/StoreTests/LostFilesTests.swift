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
  await other.close()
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

/// A write that waits for the writer as the loss is found has its turn once the copy may have been made, which would lack it: it
/// is refused before its body runs.
@Test func aWriteThatWaitedAsTheDatabaseWasFoundLostIsRefusedUnbegun() async throws {
  try await withStore { store, path in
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
    let told = Mutex(0)
    let store = try await Store(path: path, whenLost: { told.withLock { $0 += 1 } })
    let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)
    await #expect(throws: lost) {
      try await store.write { tx in
        _ = try tx.insertProject(slug: "during")
        try FileManager.default.moveItem(atPath: path, toPath: path + ".away")
      }
    }
    await #expect(throws: lost) {
      try await store.write { tx in _ = try tx.insertProject(slug: "after") }
    }
    let timesTold = told.withLock { $0 }
    #expect(timesTold == 1)
    let stored = try await store.read { tx in try tx.projects() }
    #expect(stored == [])
    await store.close()
  }
}
