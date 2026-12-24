import AgentAnswers
import Blobs
import Domain
import Foundation
import Testing
import VigilWire

@testable import Findings
@testable import Ingest
@testable import Service
@testable import Store

private let day: Int64 = 86_400_000_000
private let now = Timestamp(rawValue: 20_000 * day + 1)
private let shop = ProjectID(rawValue: 1)
private let install = "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f"

private func call(_ version: String) -> SettingsPlan {
  SettingsPlan(
    instance: install, service: .android, release: ReleaseName(version: version, build: "1"),
    counts: true)
}

/// A batch of `version` with an exit record of `died`.
private func batch(_ version: String, died: String) throws -> IngestPlan {
  try plan(
    API.SendRecords.Input(
      batchID: UUID().uuidString,
      launch: API.Launch(
        installID: install, version: version, build: "1", environment: .production,
        osVersion: "16", deviceModel: "Pixel 10", platform: .android(API.AndroidBuild()),
        sampled: false, rate: 1, threshold: .error),
      launchStart: false,
      records: [
        .androidExit(
          API.AndroidExit(
            releaseVersion: died, releaseBuild: "1", reason: 4, status: 0, importance: 100,
            pssKB: 0, rssKB: 0, at: Date(timeIntervalSince1970: 1_728_000_000), processName: "p",
            pid: 1))
      ]))
}

/// A copy of the app names releases without end: past the day's most a call that names a new one is refused, to be sent again,
/// and leaves nothing. One held is taken, and so is one that is registered, that day and whatever the calls named before.
@Test func aDaysCallsMakeAMostOfReleasesThatNobodyRegistered() async throws {
  try await withService { service, _, _ in
    for version in 0..<maxNewReleasesPerDay {
      _ = try await service.recordInstall(
        answeringSettingsFor: call("\(version)"), project: shop, now: now)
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
    func settings(_ version: String, at time: Timestamp = now) async -> String {
      await refusal {
        _ = try await service.recordInstall(
          answeringSettingsFor: call(version), project: shop, now: time)
      }
    }
    func send(_ version: String, died: String) async -> String {
      await refusal {
        _ = try await service.ingest(try batch(version, died: died), project: shop, now: now)
      }
    }
    #expect(await settings("new") == "refused")
    #expect(await send("new", died: "7") == "refused")
    #expect(await send("7", died: "older") == "refused")
    let none = try await service.store.storedRows("batches", ["batch_id"])
    #expect(none == [])
    let bodies = try FileManager.default.subpathsOfDirectory(atPath: service.blobs.root.path)
      .filter { $0.hasPrefix("reports/") && $0.split(separator: "/").count > 6 }
    #expect(bodies == [], "a refused batch leaves no body")
    #expect(await send("7", died: "8") == "taken")

    func full(at time: Timestamp) async throws -> [Int64] {
      try await service.status(slug: nil, now: time).lines.compactMap {
        if case .tooManyNewReleases(_, let day) = $0 { day } else { nil }
      }
    }
    #expect(try await full(at: now) == [20_000])
    #expect(try await full(at: now.adding(day)) == [20_000])
    #expect(try await full(at: now.adding(2 * day)) == [])
    // CI's own takes no place of the day's
    try await service.store.write { tx in
      let id = try tx.ensureService(project: shop, name: "android").id
      _ = try tx.register(service: id, version: "new", build: "1", commits: [], at: now)
    }
    #expect(await settings("new") == "taken")
    #expect(await settings("newer") == "refused")
    #expect(await settings("newer", at: now.adding(day)) == "taken")
  }
}
