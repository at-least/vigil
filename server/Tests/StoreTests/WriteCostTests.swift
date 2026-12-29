import Domain
import Foundation
import OneSQLite
import OneSQLiteTesting
import Testing
import VigilHarness

@testable import Store

private let anHour: Int64 = 3_600_000_000
private let noon = Timestamp(rawValue: 1_765_454_400_000_000)
/// After all that is kept of processes and absences.
private let aDayLater = noon.adding(24 * anHour)

private func sha(_ number: Int) -> CommitSHA {
  let digits = String(number, radix: 16)
  return CommitSHA(rawValue: String(repeating: "0", count: 40 - digits.count) + digits)
}

/// On which days the kept releases were named last, and whether they went live: how many of them a read of the releases goes through.
enum ReleasesNamed: String, CaseIterable {
  case twentyFiveADay
  case allOnOneDay
  case allOnOneDayAndNoneIsLive

  /// How many days before the newest one the release of a number was named, of so many: a later one is named no earlier.
  fileprivate func daysAgo(of kept: Int) -> SQL {
    self == .twentyFiveADay ? "(\(kept) - value) / 25" : "0"
  }
  fileprivate var liveAt: Timestamp? { self == .allOnOneDayAndNoneIsLive ? nil : noon }
}

/// A server with so many of each thing that is kept (the processes all stop at one time, so that their lives stand under the same few nodes however
/// many they are): releases, marked problems, absences, processes, runs, and hours of counts.
struct KeptShop {
  let store: Store
  let project: ProjectID
  let api: StoredService
  /// The last that is live, and holds no fix.
  let release: ReleaseID
  /// An open problem, that a mark or a dismissal is of.
  let open: ProblemID
  /// The commit of a fix that no release holds yet.
  let fix = sha(1)

  init(_ store: Store, keeping kept: Int, _ named: ReleasesNamed) async throws {
    self.store = store
    let numbers = try storedJSON(Array(1...kept))
    (project, api, release, open) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api")
      let release = try tx.ensureRelease(
        service: api.id, version: "c1", build: "", at: noon.adding(-anHour))
      try tx.db.execute(
        """
        INSERT INTO releases (service_id, version, build, made_day, seen_day, live_at, registered_at, commits)
        SELECT \(api.id.rawValue), 'kept ' || value, '', \(noon.day) - \(sql: named.daysAgo(of: kept)),
        \(noon.day) - \(sql: named.daysAgo(of: kept)),
        \(named.liveAt?.rawValue), \(noon.rawValue), json_array(printf('%040x', 1000000 + value)) FROM json_each(\(numbers))
        """)
      try tx.db.execute(
        """
        INSERT INTO absences (project_id, from_at, to_at) SELECT CASE WHEN value % 2 THEN \(project.rawValue) END,
        \(noon.rawValue) + (value + 20) * 60000000, \(noon.rawValue) + (value + 20) * 60000000 + 1000 FROM json_each(\(numbers))
        """)
      try tx.db.execute(
        """
        INSERT INTO instances (service_id, instance, host, release_id, started_at, last_at, stopped_at, counts, life_node)
        SELECT \(api.id.rawValue), 'kept ' || value, 'web-1', \(release.rawValue), \(noon.rawValue) + (value + 20) * 60000000,
        \(noon.adding(168 * anHour).rawValue), \(noon.adding(168 * anHour).rawValue), 1, 0 FROM json_each(\(numbers))
        """)
      try tx.putMadeLivesUnderTheirNodes()
      let flow = try tx.runName("order", kind: .flow, of: api.id)
      let ok = try tx.runEnd(of: flow, part: "", outcome: .ok, word: "")
      try tx.db.execute(
        """
        INSERT INTO runs (service_id, release_id, end_id, instance, at, duration_us, database_us, outside_us, calls, trace_id, span_id,
        before, caller, counts) SELECT \(api.id.rawValue), \(release.rawValue), \(ok.rawValue), 'kept 1',
        \(noon.rawValue) - value * 60000000, 5, 1, 1, '[]', zeroblob(16), zeroblob(8), '[]', 'device:1', 1 FROM json_each(\(numbers))
        """)
      var durations = RunDurations()
      durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
      try tx.db.execute(
        """
        INSERT INTO run_hours (end_id, release_id, hour, runs, durations) SELECT \(ok.rawValue), \(release.rawValue), \(noon.hour) - value, 1,
        \(try storedJSON(durations)) FROM json_each(\(numbers))
        """)
      func opened(_ host: String) throws -> ProblemID {
        let opened = try tx.found(
          .restarted(api.id, host: SentText(host)), by: .restarted, title: SentText(host), of: api,
          in: release, at: noon
        ) { .restarted(ProblemFacts.Restart(lastSign: noon, startedAt: noon)) }
        return try #require(opened?.problem)
      }
      for number in 1...kept {
        let problem = try opened("kept \(number)")
        let mark = try storedJSON(
          ProblemMark.fixed(.init(commit: sha(2_000_000 + number), at: noon)))
        try tx.db.execute(
          "UPDATE problems SET mark = \(mark), state = \(ProblemState.fixed.rawValue) WHERE id = \(problem.rawValue)"
        )
      }
      let marked = try opened("marked")
      try tx.markFixed(
        try #require(try tx.read.problem(marked)), by: sha(1), who: "claude", at: noon)
      return (project, api, release, try opened("open"))
    }
  }
}

extension KeptShop {
  /// Has a process give its last sign at noon, before all that is kept of processes and absences, and `next` start on its host then.
  func lose(_ instance: String, next: String?) async throws {
    try await store.write { tx in
      for (name, start) in [(instance, noon.adding(-anHour)), (next, noon.adding(1))] {
        guard let name else { continue }
        try tx.sawInstance(
          name, host: "lost", of: api.id, release: release, startedAt: start, stoppedAt: nil,
          counts: true, at: name == instance ? noon : aDayLater)
      }
    }
  }
}

extension KeptShop {
  /// A flow that is refused in the release: the cause of a rise of it.
  func refusals(_ name: String) async throws -> Cause {
    try await store.write { tx in
      let id = try tx.runName(name, kind: .flow, of: api.id)
      _ = try tx.runEnd(of: id, part: "", outcome: .refused, word: "full")
      return .end(id, .refused, word: SentText("full"))
    }
  }

  /// A problem that is marked fixed.
  func marked() async throws -> StoredProblem {
    try await store.write { tx in
      let problem = try #require(try tx.read.problem(open))
      try tx.markFixed(problem, by: fix, who: "claude", at: noon)
      return try #require(try tx.read.problem(open))
    }
  }

  /// A run of noon that nothing followed, judged a day later: a process lived for all of the time that the other flow had, which has ended `ok`
  /// before.
  func judgedOfNoFollower() async throws -> JudgedRun {
    try await lose("lost", next: "next")
    let run = try await store.write { tx in
      let order = try tx.runName("order", kind: .flow, of: api.id)
      _ = try tx.runEnd(
        of: tx.runName("receipt", kind: .flow, of: api.id), part: "", outcome: .ok, word: "")
      try tx.db.execute(
        """
        INSERT INTO awaited (name_id, release_id, flow, subject, at, within_seconds, due_at)
        VALUES (\(order.rawValue), \(release.rawValue), 'receipt', 'order:1', \(noon.rawValue), 60, \(noon.rawValue))
        """)
      return try #require(try tx.read.awaitedRuns(dueAt: noon, after: nil, limit: 1).first)
    }
    let judged = try await store.read { tx in try tx.judge(run, at: aDayLater) }
    try #require(judged.cameTo == .notFollowed)
    return judged
  }

  /// Has all the kept runs be of the subject of `judgedOfNoFollower` and come after it, though none followed it: in turn an `ok` of another flow, one of
  /// the follower that was refused, and an `ok` of the follower in a debug build.
  func giveRunsTheSubject() async throws {
    try await store.write { tx in
      let receipt = try tx.runName("receipt", kind: .flow, of: api.id)
      let refused = try tx.runEnd(of: receipt, part: "", outcome: .refused, word: "full")
      let ok = try tx.runEnd(of: receipt, part: "", outcome: .ok, word: "")
      try tx.db.execute(
        """
        UPDATE runs SET subject = 'order:1', at = 2 * \(noon.rawValue) - at, counts = id % 3 <> 2,
        end_id = CASE id % 3 WHEN 0 THEN end_id WHEN 1 THEN \(refused.rawValue) ELSE \(ok.rawValue) END
        """)
    }
  }

  /// `count` groups of errors that no problem is of, as a batch has counted them.
  func groups(_ count: Int) async throws -> [GroupID] {
    try await store.write { tx in
      let day = ArrivalDay(service: api.id, sender: .server, at: noon)
      return try (0..<count).map { number in
        let group = try #require(
          try tx.group(
            fingerprint: "\(number)", title: "\(number)", outcome: .loggedError, isAWarning: false,
            release: release, on: day))
        _ = try tx.countEvents(1, in: group, release: release, at: noon, on: day)
        return group
      }
    }
  }

  /// `count` runs that failed since the last look, each with a word of its own, which the next look at runs is to look at.
  func failures(_ count: Int) async throws {
    try await store.write { tx in
      _ = try tx.beginMinute(at: noon, isTheFirst: true, refused: [])
      try tx.db.execute("UPDATE looks SET runs_through = runs_next")
      let pay = try tx.runName("pay", kind: .flow, of: api.id)
      for number in 0..<count {
        let end = try tx.runEnd(of: pay, part: "", outcome: .failed, word: "error \(number)")
        try tx.db.execute(
          """
          INSERT INTO runs (service_id, release_id, end_id, instance, at, duration_us, database_us, outside_us, calls, trace_id, span_id,
          before, counts) VALUES (\(api.id.rawValue), \(release.rawValue), \(end.rawValue), 'kept 1', \(noon.rawValue), 5, 1, 1, '[]',
          randomblob(16), zeroblob(8), '[]', 1)
          """)
      }
      _ = try tx.lookAtRuns(at: noon)
    }
  }
}

/// A shop in a store of its own, whose statements nothing else notes.
private func withShop<Answer: Sendable>(
  keeping kept: Int, releases named: ReleasesNamed = .twentyFiveADay,
  _ body: @Sendable (KeptShop) async throws -> Answer
) async throws -> Answer {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let answer = try await body(try await KeptShop(store, keeping: kept, named))
    try await store.close()
    return answer
  }
}

/// A write of a look, a mark, a registration or a batch, which has the writer for as long as it takes.
struct CountedWrite: CustomTestStringConvertible, Sendable {
  let testDescription: String
  /// What is read beside the writer or stands before it, and then the write.
  let prepare: @Sendable (KeptShop) async throws -> @Sendable (WriteTx) throws -> Void

  init(
    _ name: String,
    _ prepare: @escaping @Sendable (KeptShop) async throws -> @Sendable (WriteTx) throws -> Void
  ) {
    testDescription = name
    self.prepare = prepare
  }

  /// The steps of SQLite's machine that it takes beside so many of each thing that is kept.
  fileprivate func steps(beside kept: Int, releases named: ReleasesNamed) async throws -> Int {
    try await withShop(keeping: kept, releases: named) { shop in
      let write = try await prepare(shop)
      let ran = try await statementsThatRan(on: shop.store.database) {
        try await shop.store.write(write)
      }
      return ran.reduce(0) { $0 + $1.steps }
    }
  }
}

private let writes: [CountedWrite] = [
  CountedWrite("a batch's of a release that nobody registered") { shop in
    { tx in
      let made = try tx.ensureRelease(
        service: shop.api.id, version: shop.fix.rawValue, build: "", at: noon)
      let fix =
        try tx.read.db.values(
          "SELECT release_id FROM fix_releases WHERE release_id = \(made.rawValue)")
        as [Int64]
      try #require(fix.count == 1)
    }
  },
  CountedWrite("a registration") { shop in
    { tx in
      _ = try tx.register(
        service: shop.api.id, version: "c2", build: "", commits: [sha(2), shop.fix], at: noon)
    }
  },
  CountedWrite("a mark with a fix") { shop in
    { tx in
      let problem = try #require(try tx.read.problem(shop.open))
      try tx.markFixed(problem, by: sha(1_000_001), who: "claude", at: noon)
    }
  },
  CountedWrite("the minute's look's of a process that was killed") { shop in
    try await shop.lose("lost", next: "next")
    let lost = try await shop.store.read { tx in
      try tx.killedProcesses(of: shop.api, after: nil, limit: 100, at: aDayLater).lost
    }
    try #require(lost.count == 1)
    return { tx in try #require(try tx.carryOut(lost, at: aDayLater).news.count == 1) }
  },
  CountedWrite("the hour's look's of a process that is silent") { shop in
    try await shop.lose("lost", next: nil)
    let lost = try await shop.store.read { tx in
      try tx.silentProcesses(of: shop.api, after: nil, limit: 100, at: aDayLater).lost
    }
    try #require(lost.count == 1)
    return { tx in try #require(try tx.carryOut(lost, at: aDayLater).news.count == 1) }
  },
  CountedWrite("the minute's look's as it begins") { shop in
    try await shop.failures(1)
    let refused = [ServersNotHeard(project: "shop", time: Absence(from: noon, to: noon))]
    return { tx in
      let new = try tx.beginMinute(at: aDayLater, isTheFirst: false, refused: refused)
      try #require(new.count == 2)
    }
  },
  CountedWrite("the minute's look's of a run that failed") { shop in
    try await shop.failures(1)
    return { tx in try #require(try tx.lookAtRuns(at: aDayLater).problems.count == 1) }
  },
  CountedWrite("the hour's look's of a flow that is silent") { shop in
    try await shop.lose("last", next: nil)
    let flow = try await shop.store.write { tx in
      let flow = try tx.runName("sweep", kind: .flow, of: shop.api.id)
      try tx.setRule(
        FlowRule(faults: [], repeatedAfter: 5, longestSilenceSeconds: 60, followedBy: []),
        of: flow, saidByAProcessFrom: noon, at: noon.adding(-anHour))
      let opened = try tx.found(
        .silentFlow(flow), by: .silent, title: SentText("sweep"), of: shop.api, in: shop.release,
        at: noon.adding(-2 * anHour)
      ) { .silentFlow(.init(lastOK: nil, longestSeconds: 60)) }
      let told = try #require(opened?.problem)
      // so many releases hold the fix of the problem that it had: what one that is back forgets is these alone
      try tx.markFixed(
        try #require(try tx.read.problem(told)), by: shop.fix, who: "claude", at: noon)
      try tx.db.execute(
        "INSERT INTO fix_releases (fix_id, release_id) SELECT \(sql: idOfTheFix(of: told)), id FROM releases ORDER BY id DESC LIMIT 50"
      )
      // which went live before the last process was heard no more, one of a release that holds it
      try tx.db.execute("UPDATE releases SET live_at = \(noon.adding(-anHour).rawValue)")
      try tx.db.execute(
        "UPDATE instances SET release_id = (SELECT MAX(id) FROM releases) WHERE instance = 'last'")
      return flow
    }
    let read = try await shop.store.read { tx in
      try tx.silence(of: flow, of: shop.api, at: aDayLater)
    }
    let silent = try #require(read)
    return { tx in
      let told = try tx.carryOut([silent], at: aDayLater).news
      try #require(told.map(\.what) == [.back])
    }
  },
  CountedWrite("the hour's look's of a run that nothing followed") { shop in
    let judged = try await shop.judgedOfNoFollower()
    return { tx in try #require(try tx.carryOut([judged], at: aDayLater).news.count == 1) }
  },
  CountedWrite("the hour's look's of a run that no other of its subject followed") { shop in
    try await shop.giveRunsTheSubject()
    let judged = try await shop.judgedOfNoFollower()
    return { tx in try #require(try tx.carryOut([judged], at: aDayLater).news.count == 1) }
  },
  CountedWrite("the hour's look's of a rise") { shop in
    let cause = try await shop.refusals("pay")
    let rise = Rise(
      suspect: Suspect(
        cause: cause, title: SentText("pay"), service: shop.api,
        facts: .more(.init(since: Share(9, of: 10), before: Share(1, of: 100))),
        release: shop.release, chance: 0))
    return { tx in try #require(try tx.carryOut([rise], at: noon).news.count == 1) }
  },
  CountedWrite("the hour's look's of a group whose release went live") { shop in
    let group = try await shop.groups(1)[0]
    let toOpen = GroupToOpen(group: group, release: shop.release, project: shop.project)
    return { tx in try #require(try tx.carryOut([toOpen], at: noon).news.count == 1) }
  },
  CountedWrite("a batch's of a new group of errors") { shop in
    let group = try await shop.groups(1)[0]
    return { tx in
      var wholes = WholesReadOnce(at: noon)
      let told = try tx.met(group, in: shop.release, trace: nil, reading: &wholes)
      try #require(told.count == 1)
    }
  },
  CountedWrite("the hour's look's of a marked problem that is gone") { shop in
    let problem = try await shop.marked()
    let measure = FixMeasure(
      since: Share(0, of: 9), during: Share(1, of: 2), before: Share(0, of: 9))
    return { tx in
      let told = try tx.carryOut([Judgement(problem: problem, cameTo: .gone(measure))], at: noon)
      try #require(told.news.count == 1)
    }
  },
  CountedWrite("the hour's look's of a marked problem that is back") { shop in
    let problem = try await shop.marked()
    let facts = ProblemFacts.restarted(ProblemFacts.Restart(lastSign: noon, startedAt: noon))
    return { tx in
      let told = try tx.carryOut(
        [Judgement(problem: problem, cameTo: .back(facts, in: shop.release))], at: noon)
      try #require(told.news.count == 1)
    }
  },
  CountedWrite("the hour's look's as it ends") { shop in
    try await shop.failures(1)
    return { tx in try tx.endHour(at: noon) }
  },
  CountedWrite("a dismissal") { shop in
    let read = try await shop.store.read { tx in
      try tx.dismissal(of: shop.open, reason: "r", who: "claude", at: noon)
    }
    let dismissal = try #require(read)
    return { tx in try #require(try tx.carryOut([dismissal], at: noon).moved == 0) }
  },
]

/// What holds the writer touches the rows of the one thing that it writes, by their keys: beside four times as much of everything that is
/// kept it takes no step more. The few are more than `maxReleasesRead`, which is what a registration and a mark read of the releases.
@Test(arguments: writes, ReleasesNamed.allCases)
private func aWriteCostsNoMoreBesideMoreThatIsKept(write: CountedWrite, releases: ReleasesNamed)
  async throws
{
  async let few = write.steps(beside: maxReleasesRead + 50, releases: releases)
  async let many = write.steps(beside: 4 * (maxReleasesRead + 50), releases: releases)
  let steps = try await (few: few, many: many)
  print(
    "\(write.testDescription), releases \(releases): \(steps.few) steps beside few, \(steps.many) beside many"
  )
  #expect(steps.many <= steps.few)
}

/// An awaited run that was followed is written by its own row and the run that followed it, beside however many names the service has: most
/// are followed, and a page of a look writes many.
@Test func aRunThatWasFollowedIsWrittenBesideAnyNumberOfNames() async throws {
  func steps(besideNames count: Int) async throws -> Int {
    try await withShop(keeping: 10) { shop in
      let store = shop.store
      let run = try await store.write { tx in
        for number in 0..<count {
          _ = try tx.runName("name \(number)", kind: .flow, of: shop.api.id)
        }
        // the shop's `order` ran at the times that were kept, all with the subject that is asked
        try tx.db.execute("UPDATE runs SET subject = 'order:1'")
        let paid = try tx.runName("paid", kind: .flow, of: shop.api.id)
        try tx.db.execute(
          """
          INSERT INTO awaited (name_id, release_id, flow, subject, at, within_seconds, due_at)
          VALUES (\(paid.rawValue), \(shop.release.rawValue), 'order', 'order:1', \(noon.adding(-anHour).rawValue), 60, \(noon.rawValue))
          """)
        return try #require(try tx.read.awaitedRuns(dueAt: noon, after: nil, limit: 1).first)
      }
      let judged = try await store.read { tx in try tx.judge(run, at: noon) }
      try #require(judged.cameTo == .throughWith)
      let ran = try await statementsThatRan(on: store.database) {
        try await store.write { tx in try #require(try tx.carryOut([judged], at: noon).moved == 0) }
      }
      return ran.reduce(0) { $0 + $1.steps }
    }
  }
  let few = try await steps(besideNames: 1)
  let many = try await steps(besideNames: maxRunNames - 10)
  print("a run that was followed: \(few) steps beside few names, \(many) beside many")
  #expect(many <= few)
}

/// In which releases the groups of a transaction are opened.
enum OpenedIn: String, CaseIterable {
  case oneRelease
  /// Each in one of its own, which a call named since.
  case oneEach
  /// Each in one of its own, which no call named in the days that a share is asked of.
  case oneEachNotNamedLately
}

/// A batch, a write of what a look judged and a page of a look that open many problems read what these are shares of once: the runs of all the
/// service's names. Of a release that the read did not come to, its own runs alone are read.
@Test(arguments: [1, 40], OpenedIn.allCases)
func whatNewProblemsAreSharesOfIsReadOnceATransaction(opened: Int, in openedIn: OpenedIn)
  async throws
{
  try await withShop(keeping: 10) { shop in
    let store = shop.store
    let groups = try await shop.groups(opened)
    let met = try await store.write { tx in
      var durations = RunDurations()
      durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
      // the service has nearly all the names that one may have
      for number in 3..<maxRunNames {
        let name = try tx.runName("name \(number)", kind: .flow, of: shop.api.id)
        let end = try tx.runEnd(of: name, part: "", outcome: .ok, word: "")
        try tx.addRuns(durations, of: end, release: shop.release, hour: noon.hour)
      }
      guard openedIn != .oneRelease else {
        return groups.map { (group: $0, release: shop.release) }
      }
      let end = try tx.runEnd(
        of: tx.runName("name 3", kind: .flow, of: shop.api.id), part: "", outcome: .ok, word: "")
      let day = ArrivalDay(service: shop.api.id, sender: .server, at: noon)
      let namedAt = openedIn == .oneEach ? noon : noon.adding(-Int64(daysOfARise + 1) * 24 * anHour)
      return try groups.enumerated().map { number, group in
        let release = try tx.ensureRelease(
          service: shop.api.id, version: "own \(number)", build: "", at: namedAt)
        for _ in 0..<4 { try tx.addRuns(durations, of: end, release: release, hour: noon.hour) }
        try #require(try tx.countEvents(1, in: group, release: release, at: noon, on: day))
        return (group, release)
      }
    }
    try await shop.failures(opened)
    let ofABatch = try await statementsThatRan(on: store.database) {
      try await store.write { tx in
        var wholes = WholesReadOnce(at: noon)
        for (group, release) in met {
          let told = try tx.met(group, in: release, trace: nil, reading: &wholes)
          try #require(told.count == 1)
        }
      }
    }
    for (group, release) in met where openedIn != .oneRelease {
      let problem = try await store.read { tx in try tx.problem(of: .group(group), in: shop.project)
      }
      guard case .error(let first)? = problem?.facts else {
        Issue.record(
          "wanted a problem of an error of the release \(release): \(String(describing: problem))")
        continue
      }
      #expect(first.share == Share(1, of: 4))
    }
    // of the requests, of which there are none, and then of all the runs
    let ofAllReleases = ofABatch.filter { $0.sql.contains("SUM(runs)") }.reduce(0) { $0 + $1.runs }
    #expect(ofAllReleases == (openedIn == .oneEachNotNamedLately ? 2 + 2 * opened : 2))
    let ofALook = try await statementsThatRan(on: store.database) {
      try await store.write { tx in
        let looked = try tx.lookAtRuns(at: aDayLater)
        try #require(looked.problems.count == opened)
      }
    }
    let readsOfALook = ofALook.filter { $0.sql.contains("SUM(runs)") }.map(\.runs)
    #expect(readsOfALook == [1])
    let steps = ofABatch.reduce(0) { $0 + $1.steps }
    print(
      "\(opened) opened, \(openedIn): \(steps) steps of a batch, \(ofALook.reduce(0) { $0 + $1.steps }) of a look"
    )
  }
}

/// Of more live releases than are read, a share is asked of those that were named last, whichever was first named earlier.
@Test func ofTooManyReleasesThoseNamedLastAreAsked() async throws {
  try await withShop(keeping: maxReleasesRead) { shop in
    let asked = try await shop.store.write { tx in
      // the one that was first named before all others is named again on the last day
      try tx.db.execute(
        "UPDATE releases SET seen_day = seen_day + 1 WHERE id = \(shop.release.rawValue)")
      return try tx.read.liveReleases(of: shop.api.id, namedSince: 0).map(\.id.rawValue)
    }
    let all = try await shop.store.read { tx in
      try tx.db.values("SELECT id FROM releases ORDER BY id") as [Int64]
    }
    try #require(all.count == maxReleasesRead + 1)
    // the first of the kept ones was named the most days ago
    let wanted = [shop.release.rawValue] + all.dropFirst(2)
    #expect(asked == wanted)
  }
}

/// A release whose counts are read alone is held against what the service's others are: requests, where any of them answered one.
@Test(arguments: [RunKind.request, .flow])
func aReleaseReadAloneIsAShareOfWhatTheOthersAre(othersRan: RunKind) async throws {
  try await withShop(keeping: 10) { shop in
    let groups = try await shop.groups(2)
    let facts = try await shop.store.write { tx in
      var durations = RunDurations()
      durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
      func ran(_ times: Int, _ kind: RunKind, in release: ReleaseID) throws {
        let name = try tx.runName("a \(kind)", kind: kind, of: shop.api.id)
        let end = try tx.runEnd(of: name, part: "", outcome: .ok, word: "")
        for _ in 0..<times { try tx.addRuns(durations, of: end, release: release, hour: noon.hour) }
      }
      let alone = try tx.ensureRelease(
        service: shop.api.id, version: "alone", build: "",
        at: noon.adding(-Int64(daysOfARise + 1) * 24 * anHour))
      if othersRan == .request { try ran(3, .request, in: shop.release) }
      try ran(4, othersRan == .request ? .flow : .request, in: alone)
      try #require(
        try tx.countEvents(
          1, in: groups[1], release: alone, at: noon,
          on: ArrivalDay(service: shop.api.id, sender: .server, at: noon)))
      var wholes = WholesReadOnce(at: noon)
      return try zip(groups, [shop.release, alone]).map { group, release in
        _ = try tx.met(group, in: release, trace: nil, reading: &wholes)
        return try tx.read.problem(of: .group(group), in: shop.project)?.facts
      }
    }
    guard case .error(let first)? = facts[0], case .error(let second)? = facts[1] else {
      Issue.record("wanted two problems of errors: \(facts)")
      return
    }
    // the shop's release ran a flow ten times
    #expect(first.share == Share(1, of: othersRan == .request ? 3 : 10))
    #expect(second.share == Share(1, of: othersRan == .request ? 0 : 4))
    // of the release before it that met the group too, whose runs are none of requests
    #expect(second.before == Share(1, of: othersRan == .request ? 3 : 0))
  }
}

/// A registration goes through each fix that a release which it lists the newest commit of holds, and writes a row for each of those that a problem is
/// marked with now: that is what it costs, and each costs the same, however many there are.
@Test func aRegistrationCostsNoMoreForAFixBesideMoreThatItHolds() async throws {
  func steps(holding fixes: Int) async throws -> Int {
    try await withShop(keeping: fixes) { shop in
      try await shop.store.write { tx in
        let holder = try tx.register(
          service: shop.api.id, version: "before", build: "", commits: [sha(3)], at: noon)
        try tx.db.execute(
          """
          INSERT INTO fixes (service_id, commit_sha) SELECT service_id, \(sql: commitOfTheFix) FROM problems WHERE mark IS NOT NULL
          ON CONFLICT DO NOTHING
          """)
        try tx.db.execute(
          """
          INSERT INTO fixes (service_id, commit_sha) SELECT \(shop.api.id.rawValue), printf('%040x', 4000000 + value)
          FROM json_each(\(try storedJSON(Array(1...fixes))))
          """)
        try tx.db.execute(
          """
          INSERT INTO fix_releases (fix_id, release_id) SELECT id, \(holder.rawValue) FROM fixes WHERE true ON CONFLICT DO NOTHING
          """)
      }
      let ran = try await statementsThatRan(on: shop.store.database) {
        try await shop.store.write { tx in
          let new = try tx.register(
            service: shop.api.id, version: "after", build: "", commits: [sha(4), sha(3)], at: noon)
          let held: Int? = try tx.db.value(
            "SELECT COUNT(*) FROM fix_releases WHERE release_id = \(new.rawValue)")
          try #require(held == fixes + 1)
        }
      }
      return ran.filter { $0.sql.contains("INTO fix_releases") }.reduce(0) { $0 + $1.steps }
    }
  }
  let (few, many) = (try await steps(holding: 300), try await steps(holding: 3_000))
  print(
    "a registration: \(few) steps to hold 300 fixes beside 300 that nobody is marked with, \(many) for 3,000 of each"
  )
  #expect(many <= 10 * few)
}

/// Which releases hold a commit stays known as the mark with it goes, and is no answer for a problem that is marked with none or with another.
@Test func aProblemIsAskedOfTheFixAloneThatItIsMarkedWith() async throws {
  try await withShop(keeping: 10) { shop in
    try await shop.store.write { tx in
      let problem = try #require(try tx.read.problem(shop.open))
      let holder = try tx.register(
        service: shop.api.id, version: "with it", build: "", commits: [sha(3)], at: noon)
      func mark(_ commit: CommitSHA) throws {
        try tx.markFixed(problem, by: commit, who: "claude", at: noon)
      }
      func isHeld() throws -> Bool { try tx.read.holdsTheFix(holder, of: shop.open) }
      try mark(sha(3))
      #expect(try isHeld())
      try tx.reopen(problem, who: "claude", at: noon)
      #expect(try !isHeld())
      try mark(sha(4))
      #expect(try !isHeld())
      try mark(sha(3))
      #expect(try isHeld())
      // nobody is marked with it as the next release is registered, which the mark after that finds
      try tx.reopen(problem, who: "claude", at: noon)
      let later = try tx.register(
        service: shop.api.id, version: "later", build: "", commits: [sha(5), sha(3)], at: noon)
      func rows() throws -> Int? {
        try tx.db.value("SELECT COUNT(*) FROM fix_releases WHERE release_id = \(later.rawValue)")
      }
      #expect(try rows() == 0)
      try mark(sha(3))
      #expect(try rows() == 1)
      #expect(try tx.read.holdsTheFix(later, of: shop.open))
    }
  }
}

/// A release that is registered again holds what its commits say: all that it held where they go on from those it had, though they no longer reach
/// back to the fix, and nothing of it where they are of another line.
@Test func aReleaseRegisteredAgainHoldsTheFixesOfItsCommits() async throws {
  try await withShop(keeping: 10) { shop in
    try await shop.store.write { tx in
      func register(_ commits: [CommitSHA]) throws -> ReleaseID {
        try tx.register(
          service: shop.api.id, version: "again", build: "", commits: commits, at: noon)
      }
      let problem = try #require(try tx.read.problem(shop.open))
      let release = try register([sha(3), sha(9)])
      try tx.markFixed(problem, by: sha(3), who: "claude", at: noon)
      #expect(try tx.read.holdsTheFix(release, of: shop.open))
      _ = try register([sha(5), sha(3)])
      _ = try register([sha(6), sha(5)])
      #expect(try tx.read.holdsTheFix(release, of: shop.open))
      _ = try register([sha(7), sha(9)])
      #expect(try !tx.read.holdsTheFix(release, of: shop.open))
      try tx.markFixed(problem, by: sha(3), who: "claude", at: noon)
      #expect(try !tx.read.holdsTheFix(release, of: shop.open))
    }
  }
}

extension KeptShop {
  /// `count` runs of `order` at noon, of one subject, that a flow was to follow within a minute.
  func awaited(_ count: Int, followedBy follower: String, subject: String) async throws
    -> [AwaitedRun]
  {
    try await store.write { tx in
      let order = try tx.runName("order", kind: .flow, of: api.id)
      try tx.db.execute(
        """
        INSERT INTO awaited (name_id, release_id, flow, subject, at, within_seconds, due_at)
        SELECT \(order.rawValue), \(release.rawValue), \(follower), \(subject), \(noon.rawValue), 60, \(noon.rawValue)
        FROM json_each(\(try storedJSON(Array(1...count))))
        """)
      return try tx.read.awaitedRuns(dueAt: noon, after: nil, limit: count)
    }
  }

  /// A page of runs as a look a day later judges them, all of which come to `wanted`.
  func judgedPage(
    followedBy follower: String, subject: String, at now: Timestamp = aDayLater,
    comeTo wanted: @Sendable (AwaitedRunIs) -> Bool
  ) async throws -> [JudgedRun] {
    let runs = try await awaited(100, followedBy: follower, subject: subject)
    let judged = try await store.read { tx in try runs.map { try tx.judge($0, at: now) } }
    try #require(judged.count == 100)
    try #require(judged.allSatisfy { wanted($0.cameTo) })
    return judged
  }
}

/// Whether a run was followed is asked of the ends that the follower came to in production: those that debug builds alone made, as many as a name can
/// have, cost the write of a page nothing.
@Test func aRunThatNothingFollowedIsWrittenBesideAnyNumberOfADebugBuildsEnds() async throws {
  func ran(besideEnds count: Int) async throws -> (all: Int, asked: StatementThatRan) {
    try await withShop(keeping: 10) { shop in
      try await shop.store.write { tx in
        let receipt = try tx.runName("receipt", kind: .flow, of: shop.api.id)
        _ = try tx.runEnd(of: receipt, part: "", outcome: .ok, word: "")
        try tx.db.execute(
          """
          INSERT INTO run_ends (name_id, part, outcome, word, counts) SELECT \(receipt.rawValue), 'part ' || (value % \(maxPartsPerName)),
          \(RunOutcome.ok.rawValue), 'word ' || (value / \(maxPartsPerName)), 0 FROM json_each(\(try storedJSON(Array(0..<count))))
          """)
      }
      try await shop.lose("lost", next: "next")
      let judged = try await shop.judgedPage(followedBy: "receipt", subject: "order:1") {
        $0 == .notFollowed
      }
      let ran = try await statementsThatRan(on: shop.store.database) {
        try await shop.store.write { tx in
          try #require(try tx.carryOut(judged, at: aDayLater).moved == 0)
        }
      }
      let asked = try #require(ran.first { $0.sql.contains("INDEXED BY runs_by_subject") })
      return (ran.reduce(0) { $0 + $1.steps }, asked)
    }
  }
  async let without = ran(besideEnds: 0)
  async let with = ran(besideEnds: maxPartsPerName * maxWordsPerName)
  let (few, many) = try await (without, with)
  print(
    "a page of runs that nothing followed: \(few.all) steps beside no end of a debug build, \(many.all) beside many; whether one was followed: \(few.asked.steps) and \(many.asked.steps), by \(try many.asked.plan)"
  )
  #expect(many.all <= few.all)
}
