import Blobs
import Domain
import Foundation
import Testing
import VigilHarness

@testable import Ingest
@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)

/// A batch of as many crashes as `places`, each at a place of its own.
private func batch(_ id: String = UUID().uuidString, crashes places: Range<Int>) throws
  -> PlannedBatch
{
  try appBatch(places.map { exit($0, method: "place\($0)") }, id: id)
}

/// Every file under `reports/` with what a write, a rename or a flush of new bytes changes of it.
private func bodies(under root: URL) throws -> [String: [String]] {
  let paths = try FileManager.default.subpathsOfDirectory(atPath: root.path)
  var found: [String: [String]] = [:]
  for path in paths where path.hasPrefix("reports/") {
    let held = try FileManager.default.attributesOfItem(atPath: root.appending(path: path).path)
    guard held[.type] as? FileAttributeType == .typeRegular else { continue }
    found[path] = [FileAttributeKey.systemFileNumber, .size, .modificationDate].map {
      String(describing: held[$0])
    }
  }
  return found
}

/// `service`'s, whose writes wait while the file it answers is there.
func heldBeside(_ service: Service) async throws -> (Service, lever: URL) {
  let root = service.blobs.root
  let lever = root.appending(path: "database-fails")
  try Data("held 0".utf8).write(to: lever)
  return (
    Service(
      store: try await Store(
        path: root.appending(path: "vigil.db").path, failingWhileFileAt: lever.path),
      blobs: service.blobs), lever
  )
}

/// While one batch has the writer every other batch, `/health`, the verbs and the passes wait, so it flushes no file
/// there: before the writer is asked for, each body stands whole under its key, and the write leaves every one as it was.
@Test func theBodiesOfABatchAreOnTheDiskBeforeTheWriterIsAskedFor() async throws {
  try await withService { service, _, _ in
    let (serve, lever) = try await heldBeside(service)
    let plan = try batch(crashes: 0..<maxReportsPerBatch)
    let sent = Task { try await serve.ingest(plan, project: shop, now: now) }
    let areThere = try await becomesTrue {
      try bodies(under: service.blobs.root).count == maxReportsPerBatch
    }
    #expect(areThere)
    let before = try bodies(under: service.blobs.root)
    let rows = try await service.store.storedRows("reports", ["blob_key"])
    #expect(rows == [], "what a kill leaves here is files that no row names")
    try FileManager.default.removeItem(at: lever)
    let ended = await sent.result
    try await serve.close()
    _ = try ended.get()
    #expect(try bodies(under: service.blobs.root) == before)
    let named = try await service.store.storedRows("reports", ["blob_key"])
      .map { String($0[0].dropFirst("TEXT ".count)) }.sorted()
    #expect(named == before.keys.sorted())
  }
}

/// A kill between the bodies and the commit leaves files, whole or cut short, that no row names: the batch sent again is
/// stored whole beside them, and the sweep of their day takes them.
@Test func theBodiesThatAKillLeftGoWithTheirDay() async throws {
  try await withService { service, _, _ in
    let (serve, lever) = try await heldBeside(service)
    let plan = try batch(crashes: 0..<3)
    let sent = Task { try await serve.ingest(plan, project: shop, now: now) }
    let root = service.blobs.root
    let areThere = try await becomesTrue { try bodies(under: root).count == 3 }
    #expect(areThere)
    // what the kill leaves is the files as they are now, one of them cut short, and a database without the batch
    let folder = root.appending(path: "killed")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
      at: root.appending(path: "reports"), to: folder.appending(path: "reports"))
    try FileManager.default.removeItem(at: lever)
    let ended = await sent.result
    try await serve.close()
    _ = try ended.get()
    let left = try bodies(under: folder).keys.sorted()
    #expect(left.count == 3)
    try Data("{".utf8).write(to: folder.appending(path: try #require(left.first)))
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let restarted = Service(store: try await Store(path: path), blobs: Blobs(root: folder))
    _ = try await restarted.store.write { tx in try tx.insertProject(slug: "shop") }
    let stored = try await restarted.store(plan, of: shop, at: now)
    let named = try await restarted.store.storedRows("reports", ["blob_key"])
      .map { String($0[0].dropFirst("TEXT ".count)) }
    try await restarted.close()
    #expect(stored.reports == 3)
    #expect(try bodies(under: folder).keys.sorted() == (left + named).sorted())
    for key in named {
      let crash = try #require(
        String(data: try restarted.blobs.read(BlobKey(rawValue: key)), encoding: .utf8))
      #expect(crash.contains("app.shop.Cart.place"))
    }
    try restarted.blobs.deleteDays(before: now.day + 1, askingBeforeEach: {}, deleted: {})
    #expect(try bodies(under: folder).isEmpty)
  }
}

/// Bodies that no row came to name are deleted at once: those of a batch that is refused, of one stored before, and of a
/// report stored before by another batch.
@Test func aBodyThatNoRowNamesIsDeleted() async throws {
  try await withService { service, _, _ in
    let id = "0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b"
    _ = try await service.ingest(try batch(id, crashes: 0..<2), project: shop, now: now)
    let first = try bodies(under: service.blobs.root)
    #expect(first.count == 2)
    let again = try await service.ingest(
      try batch(id, crashes: 0..<2), project: shop, now: now)
    #expect(again == .alreadyStored)
    // another batch whose reports have the keys of the first's
    let stored = try await service.store(try batch(crashes: 0..<3), of: shop, at: now)
    #expect(stored.reports == 1)
    #expect(stored.duplicateReports == 2)
    let second = try bodies(under: service.blobs.root)
    #expect(second.count == 3)
    await #expect(throws: IngestFailure.self) {
      _ = try await service.ingest(
        try batch(crashes: 0..<2), project: ProjectID(rawValue: 99), now: now)
    }
    #expect(try bodies(under: service.blobs.root) == second)
  }
}
