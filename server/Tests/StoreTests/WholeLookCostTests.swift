import Blobs
import Domain
import Foundation
import OneSQLite
import OneSQLiteTesting
import Service
import Testing
import VigilHarness

@testable import Store

private let noon = noonOfTheShop

/// A statement that a look runs beside the writer, never under it, and whose steps follow what is kept.
struct GrowsBesideTheWriter: Sendable {
  /// Words of it alone, as `asExcused` has it.
  let words: String
  let why: String
}

let growBesideTheWriter: [GrowsBesideTheWriter] = [
  GrowsBesideTheWriter(
    words: "AS ended_at FROM instances INDEXED BY instances_by_life",
    why:
      "how long a service was heard is the time that its processes lived together: each that lived since is read, and none is held"
  ),
  GrowsBesideTheWriter(
    words: "SELECT from_at, to_at FROM absences",
    why: "each time since in which vigil did not hear is taken out of what it heard"),
  GrowsBesideTheWriter(
    words: "FROM fix_releases CROSS JOIN releases",
    why:
      "the first release that holds a fix is asked of all that hold it: they are in no order of when they went live"
  ),
]

extension KeptShop {
  /// Gives the looks of a day later something to judge at each place where they ask: a page where they take pages.
  fileprivate func haveMuchToJudge() async throws {
    for which in LostOnes.allCases { try await lose(which) }
    _ = try await awaited(100, followedBy: "receipt", subject: "order:1")
    _ = try await awaited(100, followedBy: "receipt", subject: "order:2")
    _ = try await groups(3)
    try await bindFlows()
    try await rise()
    try await slowDown()
    try await crashAnApp()
    try await markEachKind()
    try await haveLookedAtNext(since: theMinuteBefore) { tx in
      try failures(5, in: tx)
      try run("pay", .refused, word: "full", times: 5, in: tx)
      // what is to follow it has time left when the hour's look asks
      try run("order", .ok, at: theMinuteBefore, in: tx)
    }
  }

  /// Two flows that are silent for longer than their rule says.
  private func bindFlows() async throws {
    try await store.write { tx in
      let rule = FlowRule(faults: [], repeatedAfter: 5, longestSilenceSeconds: 60, followedBy: [])
      for name in ["sweep", "kept 1 1"] {
        try tx.setRule(
          rule, of: tx.runName(name, kind: .flow, of: api.id), saidByAProcessFrom: noon,
          at: noon.adding(-anHour))
      }
    }
  }

  /// Has `pay` be refused in the release that went live last.
  private func rise() async throws {
    try await store.write { tx in
      let pay = try tx.runName("pay", kind: .flow, of: api.id)
      let refused = try tx.runEnd(of: pay, part: "", outcome: .refused, word: "full")
      let newest = ReleaseID(
        rawValue: try #require(try tx.db.value("SELECT MAX(id) FROM releases") as Int64?))
      for number in 0..<40 {
        try tx.addRuns(oneRun, of: refused, release: newest, hour: noon.hour)
        try tx.db.execute(
          """
          INSERT INTO runs (service_id, release_id, end_id, instance, at, duration_us, database_us, outside_us, calls, trace_id, span_id,
          before, caller, counts) VALUES (\(api.id.rawValue), \(newest.rawValue), \(refused.rawValue), 'kept 1', \(noon.rawValue), 5, 1, 1,
          '[]', \(sql: nextTrace("1")), zeroblob(8), '[]', \("caller \(number)"), 1)
          """)
      }
    }
  }

  /// Has many more runs of a name take a hundred times as long in the release that went live last than in the one before it: of each there are
  /// fast runs and slow ones. The name is one of those that are kept, as the service has no place for another.
  private func slowDown() async throws {
    try await store.write { tx in
      let name = try tx.runName("kept 1 2", kind: .flow, of: api.id)
      let ok = try tx.runEnd(of: name, part: "", outcome: .ok, word: "")
      let live = try tx.db.values("SELECT id FROM releases ORDER BY id DESC LIMIT 2") as [Int64]
      try #require(live.count == 2)
      for (release, runs, slow) in [
        (ReleaseID(rawValue: live[1]), 400, 4), (ReleaseID(rawValue: live[0]), 100, 40),
      ] {
        var durations = RunDurations()
        for number in 0..<runs {
          let microseconds: Int64 = number < slow ? 500_000 : 5_000
          durations.add(
            microseconds: microseconds, databaseMicroseconds: 1, outsideMicroseconds: 1)
          try tx.db.execute(
            """
            INSERT INTO runs (service_id, release_id, end_id, instance, at, duration_us, ok_duration_bucket, database_us, outside_us, calls,
            trace_id, span_id, before, caller, counts) VALUES (\(api.id.rawValue), \(release.rawValue), \(ok.rawValue), 'kept 1',
            \(noon.rawValue), \(microseconds), \(durationBucket(of: microseconds)), 1, 1, '[]', \(sql: nextTrace("1")), zeroblob(8), '[]',
            \("caller \(number)"), 1)
            """)
        }
        try tx.addRuns(durations, of: ok, release: release, hour: noon.hour)
      }
    }
  }

  /// An app whose new release crashes more than the one before it, by a group that no problem is of.
  private func crashAnApp() async throws {
    try await store.write { tx in
      let app = try tx.ensureService(project: project, name: "ios")
      let day = ArrivalDay(service: app.id, sender: .app, at: noon)
      for (version, launches, crashed) in [("1", 1000, 1), ("2", 1000, 500)] {
        let release = try tx.ensureRelease(service: app.id, version: version, build: "1", at: noon)
        try tx.db.execute(
          "UPDATE releases SET live_at = \(noon.rawValue), registered_at = \(noon.rawValue) WHERE id = \(release.rawValue)"
        )
        try tx.db.execute(
          "INSERT INTO launch_hours (release_id, hour, launches, crashed) VALUES (\(release.rawValue), \(noon.hour), \(launches), \(crashed))"
        )
        try tx.db.execute(
          """
          INSERT INTO launch_hours (release_id, hour, launches, crashed) SELECT \(release.rawValue), hour, runs, 0 FROM run_hours
          WHERE hour < \(noon.hour - Int64(keptDays) * 24) GROUP BY hour
          """)
        let group = try #require(
          try tx.group(
            fingerprint: "crash", title: "crash", outcome: .crash, isAWarning: false,
            release: release, on: day))
        _ = try tx.countEvents(crashed, in: group, release: release, at: noon, on: day)
      }
    }
  }

  /// A problem of each kind of cause, marked with a fix that each kept release holds.
  private func markEachKind() async throws {
    try await store.write { tx in
      let sweep = try tx.runName("sweep", kind: .flow, of: api.id)
      let pay = try tx.runName("pay", kind: .flow, of: api.id)
      let group = try #require(
        try tx.group(
          fingerprint: "fixed", title: "fixed", outcome: .loggedError, isAWarning: false,
          release: release,
          on: ArrivalDay(service: api.id, sender: .server, at: noon)))
      let share = Share(1, of: 10)
      let (text, met) = (
        SentText("fixed"), ProblemFacts.FirstMet(share: share, before: share, trace: nil)
      )
      let causes: [(Cause, ProblemFacts)] = [
        (.group(group), .error(met)),
        (.end(pay, .failed, word: text), .failed(met)),
        (.end(pay, .refused, word: text), .more(.init(since: share, before: share))),
        (.slow(pay), .slower(.init(longer: share, longerBefore: share, p95: 9, p95Before: 5))),
        (
          .end(sweep, .refused, word: text),
          .repeated(.init(caller: text, times: 5, from: noon, to: noon))
        ),
        (.restarted(api.id, host: text), .restarted(.init(lastSign: noon, startedAt: noon))),
        (.silent(api.id, host: text), .silentProcess(.init(lastSign: noon))),
        (.silentFlow(sweep), .silentFlow(.init(lastOK: nil, longestSeconds: 60))),
        (
          .notFollowed(sweep, by: text),
          .notFollowed(.init(subject: text, at: noon, withinSeconds: 60))
        ),
      ]
      for (cause, facts) in causes {
        let opened = try tx.found(
          cause, by: facts.rule, title: text, of: api, in: release, at: noon.adding(-2 * anHour)
        ) { facts }
        let id = try #require(opened?.problem)
        let problem = try #require(try tx.read.problem(id))
        try tx.markFixed(problem, by: fix, who: "claude", at: noon)
        try haveEveryRelease(holdTheFixOf: problem.id, in: tx)
      }
    }
  }
}

/// Every statement of the two looks reads no more beside more of what is kept, wherever that stands towards what they judge, with no list of the
/// statements: one that is added later is measured too. One that has to go through a stream stands in `growBesideTheWriter` with its reason, and
/// `aWriteCostsNoMoreBesideMoreThatIsKept` holds that none of those runs under the writer.
/// What the looks judge nothing of runs no statement, so all that they are given to tell of is required of them, each kind of it with its number.
@Test func aWholeLookCostsNoMoreBesideMoreThatIsKept() async throws {
  let grown = try await withThrowingTaskGroup(of: [GrownStatement].self) { group in
    for releases in ReleasesNamed.allCases {
      group.addTask { try await grownInALook(releases: releases) }
    }
    return try await group.reduce(into: []) { $0 += $1 }
  }
  for statement in grown
  where !growBesideTheWriter.contains(where: { statement.sql.contains($0.words) }) {
    Issue.record("a look grows by \(statement)")
  }
  for one in growBesideTheWriter where !grown.contains(where: { $0.sql.contains(one.words) }) {
    Issue.record("no statement of a look that grows needs `\(one.words)` in growBesideTheWriter")
  }
}

extension ReleasesNamed {
  /// What the looks over the shop tell, as `told` has it, which differs as the releases that a share is asked of do.
  // lookup: as of `told`
  fileprivate var toBeTold: [String: Int] {
    var told = [
      "opened restarted of killedAlone by restarted": LostOnes.aPage,
      "opened restarted of killedBesideOthers by restarted": LostOnes.aPage,
      "opened silent of silentAlone by silent": LostOnes.aPage,
      "opened silent of silentBesideOthers by silent": LostOnes.aPage,
      "opened silentFlow by silent": 1, "back silentFlow by silent": 1,
      "opened notFollowed by silent": 1,
      "opened end failed by failed": 5, "opened end refused by repeated": 1,
      "opened group by crash": 1,
    ]
    // the rise and the slowness are of the release that went live last, and the errors are of the shop's, which is not among those read where all
    // were named on one day
    if self != .allOnOneDayAndNoneIsLive {
      told["joined end refused by more"] = 1
      told["opened slow by slower"] = 1
    }
    if self != .allOnOneDay { told["opened group by error"] = 3 }
    return told
  }
}

private func grownInALook(releases: ReleasesNamed) async throws -> [GrownStatement] {
  try await withFolder { folder in
    // the hour's look judges each marked problem, so it costs so much for each, and both shops have the same number of them: with the ten that
    // `haveMuchToJudge` marks, a page
    let shops = try await KeptShops(in: folder, marked: 90, releases: releases)
    // what is not judged runs none of the statements that are to be measured
    let toBeTold = releases.toBeTold
    func ran(beside kept: Int) async throws -> [StatementThatRan] {
      try await shops.with(kept) { shop in
        try await shop.haveMuchToJudge()
        let service = Service(
          store: shop.store, blobs: Blobs(root: folder.appending(path: "blobs-\(kept)")))
        var news: [ProblemNews] = []
        let ran = try await statementsThatRan(on: shop.store.database) {
          news += try await service.lookEachMinute(now: aDayLater, isTheFirst: false) {}.problems
          news += try await service.lookEachHour(now: aDayLater) {}.problems
        }
        let told = try await shop.told(by: news)
        for what in Set(told.keys).union(toBeTold.keys).sorted()
        where told[what] != toBeTold[what] {
          Issue.record(
            "the looks beside \(kept), releases \(releases), told `\(what)` \(told[what] ?? 0) times, wanted \(toBeTold[what] ?? 0)"
          )
        }
        try await shop.requireThatEachAwaitedRunWasAsked()
        return ran
      }
    }
    async let few = ran(beside: KeptShops.few)
    async let many = ran(beside: KeptShops.many)
    let grown = try GrownStatement.among(few: await few, many: await many)
    for statement in grown { print("a look with releases \(releases) grows by \(statement)") }
    return grown
  }
}

extension KeptShop {
  /// How often the looks told each thing: what became of a problem, the kind of its cause, a lost process's with the order that it is of, and the rule.
  // lookup: the number of the news, found by what they say
  fileprivate func told(by news: [ProblemNews]) async throws -> [String: Int] {
    try await store.read { tx in
      try news.reduce(into: [:]) { told, one in
        let id = try #require(one.problem)
        let problem = try #require(try tx.problem(id))
        told["\(one.what) \(kind(of: problem.cause)) by \(one.rule)", default: 0] += 1
      }
    }
  }

  private func kind(of cause: Cause) -> String {
    func order(of host: SentText) -> String {
      LostOnes.allCases.first { host.rawValue.hasPrefix($0.host(0).dropLast()) }.map { "\($0)" }
        ?? "no order"
    }
    return switch cause {
    case .group: "group"
    case .end(_, let outcome, _): "end \(outcome)"
    case .slow: "slow"
    case .restarted(_, let host): "restarted of \(order(of: host))"
    case .silent(_, let host): "silent of \(order(of: host))"
    case .silentFlow: "silentFlow"
    case .notFollowed: "notFollowed"
    }
  }

  /// Requires that the hour's look counted each run of the page that nothing followed, whose one problem is told of once, and that the minute's look has
  /// the `ok` of `order` awaited, which is due later.
  fileprivate func requireThatEachAwaitedRunWasAsked() async throws {
    try await store.read { tx in
      let order = try #require(
        try tx.db.row("SELECT id FROM run_names WHERE name = 'order'")?.raw("id") as RunNameID?)
      let problem = try tx.problem(
        of: .notFollowed(order, by: SentText("receipt")), in: project)
      try #require(problem?.found == 100)
      try #require(try tx.awaitedRuns(dueAt: aDayLater, after: nil, limit: 1).isEmpty)
      let awaited: Int? = try tx.db.value(
        "SELECT COUNT(*) FROM awaited WHERE at = \(theMinuteBefore.rawValue)")
      try #require(awaited == 1)
    }
  }
}
