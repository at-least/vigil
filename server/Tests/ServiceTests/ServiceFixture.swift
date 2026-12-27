import Blobs
import Domain
import Foundation
import Ingest
import VigilHarness

@testable import Service
@testable import Store

/// Runs `body` with the project `shop`, its app `ios` and its server `shop-api`, over a database of the test's own, closed and
/// then deleted with its folder when `body` returns or throws. A `body` that loses a file of the database says so, as a
/// close is refused then.
func withService<T>(
  losesItsFiles: Bool = false,
  _ body: (Service, _ app: ServiceID, _ server: ServiceID) async throws -> T
) async throws -> T {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let service = Service(store: try await Store(path: path), blobs: Blobs(root: folder))
    do {
      let (app, server) = try await service.store.write { tx in
        let shop = try tx.insertProject(slug: "shop")
        guard let shop else { throw NotStored(what: "the project shop") }
        return (
          try tx.ensureService(project: shop, name: "ios").id,
          try tx.ensureService(project: shop, name: "shop-api").id
        )
      }
      let result = try await body(service, app, server)
      if losesItsFiles {
        await service.store.closeGivingUpLostFiles()
      } else {
        try await service.close()
      }
      return result
    } catch {
      await service.store.closeGivingUpLostFiles()
      throw error
    }
  }
}

/// What a test stores first was not stored.
struct NotStored: Error { var what: String }

extension Service {
  /// Stores a batch, which was not stored before.
  func store(_ batch: PlannedBatch, of project: ProjectID, at now: Timestamp) async throws
    -> StoredBatch
  {
    let outcome = try await ingest(batch, project: project, now: now)
    guard case .stored(let stored) = outcome else {
      throw NotStored(what: "the batch \(batch.batchID): \(outcome)")
    }
    return stored
  }

  /// Has the worker read all that waits, and answers how many reports those were.
  @discardableResult
  func readAll(now: Timestamp) async throws -> Int {
    var count = 0
    while try await symbolicateNext(now: now) != nil { count += 1 }
    return count
  }

  /// How many reports' files stand on the disk, those that no row names too.
  func bodies() throws -> Int {
    try FileManager.default.subpathsOfDirectory(atPath: blobs.root.path)
      .count { $0.hasPrefix("reports/") && $0.split(separator: "/").count > 6 }
  }
}

extension Store {
  /// How many rows a table has.
  func countedRows(of table: String) async throws -> Int {
    let columns = try await columns().filter { $0.table == table }.map(\.name)
    guard let first = columns.first else { throw NotStored(what: "a table \(table)") }
    return try await storedRows(table, [first], by: first).count
  }
}
