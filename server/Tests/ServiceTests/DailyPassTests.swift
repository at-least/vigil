import Blobs
import Domain
import Findings
import Foundation
import Testing
import Verify
import VigilHarness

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
  try await service.dailyPass(
    now: time,
    did: { deed in
      if case .opened(let project, let finding, let subject) = deed {
        subjects.append((project, finding, subject))
      }
    }, wentOn: {})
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
      let first = try tx.ensureRelease(service: app, version: "1", build: "", at: now)
      let second = try tx.ensureRelease(service: app, version: "2", build: "", at: now)
      let api = try tx.ensureRelease(service: server, version: "a", build: "", at: now)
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
        let group = try #require(
          try tx.group(
            service: service, fingerprint: title, title: title, outcome: outcome, release: release,
            at: now))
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
      let release = try tx.ensureRelease(service: ios, version: "1", build: "", at: now)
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
/// others are still to come, and after each page the caller hears that the pass goes on. The batch comes by a connection of
/// another process, which waits for no writer: one that is held refuses it at once.
@Test func aBatchIsStoredBetweenTwoPagesOfTheSweep() async throws {
  try await withService { service, app, _ in
    try await store(service, batches: 10 * rowsAPage, of: app, from: now.adding(-40 * day))
    // the project whose findings it opened, then the pages
    let stepOfTheFirstPage = 2
    let lastStep = 11
    var steps = 0
    let database = service.blobs.root.appending(path: "vigil.db").path
    var arrival: Result<(end: ChildEnd, text: String), any Error>?
    var sweep: Sweep?
    try await service.dailyPass(
      now: now,
      did: { deed in
        if case .swept(let done) = deed { sweep = done }
      },
      wentOn: {
        steps += 1
        guard steps == stepOfTheFirstPage else { return }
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
    #expect(steps == lastStep)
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
    try await service.dailyPass(
      now: now,
      did: { deed in
        if case .swept(let done) = deed { sweep = done }
      }, wentOn: {})
    #expect(sweep?.rows.runEnds == rowsAPage + 1)
    #expect(sweep?.pages == 2)
  }
}

/// A stop is heard between two pages: what was deleted is told, the bodies' folders stay for the pass that deletes the rest
/// of the rows, and that one leaves nothing of either.
@Test func aSweepThatAStopEndsIsEndedByTheNextPass() async throws {
  try await withService { service, app, _ in
    let old = now.adding(-40 * day)
    try await store(service, batches: 3 * rowsAPage, of: app, from: old)
    let bodies = service.blobs.root.appending(path: "reports/1/2020")
    try FileManager.default.createDirectory(
      at: bodies.appending(path: "01/01"), withIntermediateDirectories: true)
    func pass(stoppedAfterItsFirstPage isStopped: Bool) async -> (sweep: Sweep?, isStopped: Bool) {
      await Task {
        var sweep: Sweep?
        var steps = 0
        do {
          try await service.dailyPass(
            now: now,
            did: { deed in
              if case .swept(let done) = deed { sweep = done }
            },
            wentOn: {
              steps += 1
              // the first step is the project's
              guard isStopped && steps == 2 else { return }
              unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
            })
        } catch {
          return (sweep, error is CancellationError)
        }
        return (sweep, false)
      }.value
    }
    let stopped = await pass(stoppedAfterItsFirstPage: true)
    #expect(stopped.isStopped)
    #expect(stopped.sweep?.pages == 1)
    #expect(stopped.sweep?.rows.batches == rowsAPage)
    #expect(try await batches(service).count == 2 * rowsAPage)
    #expect(FileManager.default.fileExists(atPath: bodies.path))
    let next = await pass(stoppedAfterItsFirstPage: false)
    #expect(!next.isStopped)
    #expect(next.sweep?.pages == 2)
    #expect(next.sweep?.days == 1)
    #expect(try await batches(service).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: bodies.path))
  }
}

/// The daily pass takes the groups by the same `keptDays` as their reports and counts, whether a release that stays met them.
@Test func theDailyPassTakesAGroupThatNobodyMetInTheKeptDays() async throws {
  try await withService { service, app, _ in
    try await service.store.write { tx in
      let old = now.adding(-Int64(keptDays + 1) * day)
      let release = try tx.register(service: app, version: "1", build: "1", commits: [], at: old)
      for (title, time) in [
        ("of the day before the kept ones", old),
        ("of the first kept day", now.adding(-Int64(keptDays) * day)),
        ("of a minute ago", now.adding(-60_000_000)),
      ] {
        let group = try #require(
          try tx.group(
            service: app, fingerprint: title, title: title, outcome: .crash, release: release,
            at: time))
        _ = try tx.countErrors(
          1, in: group, release: release, instance: "i", launch: nil, at: time)
      }
    }
    try await service.dailyPass(now: now, did: { _ in }, wentOn: {})
    let titles = try await service.store.storedRows("groups", ["title"])
    #expect(titles == [["TEXT of the first kept day"], ["TEXT of a minute ago"]])
  }
}
