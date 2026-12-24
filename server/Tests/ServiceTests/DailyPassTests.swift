import Domain
import Findings
import Foundation
import Testing
import Verify

@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)
private let hour: Int64 = 3_600_000_000
private let day: Int64 = 24 * hour

/// Runs a daily pass at `time`, and answers what it opened, by project, each group by its title and each operation by its
/// name, with the events it holds.
private func opened(_ service: Service, at time: Timestamp) async throws -> [String] {
  var subjects: [(project: String, finding: FindingID, subject: Untracked.Subject)] = []
  try await service.dailyPass(now: time) { deed in
    if case .opened(let project, let finding, let subject) = deed {
      subjects.append((project, finding, subject))
    }
  }
  let found = subjects
  return try await service.store.read { tx in
    try found.map { one in
      guard case .untracked(let week)? = try tx.finding(one.finding)?.evidence else {
        return "finding \(one.finding.rawValue) is no untracked one"
      }
      let name =
        switch week.subject {
        case .group(let group, let installs):
          "\(try tx.groupTitle(group) ?? "-") of \(installs.installs) installs"
        case .operation(_, let name): name
        }
      return "\(one.project): \(name), \(week.events) over \(week.exposure.sampled.records)"
    }
  }
}

/// A week of every kind, over passes between which all that was opened is dismissed, which shows the whole order: crashes
/// and hangs first, then logged errors, then operations, each kind's most met first and of two met as often the older one,
/// three open at a time in a project.
@Test func theDailyPassOpensAMixedWeekThreeAtATimeByKindThenByEvents() async throws {
  try await withService { service, app, server in
    try await service.store.write { tx in
      let first = try tx.release(service: app, version: "1", build: "", debugIDs: [])
      let second = try tx.release(service: app, version: "2", build: "", debugIDs: [])
      let api = try tx.release(service: server, version: "a", build: "", debugIDs: [])
      let baseline = try tx.makeDeploy(of: first, at: now.adding(-8 * day))
      try tx.setVerification(
        .decided(verdict: .inconclusive(reason: .baseline), evidence: nothingSeen, found: .nothing),
        of: baseline)
      // this one watches
      _ = try tx.makeDeploy(of: second, at: now.adding(-hour))
      for _ in 1...5 {
        try tx.countUnit(service: app, release: first, at: now, weight: Estimated(weight: 1))
      }
      try tx.countUnit(service: server, release: api, at: now, weight: Estimated(weight: 1))
      func meet(
        _ title: String, _ outcome: Outcome, _ release: ReleaseID, of service: ServiceID,
        events: Int, installs: Int = 1, at time: Timestamp = now.adding(-day)
      ) throws -> GroupID {
        let group = try tx.group(
          service: service, fingerprint: title, title: title, outcome: outcome, release: release)
        for install in 0..<installs {
          _ = try tx.countErrors(
            install == 0 ? events - installs + 1 : 1, in: group, release: release,
            instance: "i\(install)", launch: nil, at: time)
        }
        return group
      }
      _ = try meet("logged often", .loggedError, api, of: server, events: 900)
      _ = try meet("crash of two", .crash, first, of: app, events: 2, installs: 2)
      _ = try meet("hang of nine", .hang, first, of: app, events: 9)
      _ = try meet("crash as often as the hang", .crash, first, of: app, events: 9)
      _ = try meet("logged once", .loggedError, first, of: app, events: 1)
      _ = try meet("crash of the watching deploy", .crash, second, of: app, events: 500, at: now)
      _ = try meet(
        "crash before the week", .crash, first, of: app, events: 700, at: now.adding(-8 * day))
      let named = try meet("crash with a finding", .crash, first, of: app, events: 800)
      let finding = try tx.openUntracked(
        project: shop,
        Untracked(
          subject: .group(named, installs: GroupInstalls(installs: 1, isAtLeast: false)),
          events: 800, exposure: .whole(5), from: now.adding(-day), to: now), by: vigil, at: now)
      try tx.move(
        finding, to: .dismissed(reason: "r", by: TokenName(rawValue: "a"), at: now), by: "a",
        at: now)
      func fail(_ name: String, _ release: ReleaseID, of service: ServiceID, times: Int) throws {
        let name = name == otherOperations ? name : try tx.operationName(name, service: service)
        for _ in 0..<times {
          try tx.countOperation(
            CountedOperation(
              name: name, durationMicroseconds: 1_000, failed: true, overBudget: false,
              weight: Estimated(weight: 1), origin: service), service: service, release: release,
            at: now)
        }
      }
      try fail("pay", first, of: app, times: 3)
      try fail("sign in", first, of: app, times: 40)
      try fail("browse", api, of: server, times: 3)
      try fail("judged", second, of: app, times: 60)
      // no verdict judges it, whatever the release
      try fail(otherOperations, second, of: app, times: 2)
      let other = try #require(try tx.insertProject(slug: "other"))
      let ios = try tx.ensureService(project: other, name: "ios").id
      let release = try tx.release(service: ios, version: "1", build: "", debugIDs: [])
      _ = try meet("another project's", .loggedError, release, of: ios, events: 1)
    }
    var passes: [[String]] = []
    for _ in 1...5 {
      passes.append(try await opened(service, at: now))
      // the places are taken, or there is none left
      let second = try await opened(service, at: now)
      #expect(second.isEmpty, "\(second)")
      try await service.store.write { tx in
        for (finding, _) in try tx.read.findings(all: false, after: nil, limit: 100) {
          try tx.move(
            finding.id, to: .dismissed(reason: "r", by: TokenName(rawValue: "a"), at: now), by: "a",
            at: now)
        }
      }
    }
    #expect(
      passes == [
        [
          "other: another project's of 1 installs, 1 over 0",
          "shop: hang of nine of 1 installs, 9 over 5",
          "shop: crash as often as the hang of 1 installs, 9 over 5",
          "shop: crash of two of 2 installs, 2 over 5",
        ],
        [
          "shop: logged often of 1 installs, 900 over 1",
          "shop: logged once of 1 installs, 1 over 5",
          "shop: sign in, 40 over 40",
        ],
        ["shop: pay, 3 over 3", "shop: browse, 3 over 3", "shop: (other), 2 over 2"],
        [], [],
      ])
  }
}
