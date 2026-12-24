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

/// A batch of `version` with an exit record of each of `died`, and a line sent as the context of the first.
private func batch(_ version: String, died: [String]) throws -> IngestPlan {
  try plan(
    API.SendRecords.Input(
      batchID: UUID().uuidString,
      launch: API.Launch(
        installID: install, version: version, build: "1", environment: .production,
        osVersion: "16", deviceModel: "Pixel 10", platform: .android(API.AndroidBuild()),
        sampled: false, rate: 1, threshold: .error),
      launchStart: false,
      records: died.enumerated().map { place, version in
        .androidExit(
          API.AndroidExit(
            releaseVersion: version, releaseBuild: "1", reason: 4, status: 0, importance: 100,
            pssKB: 0, rssKB: 0, at: Date(timeIntervalSince1970: 1_728_000_000), processName: "p",
            pid: place))
      } + [
        .line(
          API.LogLine(
            at: Date(timeIntervalSince1970: 1_728_000_000), severity: .error, message: "m",
            attributes: [], traceID: nil, spanID: nil, contextOf: 0))
      ]))
}

/// A copy of the app names releases without end: past the day's most a call whose own release is new is refused, to be sent
/// again, and leaves nothing. One held is taken, and so is one that is registered, that day and whatever the calls named
/// before; and as an SDK sends its batches in order and waits behind one refused, a report of a taken batch that names a new
/// release is left out alone, with its context and its body.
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
    func send(_ version: String, died: [String]) async -> String {
      await refusal {
        _ = try await service.ingest(try batch(version, died: died), project: shop, now: now)
      }
    }
    func full(at time: Timestamp) async throws -> [Int64] {
      try await service.status(slug: nil, now: time).lines.compactMap {
        if case .tooManyNewReleases(_, let day) = $0 { day } else { nil }
      }
    }
    #expect(try await full(at: now) == [20_000], "of an app that never stored a batch too")
    #expect(await settings("new") == "refused")
    #expect(await send("new", died: ["7"]) == "refused")
    let none = try await service.store.storedRows("batches", ["batch_id"])
    #expect(none == [])
    func bodies() throws -> [String] {
      try FileManager.default.subpathsOfDirectory(atPath: service.blobs.root.path)
        .filter { $0.hasPrefix("reports/") && $0.split(separator: "/").count > 6 }
    }
    #expect(try bodies() == [], "a refused batch leaves no body")
    let taken = try await service.ingest(
      try batch("7", died: ["older", "8"]), project: shop, now: now)
    guard case .stored(let stored) = taken.0 else {
      Issue.record("\(taken.0)")
      return
    }
    #expect(stored.reports == 1)
    #expect(stored.lines == 0)
    #expect(stored.newReleasesLeftOut == 2, "the report and the line sent as its context")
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
    #expect(await settings("new") == "taken")
    #expect(await send("new", died: ["older"]) == "taken", "a registered one's batch")
    #expect(await settings("newer") == "refused")
    #expect(await settings("newer", at: now.adding(day)) == "taken")
  }
}
