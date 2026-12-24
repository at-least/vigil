import AgentAnswers
import Domain
import Testing

@testable import Findings
@testable import Service
@testable import Store

private let day: Int64 = 86_400_000_000
private let now = Timestamp(rawValue: 20_000 * day + 1)
private let shop = ProjectID(rawValue: 1)

/// Whoever has the app can fill a release's ids: a file that a true crash of it lacked is then in no gap, and is missing
/// all the same.
@Test func aFileThatAFullReleaseHasNoRoomForIsMissingStill() async throws {
  try await withService { service, _, _ in
    let framework = DebugID(kind: .elf, id: "c0ffee")
    try await service.store.write { tx in
      let app = try tx.ensureService(project: shop, name: "android").id
      _ = try tx.insertBatch(project: shop, service: app, batchID: "b", at: now)
      let release = try tx.ensureRelease(service: app, version: "1", build: "1", at: now)
      let leftOut = try tx.addDebugIDs(
        (0...maxDebugIDsPerRelease).map {
          NamedDebugID(
            DebugID(kind: .elf, id: String(1_000_000 + $0, radix: 16)), binary: "libmadeup.so")
        }, to: release)
      #expect(leftOut == 1)
      _ = try tx.countUnsymbolicated(
        WaitingReport(
          id: ReportID(rawValue: 1), projectID: shop, serviceID: app, releaseID: release,
          instance: "i", receivedAt: now, kind: .androidExit, blobKey: "r", counts: true,
          launch: ReportLaunch(
            osVersion: "16", deviceModel: "Pixel 10", appBinaries: [], sampledAt: nil),
          attempts: 0, unendedReadings: 0),
        missing: [NamedDebugID(framework, binary: "libshop.so")], enough: 9)
    }
    let lines = try await service.status(slug: nil, now: now).lines
    let awaited = lines.compactMap {
      if case .unsymbolicated(_, let week) = $0 { week.awaited } else { nil }
    }
    #expect(awaited == [1])
    let full = lines.compactMap {
      if case .tooManyDebugIDs(_, let releases) = $0 { releases } else { nil }
    }
    #expect(full == [[ReleaseName(version: "1", build: "1")]])
    let setup = try await service.brief("setup-shop", now: now)
    let shown = setup.split(separator: "\n").count { $0.hasPrefix("- No symbol file: ") }
    #expect(
      setup.contains("\n- and \(maxDebugIDsPerRelease - shown) more, each shown here once "),
      "\(setup)")
    #expect(
      setup.contains(
        "\nEach release below holds 1000 debug ids, the most that vigil keeps of one: any other id that a call named of "
          + "it was left out, "), "\(setup)")
  }
}
