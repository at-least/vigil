import AgentAnswers
import Blobs
import Domain
import Foundation
import Testing
import VigilWire

@testable import Ingest
@testable import Service
@testable import Store

private let day: Int64 = 86_400_000_000
private let now = Timestamp(rawValue: 20_000 * day + 1)
private let shop = ProjectID(rawValue: 1)
/// A batch of `version` with an exit record of each of `died`.
private func batch(_ version: String, died: [String] = []) throws -> PlannedBatch {
  try appBatch(
    died.enumerated().map { pid, release in exit(pid, of: release, at: date(now)) },
    version: version, at: now)
}

/// A copy of the app names releases without end: past the day's most a call whose own release is new is refused, to be sent
/// again, and leaves nothing. One held is taken, and so is one that is registered, that day and whatever the calls named
/// before; and as an SDK sends its batches in order and waits behind one refused, a report of a taken batch that names a new
/// release is left out alone, with its file.
@Test func aDaysCallsMakeAMostOfReleasesThatNobodyRegistered() async throws {
  try await withService { service, _, _ in
    for version in 0..<maxNewReleasesPerDay {
      _ = try await service.store(try batch("\(version)"), of: shop, at: now)
    }
    func refusal(_ body: () async throws -> Void) async -> String {
      do {
        try await body()
        return "taken"
      } catch IngestFailure.tooManyNewReleases {
        return "refused"
      } catch {
        return "\(error)"
      }
    }
    func send(_ version: String, died: [String] = [], at time: Timestamp = now) async -> String {
      await refusal {
        _ = try await service.ingest(
          try batch(version, died: died), project: shop, now: time)
      }
    }
    func full(at time: Timestamp) async throws -> [Int64] {
      try await service.status(slug: nil, now: time).lines.compactMap {
        if case .tooManyNewReleases(_, let day) = $0 { day } else { nil }
      }
    }
    #expect(try await full(at: now) == [20_000])
    #expect(await send("new", died: ["7"]) == "refused")
    let taken = try await service.store.storedRows("batches", ["batch_id"]).count
    #expect(taken == maxNewReleasesPerDay, "the refused one's id is not kept")
    func bodies() throws -> [String] {
      try FileManager.default.subpathsOfDirectory(atPath: service.blobs.root.path)
        .filter { $0.hasPrefix("reports/") && $0.split(separator: "/").count > 6 }
    }
    #expect(try bodies() == [], "a refused batch leaves no body")
    let stored = try await service.store(
      try batch("7", died: ["older", "8"]), of: shop, at: now)
    #expect(stored.reports == 1)
    #expect(stored.newReleasesLeftOut == 1)
    let named = try await service.store.storedRows("reports", ["blob_key"])
    let kept = try bodies().map { ["TEXT \($0)"] }
    #expect(named == kept, "no body of the report left out")
    #expect(try await full(at: now.adding(day)) == [20_000])
    #expect(try await full(at: now.adding(2 * day)) == [])
    // CI's own takes no place of the day's
    try await service.store.write { tx in
      let id = try tx.ensureService(project: shop, name: "android").id
      _ = try tx.register(service: id, version: "new", build: "1", commits: [], at: now)
    }
    #expect(await send("new", died: ["older"]) == "taken", "a registered one's batch")
    #expect(await send("newer") == "refused")
    #expect(await send("newer", at: now.adding(day)) == "taken")
  }
}
