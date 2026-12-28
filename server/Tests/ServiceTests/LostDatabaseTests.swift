import Blobs
import Dispatch
import Domain
import Foundation
import Ingest
import Synchronization
import Testing
import VigilHarness

@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)
private let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)

/// Moves the file of `serve`'s database away, and lets its writes go on, which waited for that.
private func lose(_ serve: Service, held lever: URL) throws {
  let path = serve.store.path
  try FileManager.default.moveItem(atPath: path, toPath: path + ".away")
  try FileManager.default.removeItem(at: lever)
}

/// A batch whose write finds the database lost has written its bodies before, and they stay, as no file goes after a loss.
@Test func aBatchThatFindsTheDatabaseLostLeavesTheBodiesItWrote() async throws {
  try await withService(losesItsFiles: true) { service, _, _ in
    let (serve, lever) = try await heldBeside(service)
    let sent = Task { try await serve.store(appBatch([exit(1)]), of: shop, at: now) }
    let isWritten = try await becomesTrue { try service.bodies() == 1 }
    #expect(isWritten)
    try lose(serve, held: lever)
    await #expect(throws: (any Error).self) { try await sent.value }
    #expect(serve.databaseLost == lost)
    #expect(try service.bodies() == 1)
    await serve.store.closeGivingUpLostFiles()
  }
}

/// The last backup may name the file that an upload was to replace, and no file goes after a loss, the upload's own neither.
@Test func anUploadThatFindsTheDatabaseLostLeavesEachSymbolFile() async throws {
  try await withService(losesItsFiles: true) { service, _, _ in
    try await store(mapping("0a", "# first"), in: service)
    let (serve, lever) = try await heldBeside(service)
    let upload = Task { try await store(mapping("0a", "# second"), in: serve) }
    let isWaiting = try await becomesTrue { serve.store.writesBegun.withLock { $0 } == 1 }
    #expect(isWaiting)
    let standing = try symbolFiles(service)
    #expect(standing.count == 2)
    try lose(serve, held: lever)
    await #expect(throws: lost) { try await upload.value }
    #expect(try symbolFiles(service) == standing)
    await serve.store.closeGivingUpLostFiles()
  }
}

/// Writes a body of each age in days, which is past its keeping.
private func writeBodies(ofDaysAgo ages: [Int], in service: Service) async throws {
  for age in ages {
    let key = BlobKey.dated(
      .reports, project: shop, at: now.adding(-Int64(age) * 86_400_000_000), name: "body")
    try await service.blobs.write(unnamed: [(key: key, bytes: Data())], by: .app)
  }
}

/// A loss may be found after the sweep's last page of rows and before its first body: that one stays too.
@Test func aSweepDeletesNoBodyOnceTheDatabaseWasFoundLost() async throws {
  try await withService(losesItsFiles: true) { service, _, _ in
    try await writeBodies(ofDaysAgo: [50, 51, 52], in: service)
    let path = service.store.path
    try FileManager.default.moveItem(atPath: path, toPath: path + ".away")
    await #expect(throws: lost) { try await service.lookForTheDatabasesFiles() }
    var days = 0
    #expect(throws: lost) {
      try service.deleteDaysOfBodies(before: startOfKeptDays(now: now).day) { days += 1 }
    }
    #expect(days == 0)
    #expect(try service.bodies() == 3)
  }
}

/// The rows of the last backup name the bodies that a sweep deletes after the rows at the path: once a loss is found, between two
/// days here, no other day goes.
@Test func aSweepDeletesNoDayOnceTheDatabaseWasFoundLost() async throws {
  try await withService(losesItsFiles: true) { service, _, _ in
    try await writeBodies(ofDaysAgo: [50, 51, 52], in: service)
    let path = service.store.path
    var swept: Sweep?
    await #expect(throws: lost) {
      try await service.sweep(
        now: now, did: { swept = $0 },
        wentOn: {
          guard FileManager.default.fileExists(atPath: path) else { return }
          // after the first day's folder: no page of rows was there to take
          try? FileManager.default.moveItem(atPath: path, toPath: path + ".away")
          let found = DispatchSemaphore(value: 0)
          Task.detached(executorPreference: OneThread.shared) {
            try? await service.lookForTheDatabasesFiles()
            found.signal()
          }
          found.wait()
        })
    }
    #expect(swept?.days == 1)
    #expect(try service.bodies() == 2)
  }
}

/// Runs what a test waits for on the thread that waits, which has a thread of the tasks' pool.
private final class OneThread: TaskExecutor {
  static let shared = OneThread()
  private let queue = DispatchQueue(label: "vigil.lost-database-tests")

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    queue.async { unsafe job.runSynchronously(on: self.asUnownedTaskExecutor()) }
  }
}
