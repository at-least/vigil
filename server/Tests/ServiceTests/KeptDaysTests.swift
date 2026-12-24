import Domain
import Findings
import Keep
import Testing

@testable import Service
@testable import Store

private let day: Int64 = 86_400_000_000
private let now = Timestamp(rawValue: 20_000 * day + day / 2)
private let shop = ProjectID(rawValue: 1)

/// A finding outlives the calls of its release, and its brief asks for that release by name: what a release step left out is
/// said however long no call has named it.
@Test func aBriefSaysTheGapOfAReleaseThatNoCallNamedInTheKeptDays() async throws {
  try await withService { service, _, server in
    let old = now.adding(-31 * day)
    try await service.store.write { tx in
      let release = try tx.ensureRelease(service: server, version: "4b5887e", build: "", at: old)
      _ = try tx.makeDeploy(of: release, at: old)
      let group = try #require(
        try tx.group(
          service: server, fingerprint: "f", title: "t", outcome: .loggedError, release: release,
          at: old))
      _ = try tx.countErrors(1, in: group, release: release, instance: "i", launch: nil, at: old)
      _ = try tx.openUntracked(
        project: shop,
        Untracked(
          subject: .group(group, installs: GroupInstalls(installs: 1, isAtLeast: false)),
          events: 1, exposure: .whole(1), from: old, to: old), by: "vigil", at: old)
    }
    let brief = try await service.brief("1", now: now)
    #expect(!brief.contains("No gap in the release step."), "\(brief)")
    #expect(brief.contains("4b5887e"), "\(brief)")
  }
}

/// The groups of a crash rate's release go like any other that no finding names, and its brief says that they may be missing
/// once its deploy is older than the days kept.
@Test func theBriefOfACrashRateSaysThatItsGroupsMayHaveGone() async throws {
  try await withService { service, app, _ in
    try await service.store.write { tx in
      let release = try tx.register(service: app, version: "1", build: "1", commits: [], at: now)
      let deploy = try tx.makeDeploy(of: release, at: now)
      let group = try #require(
        try tx.group(
          service: app, fingerprint: "f", title: "cart is gone", outcome: .crash, release: release,
          at: now))
      _ = try tx.countErrors(1, in: group, release: release, instance: "i", launch: nil, at: now)
      _ = try tx.openFinding(
        project: shop,
        regression: .crashRate(
          service: app,
          risen: Risen(
            before: Sampled(records: 3), after: Sampled(records: 20),
            expected: Expected(count: 4.4), unsmoothed: Expected(count: 3.3),
            over: Sampled(records: 110))),
        deploy: deploy, look: nothingSeen, by: "vigil", at: now)
    }
    let goes =
      "A group that no finding names goes \(keptDays) days after its last event, so one that crashed this release may be "
      + "missing here.\n"
    let before = try await service.brief("1", now: now)
    #expect(before.contains("\"cart is gone\"\n```\n\n## Samples\n"), "\(before)")
    let later = now.adding(Int64(keptDays + 1) * day)
    try await service.store.write { tx in
      let bound = later.adding(-Int64(keptDays) * day)
      while try tx.sweepPage(eventsBefore: bound, aggregatesBefore: bound, rows: rowsAPage) != nil {
      }
    }
    let after = try await service.brief("1", now: later)
    #expect(after.contains("\n## Crashes by group\n\nNone is kept.\n\n" + goes), "\(after)")
  }
}
