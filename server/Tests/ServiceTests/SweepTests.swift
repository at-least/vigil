import Blobs
import Domain
import Foundation
import Testing
import VigilHarness

@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)
private let day: Int64 = 86_400_000_000

/// Stores `count` batches that arrived at `time`'s microseconds and the next ones.
private func store(_ service: Service, batches count: Int, of app: ServiceID, from time: Timestamp)
  async throws
{
  try await service.store.write { tx in
    for batch in 0..<count {
      _ = try tx.insertBatch(
        project: shop, service: app, batchID: "old \(batch)", at: time.adding(Int64(batch)))
    }
  }
}

private func batches(_ service: Service) async throws -> [String] {
  try await service.store.storedRows("batches", ["batch_id"]).map { $0[0] }
}

/// The one writer is free between two pages of a sweep, so a batch that comes after the first page is stored while the
/// others are still to come, and after each page the caller hears that the sweep goes on. The batch comes by a connection of
/// another process, which waits for no writer: one that is held refuses it at once.
@Test func aBatchIsStoredBetweenTwoPagesOfTheSweep() async throws {
  try await withService { service, app, _ in
    try await store(service, batches: 10 * rowsAPage, of: app, from: now.adding(-40 * day))
    var steps = 0
    let database = service.blobs.root.appending(path: "vigil.db").path
    var arrival: Result<(end: ChildEnd, text: String), any Error>?
    var sweep: Sweep?
    try await service.sweep(
      now: now,
      did: { sweep = $0 },
      wentOn: {
        steps += 1
        guard steps == 1 else { return }
        arrival = Result {
          try run(
            "/usr/bin/env",
            [
              "sqlite3", "-bail", database,
              "INSERT INTO batches (project_id, batch_id, received_at) VALUES (\(app.rawValue), 'new', \(now.rawValue))",
              "SELECT count(*) FROM batches",
            ], environment: ["PATH=/usr/bin:/bin"], in: service.blobs.root)
        }
      })
    let arrived = try #require(arrival, "the sweep had no step after its first page").get()
    #expect(
      arrived.end == .exited(0), "the sweep holds the writer between its pages: \(arrived.text)")
    #expect(arrived.text == "\(9 * rowsAPage + 1)\n", "all but the first page's, and the new one")
    #expect(sweep?.pages == 10)
    #expect(sweep?.rows.batches == 10 * rowsAPage)
    #expect(try await batches(service) == ["TEXT new"])
  }
}

/// The ends of runs that nothing is left of are told with the pages that they went in, as every row that goes is.
@Test func aSweepSaysHowManyEndsOfRunsItTook() async throws {
  try await withService { service, app, _ in
    try await service.store.write { tx in
      var ends = RunEnds(of: app, sender: .app, counts: true)
      // more names than one, as a name has a bounded number of ends
      for end in 0...rowsAPage {
        let name = try ends.name("operation \(end / 20)", kind: .app, in: tx)
        _ = try ends.end(
          of: name, part: "", outcome: .failed, word: "word \(end % 20)", in: tx)
      }
    }
    var sweep: Sweep?
    try await service.sweep(
      now: now,
      did: { sweep = $0 }, wentOn: {})
    #expect(sweep?.rows.runEnds == rowsAPage + 1)
    #expect(sweep?.pages == 2)
  }
}

/// A stop is heard between two pages: what was deleted is told, the bodies' folders stay for the sweep that deletes the rest
/// of the rows, and that one leaves nothing of either.
@Test func aSweepThatAStopEndsIsEndedByTheNext() async throws {
  try await withService { service, app, _ in
    let old = now.adding(-40 * day)
    try await store(service, batches: 3 * rowsAPage, of: app, from: old)
    let bodies = service.blobs.root.appending(path: "reports/1/2020")
    try FileManager.default.createDirectory(
      at: bodies.appending(path: "01/01"), withIntermediateDirectories: true)
    func swept(stoppedAfterItsFirstPage isStopped: Bool) async -> (sweep: Sweep?, isStopped: Bool) {
      await Task {
        var sweep: Sweep?
        var steps = 0
        do {
          try await service.sweep(
            now: now,
            did: { sweep = $0 },
            wentOn: {
              steps += 1
              guard isStopped && steps == 1 else { return }
              unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
            })
        } catch {
          return (sweep, error is CancellationError)
        }
        return (sweep, false)
      }.value
    }
    let stopped = await swept(stoppedAfterItsFirstPage: true)
    #expect(stopped.isStopped)
    #expect(stopped.sweep?.pages == 1)
    #expect(stopped.sweep?.rows.batches == rowsAPage)
    #expect(try await batches(service).count == 2 * rowsAPage)
    #expect(FileManager.default.fileExists(atPath: bodies.path))
    let next = await swept(stoppedAfterItsFirstPage: false)
    #expect(!next.isStopped)
    #expect(next.sweep?.pages == 2)
    #expect(next.sweep?.days == 1)
    #expect(try await batches(service).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: bodies.path))
  }
}
