import AgentAnswers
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

/// The watchdog is fed after a pass, so what many deploys due at once cost is spread over the ticks.
@Test func onePassLooksAtTheLongestDueDeploysAndTheNextPassAtTheRest() async throws {
  try await withService { service, _, _ in
    let deploys = looksPerPass + 2
    try await service.store.write { tx in
      _ = try tx.insertProject(slug: "shop")
      // the later a deploy was made here, the longer its look is due
      for index in 0..<deploys {
        let app = try tx.ensureService(project: shop, name: "app\(index)").id
        let release = try tx.ensureRelease(service: app, version: "1", build: "", at: now)
        _ = try tx.makeDeploy(of: release, at: now.adding(-Int64(index) * 60_000_000))
      }
    }
    var passes: [[Int64]] = []
    for _ in 1...3 {
      var looked: [Int64] = []
      try await service.verifyDue(now: now.adding(hour)) { outcome in
        guard case .looked(let one) = outcome else {
          Issue.record("verifyDue gave \(outcome), want .looked of each deploy that is due")
          return
        }
        looked.append(one.deploy.rawValue)
      }
      passes.append(looked)
    }
    let longestDueFirst = (1...Int64(deploys)).reversed()
    #expect(
      passes == [
        Array(longestDueFirst.prefix(looksPerPass)), Array(longestDueFirst.dropFirst(looksPerPass)),
        [],
      ])
  }
}

/// An app's key is in every copy of the app, so a stranger makes any number of groups new in a release: a look of them all
/// opens as many findings as a rule has room for, those with the most events, and what it writes, each log entry and the
/// verdict's list among it, stays small.
@Test func aLookOverThousandsOfNewErrorsOpensAFewAndWritesLittle() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let groups = 5_000
    let firstLook = now.adding(hour)
    func opened() async throws -> Service {
      Service(store: try await Store(path: path), blobs: Blobs(root: folder))
    }
    /// Looks at what is due at `time`, and answers with it the bytes it wrote: the log of the writes is empty as a
    /// database opens, and holds each page written since.
    func looked(at time: Timestamp) async throws -> (one: LookedAt, bytes: Int) {
      let service = try await opened()
      var looks: [LookedAt] = []
      try await service.verifyDue(now: time) { outcome in
        if case .looked(let one) = outcome { looks.append(one) }
      }
      let bytes = try Data(contentsOf: URL(filePath: path + "-wal")).count
      await service.store.close()
      return (try #require(looks.count == 1 ? looks[0] : nil), bytes)
    }
    let made = try await opened()
    let deploy = try await made.store.write { tx in
      _ = try tx.insertProject(slug: "shop")
      let ios = try tx.ensureService(project: shop, name: "ios").id
      let before = try tx.ensureRelease(service: ios, version: "1", build: "", at: now)
      let baseline = try tx.makeDeploy(of: before, at: now.adding(-24 * hour))
      try tx.setVerification(
        .decided(verdict: .inconclusive(reason: .baseline), evidence: nothingSeen, found: .nothing),
        of: baseline)
      let release = try tx.ensureRelease(service: ios, version: "2", build: "", at: now)
      let deploy = try tx.makeDeploy(of: release, at: now)
      for id in 1...groups {
        let group = try #require(
          try tx.group(
            service: ios, fingerprint: "f\(id)", title: "t", outcome: .loggedError,
            release: release,
            // a day makes so many
            at: now.adding(-24 * hour * Int64(id / maxNewGroupsPerDay))))
        // the last made have the most events
        _ = try tx.countErrors(
          id, in: group, release: release, instance: "i", launch: nil, at: now)
      }
      return deploy
    }
    await made.store.close()
    let mostFirst = (1...Int64(groups)).reversed()

    let first = try await looked(at: firstLook)
    #expect(first.one.opened.count == maxNamedOfAGroupKind)
    #expect(first.one.leftOut == groups - maxNamedOfAGroupKind)
    // a page or two for each finding, its log entry and their indexes
    #expect(first.bytes < 100_000, "\(first.bytes)")

    // the next look has no room for another, and the daily pass takes those with the most events left
    let next = try await looked(at: firstLook.adding(hour))
    #expect(next.one.opened.isEmpty)
    #expect(next.one.leftOut == groups - maxNamedOfAGroupKind)
    #expect(next.bytes < 20_000, "\(next.bytes)")
    let service = try await opened()
    try await service.dailyPass(now: firstLook.adding(2 * hour), did: { _ in }, wentOn: {})
    let named = try await service.store.read { tx in
      try (1...Int64(maxNamedOfAGroupKind + untrackedPerProject)).map {
        try tx.finding(FindingID(rawValue: $0))?.subject
      }
    }
    let rules =
      Array(repeating: GroupRule.newError, count: maxNamedOfAGroupKind)
      + Array(repeating: .untracked, count: untrackedPerProject)
    let mostNamed = zip(mostFirst, rules).map {
      FindingSubject.group(id: GroupID(rawValue: $0), rule: $1)
    }
    #expect(named == mostNamed)
    await service.store.close()

    let verdict = try await looked(at: now.adding(adoptionDeadline))
    #expect(verdict.one.opened.isEmpty)
    let ended = try await opened()
    let verification = try await ended.store.read { tx in
      try tx.newestDeploy(of: ServiceID(rawValue: 1))?.verification
    }
    await ended.store.close()
    guard case .decided(.regressed, _, let found) = verification else {
      Issue.record(
        "newestDeploy gave the verification \(String(describing: verification)) after the look at the deadline of deploy \(deploy.rawValue), want .decided with .regressed"
      )
      return
    }
    #expect(
      found.counts == [
        RuleCount(
          rule: .newError, found: groups,
          leftOut: groups - maxNamedOfAGroupKind - untrackedPerProject)
      ])
    // those past what a look has places for are counted alone
    #expect(found.regressions.count == rules.count + maxNamedOfAGroupKind)
    // those a finding names first
    let listed = found.regressions.prefix(rules.count).map(\.subject)
    let withAFinding = mostFirst.prefix(rules.count).map {
      FindingSubject.group(id: GroupID(rawValue: $0), rule: .newError)
    }
    #expect(listed == withAFinding)
    #expect(verdict.bytes < 60_000, "\(verdict.bytes)")
  }
}

/// Each kind has half of a rule's places, so logged errors that filled theirs at an earlier look keep no crash waiting,
/// however few its events.
@Test func aCrashIsOpenedThoughLoggedErrorsFilledTheirPlacesALookBefore() async throws {
  try await withService { service, app, _ in
    let release = try await service.store.write { tx in
      let releases = try ["1", "2"].map {
        try tx.ensureRelease(service: app, version: $0, build: "", at: now)
      }
      let baseline = try tx.makeDeploy(of: releases[0], at: now.adding(-24 * hour))
      try tx.setVerification(
        .decided(verdict: .inconclusive(reason: .baseline), evidence: nothingSeen, found: .nothing),
        of: baseline)
      _ = try tx.makeDeploy(of: releases[1], at: now)
      return releases[1]
    }
    /// Counts `events` of a new group of the outcome in the deployed release.
    func meet(_ fingerprint: String, _ outcome: Outcome, events: Int) async throws -> GroupID {
      try await service.store.write { tx in
        let group = try #require(
          try tx.group(
            service: app, fingerprint: fingerprint, title: "t", outcome: outcome, release: release,
            at: now))
        _ = try tx.countErrors(
          events, in: group, release: release, instance: "i", launch: nil, at: now)
        return group
      }
    }
    for index in 0...maxNamedOfAGroupKind {
      _ = try await meet("logged \(index)", .loggedError, events: 1_000)
    }
    var looks: [LookedAt] = []
    try await service.verifyDue(now: now.adding(hour)) { outcome in
      if case .looked(let one) = outcome { looks.append(one) }
    }
    let crash = try await meet("crash", .crash, events: 1)
    try await service.verifyDue(now: now.adding(2 * hour)) { outcome in
      if case .looked(let one) = outcome { looks.append(one) }
    }
    #expect(looks.map(\.opened.count) == [maxNamedOfAGroupKind, 1])
    let opened = try #require(looks.last?.opened.first)
    let subject = try await service.store.read { tx in try tx.finding(opened)?.subject }
    #expect(subject == .group(id: crash, rule: .newError))
  }
}

/// A tester's build met the crash before the release that is watched did, and nobody registered it: once the sweep took it,
/// the crash is no new error of the watched release, whose commits brought none of it, and the brief says why its first
/// release is not the first. A deploy that holds its verdict back for a fix alone will not open it, so the daily pass does.
@Test func aCrashFirstMetInAReleaseThatWasSweptIsNoNewErrorOfTheNext() async throws {
  try await withService { service, app, _ in
    let old = now.adding(-60 * 24 * hour)
    let deploy = try await service.store.write { tx in
      let baseline = try tx.makeDeploy(
        of: try tx.register(service: app, version: "1", build: "1", commits: [], at: old), at: old)
      try tx.setVerification(
        .decided(verdict: .inconclusive(reason: .baseline), evidence: nothingSeen, found: .nothing),
        of: baseline)
      let tested = try tx.ensureRelease(service: app, version: "2-test", build: "1", at: old)
      let crash = try #require(
        try tx.group(
          service: app, fingerprint: "f", title: "t", outcome: .crash, release: tested, at: old))
      _ = try tx.countErrors(1, in: crash, release: tested, instance: "i", launch: nil, at: old)
      let release = try tx.register(service: app, version: "2", build: "1", commits: [], at: now)
      let deploy = try tx.makeDeploy(of: release, at: now)
      _ = try tx.countErrors(1, in: crash, release: release, instance: "i", launch: nil, at: now)
      while try tx.sweepPage(
        eventsBefore: now.adding(-24 * hour), aggregatesBefore: now.adding(-24 * hour),
        rows: rowsAPage) != nil
      {}
      #expect(try !tx.read.hasRelease(service: app, ReleaseName(version: "2-test", build: "1")))
      return deploy
    }
    var looks: [LookedAt] = []
    try await service.verifyDue(now: now.adding(hour)) { outcome in
      if case .looked(let one) = outcome { looks.append(one) }
    }
    #expect(looks.map(\.opened) == [[]])
    try await service.store.write { tx in
      try tx.setVerification(
        .watching(
          nextLookAt: now.adding(3 * hour), waitsFor: [FindingID(rawValue: 9)],
          newErrorsLeftOut: .none, lastLook: nil), of: deploy)
    }
    try await service.dailyPass(now: now.adding(2 * hour), did: { _ in }, wentOn: {})
    let subject = try await service.store.read { tx in
      try tx.finding(FindingID(rawValue: 1))?.subject
    }
    #expect(subject == .group(id: GroupID(rawValue: 1), rule: .untracked))
    let brief = try await service.brief("1", now: now.adding(2 * hour))
    #expect(
      brief.contains(
        "\nfirst met in a release that is no longer kept; the first kept one is \"2\" (\"1\")\n"),
      "\(brief)")
  }
}

/// A look reads before it takes the writer: the next deploy, made in between, ended the server's window, so the look
/// judges the window as it ended there and sets no later look of a deploy that is due at once.
@Test func aDeployMadeBetweenALooksReadAndItsWriteEndsTheWindowItJudges() async throws {
  try await withService { service, _, server in
    let lookedAt = now.adding(hour)
    let releases = try await service.store.write { tx in
      try ["1", "2", "3"].map {
        try tx.ensureRelease(service: server, version: $0, build: "", at: now)
      }
    }
    let watched = try await service.store.write { tx in
      _ = try tx.makeDeploy(of: releases[0], at: now.adding(-24 * hour))
      return try tx.makeDeploy(of: releases[1], at: now)
    }
    let read = try await service.store.read { tx in
      try seen(of: watched, now: lookedAt, tx: tx)
    }
    #expect(!read.mayDecide)
    let one = try await service.store.write { tx in
      _ = try tx.makeDeploy(of: releases[2], at: lookedAt)
      return try concludeLook(read, now: lookedAt, tx: tx)
    }
    guard case .decide(.inconclusive(.noData), _, _) = one.look else {
      Issue.record(
        "concludeLook gave the look \(one.look), want .decide with .inconclusive(.noData)")
      return
    }
  }
}

/// An agent may declare a fix while a look reads: the look's write judges it, as it reads the fixes itself.
@Test func aFixDeclaredBetweenALooksReadAndItsWriteIsJudged() async throws {
  try await withService { service, app, _ in
    let commit = CommitSHA(rawValue: "c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9")
    let lookedAt = now.adding(adoptionDeadline)
    let (deploy, finding) = try await service.store.write { tx in
      let releases = [
        try tx.ensureRelease(service: app, version: "1", build: "", at: now),
        try tx.register(service: app, version: "2", build: "", commits: [commit], at: now),
      ]
      let baseline = try tx.makeDeploy(of: releases[0], at: now.adding(-24 * hour))
      let crash = try #require(
        try tx.group(
          service: app, fingerprint: "f", title: "t", outcome: .crash, release: releases[0], at: now
        ))
      let finding = try tx.openFinding(
        project: shop,
        regression: .newError(
          group: crash, events: WholeCount(problems: 1), over: Estimated(weight: 1)),
        deploy: baseline, look: nothingSeen, by: "vigil", at: now.adding(-hour))
      let deploy = try tx.makeDeploy(of: releases[1], at: now)
      _ = try tx.countErrors(
        1, in: crash, release: releases[1], instance: "i", launch: nil, at: now)
      return (deploy, finding)
    }
    let read = try await service.store.read { tx in try seen(of: deploy, now: lookedAt, tx: tx) }
    try await service.store.write { tx in
      try tx.move(
        finding, to: .fixed(commit: commit, declaredAt: now, by: TokenName(rawValue: "a")), by: "a",
        at: now)
      _ = try concludeLook(read, now: lookedAt, tx: tx)
    }
    // the crash came in the release that holds its fix
    let state = try await service.store.read { tx in try tx.finding(finding)?.state }
    #expect(state == .open)
  }
}

/// A service's first deploy is compared with nothing: however many groups are new in it, its verdict found none, and
/// leaves none out.
@Test func aBaselineFindsNoneOfItsNewErrors() async throws {
  try await withService { service, app, _ in
    try await service.store.write { tx in
      let release = try tx.ensureRelease(service: app, version: "1", build: "", at: now)
      _ = try tx.makeDeploy(of: release, at: now)
      for index in 0...maxNamedOfAGroupKind {
        let group = try #require(
          try tx.group(
            service: app, fingerprint: "f\(index)", title: "t", outcome: .crash, release: release,
            at: now))
        _ = try tx.countErrors(
          1, in: group, release: release, instance: "i", launch: nil, at: now)
      }
    }
    var looks: [LookedAt] = []
    try await service.verifyDue(now: now.adding(hour)) { outcome in
      if case .looked(let one) = outcome { looks.append(one) }
    }
    #expect(looks.map(\.found) == [0])
    #expect(looks.map(\.leftOut) == [0])
    let deploy = try await service.store.read { tx in try tx.newestDeploy(of: app) }
    guard case .decided(.inconclusive(.baseline), _, .nothing) = deploy?.verification else {
      Issue.record(
        "newestDeploy gave the verification \(String(describing: deploy?.verification)) after a look, want .decided with .inconclusive(.baseline) and nothing found"
      )
      return
    }
  }
}

/// An operation that a finding names meets it whatever its runs: left out, its recurrence would be lost, and a dismissal
/// would hold at any time it came to.
@Test func anOperationWithAFindingMeetsItThoughARuleFoundMoreThanItNames() async throws {
  try await withService { service, app, _ in
    let known = OperationName(service: app, name: "op0")
    // each ran more than the one before it, and all but the last look's finding would fill the rule
    let count = maxNamedOfARule + 2
    let finding = try await service.store.write { tx in
      let releases = try ["1", "2"].map {
        try tx.ensureRelease(service: app, version: $0, build: "", at: now)
      }
      let baseline = try tx.makeDeploy(of: releases[0], at: now.adding(-24 * hour))
      try tx.setVerification(
        .decided(verdict: .inconclusive(reason: .baseline), evidence: nothingSeen, found: .nothing),
        of: baseline)
      _ = try tx.makeDeploy(of: releases[1], at: now)
      for (release, at, took) in [
        (releases[0], now.adding(-hour), Int64(100_000)), (releases[1], now, 900_000),
      ] {
        for _ in 0..<200 {
          try tx.countUnit(service: app, release: release, at: at, weight: Estimated(weight: 1))
        }
        for index in 0..<count {
          let name = try tx.operationName("op\(index)", service: app)
          for _ in 0..<(200 + index) {
            try tx.countOperation(
              CountedOperation(
                name: name, durationMicroseconds: took, failed: false, overBudget: false,
                weight: Estimated(weight: 1), origin: app), service: app, release: release, at: at)
          }
        }
      }
      return try tx.openFinding(
        project: shop,
        regression: .duration(
          operation: known, p95BeforeMicroseconds: 1, p95AfterMicroseconds: 9,
          runs: Sampled(records: 1)), deploy: baseline, look: nothingSeen, by: "vigil",
        at: now.adding(-hour))
    }
    var looks: [LookedAt] = []
    try await service.verifyDue(now: now.adding(adoptionDeadline)) { outcome in
      if case .looked(let one) = outcome { looks.append(one) }
    }
    #expect(looks.map(\.opened.count) == [maxNamedOfARule - 1])
    #expect(looks.map(\.leftOut) == [count - maxNamedOfARule])
    let log = try await service.store.read { tx in
      try tx.findingLog(finding, newest: 99).rows.map(\.entry)
    }
    guard case .recurred(_, let found, _) = log.last else {
      Issue.record("findingLog of finding \(finding.rawValue) gave \(log), want .recurred last")
      return
    }
    #expect(found?.subject == .operation(service: app, name: "op0", rule: .duration))
  }
}

/// An app that runs an operation 40 times a day shows none of it once it is sampled at a hundredth: no sign that it stopped,
/// where at the rate the fall was dismissed at none is one.
@Test(arguments: [(isRateLowered: true, isOpenAgain: false), (false, true)])
func aDismissedVolumeHoldsWhereAnOriginsRateWasLoweredSince(
  isRateLowered: Bool, isOpenAgain: Bool
) async throws {
  try await withService { service, app, server in
    let name = "GET /cart"
    let second = now.adding(72 * hour)
    /// The day around `time`: the runs of the server's own traces and of the app's, and roots enough to compare it.
    func ran(_ version: String, own: Int, app ofTheApp: Int, at time: Timestamp) async throws {
      try await service.store.write { tx in
        let release = try tx.ensureRelease(service: server, version: version, build: "", at: time)
        for _ in 0..<2_000 {
          try tx.countUnit(
            service: server, release: release, at: time, weight: Estimated(weight: 1))
        }
        #expect(try tx.operationName(name, service: server) == name)
        for (origin, runs) in [(server, own), (app, ofTheApp)] {
          for _ in 0..<runs {
            try tx.countOperation(
              CountedOperation(
                name: name, durationMicroseconds: 1_000, failed: false, overBudget: false,
                weight: Estimated(weight: 1), origin: origin),
              service: server, release: release, at: time)
          }
        }
      }
    }
    func deployed(_ version: String, at time: Timestamp) async throws {
      try await service.store.write { tx in
        let release = try tx.ensureRelease(service: server, version: version, build: "", at: time)
        _ = try tx.makeDeploy(of: release, at: time)
      }
    }
    func looked(at time: Timestamp) async throws -> [LookedAt] {
      var looks: [LookedAt] = []
      try await service.verifyDue(now: time) { outcome in
        if case .looked(let one) = outcome { looks.append(one) }
      }
      return looks
    }
    try await service.store.write { tx in
      for id in [app, server] {
        try tx.setSettings(.initial, of: id)
      }
    }
    try await deployed("1", at: now.adding(-48 * hour))
    try await ran("1", own: 120, app: 160, at: now.adding(-hour))
    try await deployed("2", at: now)
    try await ran("2", own: 30, app: 40, at: now.adding(hour))
    let opened = try await looked(at: now.adding(25 * hour)).flatMap(\.opened)
    let finding = try #require(opened.count == 1 ? opened[0] : nil)
    _ = try await service.dismiss(
      "\(finding.rawValue)", reason: "a page went", by: TokenName(rawValue: "a"),
      now: now.adding(26 * hour)
    ) { _, _ in Data() }
    if isRateLowered {
      _ = try await service.setService(
        "ios", of: "shop",
        changing: SettingsChange(
          rate: SamplingRate(rawValue: 0.01), threshold: nil, budgets: [],
          budgetsTakenAway: []),
        now: now.adding(26 * hour))
    }
    // the server's own runs came back and fell to the level that was dismissed, and none of the app's is in either day
    try await ran("2", own: 120, app: 0, at: second.adding(-hour))
    try await deployed("3", at: second)
    try await ran("3", own: 30, app: 0, at: second.adding(hour))
    #expect(try await looked(at: second.adding(25 * hour)).map(\.found) == [1])
    let (state, log) = try await service.store.read { tx in
      (try tx.finding(finding)?.state, try tx.findingLog(finding, newest: 9).rows.map(\.entry))
    }
    #expect((state == .open) == isOpenAgain, "\(String(describing: state))")
    let isLogged = log.contains { if case .recurred = $0 { true } else { false } }
    #expect(isLogged, "\(log)")
  }
}

/// An app's deploy may watch for two weeks, so `status` says what its last look had of what the verdict waits for.
@Test func aWatchingDeploySaysWhatItsLastLookHadAndNeeds() async throws {
  try await withService { service, app, _ in
    try await service.store.write { tx in
      for (version, sessions, at) in [("1", 1_000, now.adding(-1)), ("2", 12, now)] {
        let release = try tx.ensureRelease(service: app, version: version, build: "", at: now)
        let deploy = try tx.makeDeploy(of: release, at: at)
        // the window before holds the first release's sessions, whose verdict is none's here
        if version == "1" { try tx.setNextLook(now.adding(30 * 24 * hour), of: deploy) }
        for _ in 0..<sessions {
          try tx.countUnit(
            service: app, release: release, at: version == "1" ? now.adding(-hour / 2) : now,
            weight: Estimated(weight: 1))
        }
        guard version == "2" else { continue }
        for pid in 1...3 {
          let launch = try tx.insertLaunch(
            ReportLaunch(osVersion: "26.1", deviceModel: "d", appBinaries: [], sampledAt: .whole),
            service: app, release: release, at: now
          ).id
          _ = try tx.insertReport(
            service: app, release: release, instance: "i", at: now, kind: .androidExit,
            dedupeKey: "\(pid)", loggedAt: nil, blobKey: "r\(pid)", counts: true, launch: launch)
        }
      }
    }
    try await service.verifyDue(now: now.adding(hour)) { _ in }
    let status = try await service.status(slug: "shop", now: now.adding(hour))
    let row = statusText(status, of: "shop").split(separator: "\n").first {
      $0.contains(" watching ")
    }
    let lookedAt = shown(now.adding(hour))
    #expect(
      row?.hasSuffix(
        " - at its last look, \(lookedAt), it had 12 sessions sampled of the 2500 its verdict needs, and 3 reports still "
          + "to be read, which it waits for; next look \(shown(now.adding(2 * hour)))") == true,
      "\(String(describing: row))")
    // a failed look puts the next one off alone
    try await service.store.write { tx in
      try tx.setNextLook(now.adding(3 * hour), of: DeployID(rawValue: 2))
    }
    let failing = statusText(
      try await service.status(slug: "shop", now: now.adding(2 * hour)), of: "shop")
    #expect(
      failing.contains(" - at its last look that worked, \(lookedAt), it had 12 "), "\(failing)")
  }
}

let nothingSeen = Evidence(
  service: .app, lookedAt: now, before: Exposure(units: .whole(0), crashed: .whole(0)),
  after: Exposure(units: .whole(0), crashed: .whole(0)), unitsToDecide: Sampled(records: 100),
  unsymbolicated: .none, pendingReports: 0)
