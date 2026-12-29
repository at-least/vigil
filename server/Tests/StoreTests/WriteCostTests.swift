import Domain
import Foundation
import OneSQLite
import OneSQLiteTesting
import Testing
import VigilHarness

@testable import Store

private let noon = noonOfTheShop

/// What a page that is written has to come to, so that a case that wrote nothing does not pass.
private enum Written: Sendable {
  case news(Int)
  /// One problem is back.
  case back
  /// The basis of none has moved.
  case all
  case allWithNews

  func isMet(by came: (news: [ProblemNews], moved: Int)) -> Bool {
    switch self {
    case .news(let count): came.news.count == count
    case .back: came.news.map(\.what) == [.back]
    case .all: came.moved == 0
    case .allWithNews: came.moved == 0 && !came.news.isEmpty
    }
  }
}

/// A write of a look, a mark, a registration or a batch, which has the writer for as long as it takes.
private struct CountedWrite: Sendable {
  let name: String
  /// The type that conforms to `Judged`, where that is what it writes.
  let judged: String?
  /// What is read beside the writer or stands before it, and then the write.
  let prepare: @Sendable (KeptShop) async throws -> @Sendable (WriteTx) throws -> Void

  init(
    _ name: String,
    _ prepare: @escaping @Sendable (KeptShop) async throws -> @Sendable (WriteTx) throws -> Void
  ) {
    self.name = name
    judged = nil
    self.prepare = prepare
  }

  /// Writes what a look or a person judged beside the writer, one page at the most.
  init<One: Judged & Sendable>(
    _ name: String,
    comesTo wanted: Written,
    _ judge: @escaping @Sendable (KeptShop) async throws -> [One]
  ) {
    self.name = name
    judged = "\(One.self)"
    prepare = { shop in
      let judged = try await judge(shop)
      return { tx in try #require(wanted.isMet(by: try tx.carryOut(judged, at: aDayLater))) }
    }
  }

  /// What ran for it in the shop with so many of each thing that is kept.
  func ran(beside kept: Int, of shops: KeptShops) async throws -> [StatementThatRan] {
    try await shops.with(kept) { shop in
      let write = try await prepare(shop)
      return try await statementsThatRan(on: shop.store.database) {
        try await shop.store.write(write)
      }
    }
  }
}

/// Writes the page of the lost processes that a look finds.
private func lostOnes(_ name: String, _ which: LostOnes) -> CountedWrite {
  CountedWrite(name, comesTo: .news(LostOnes.aPage)) { shop in
    try await shop.lose(which)
    let lost = try await shop.store.read { tx in
      which.wereKilled
        ? try tx.killedProcesses(of: shop.api, after: nil, limit: LostOnes.aPage, at: aDayLater)
          .lost
        : try tx.silentProcesses(of: shop.api, after: nil, limit: LostOnes.aPage, at: aDayLater)
          .lost
    }
    try #require(lost.count == LostOnes.aPage)
    return lost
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
  lostOnes(
    "the minute's look's of a page of processes that were killed with nothing alive beside",
    .killedAlone),
  lostOnes(
    "the minute's look's of a page of processes that were killed beside others", .killedBesideOthers
  ),
  lostOnes(
    "the hour's look's of a page of processes that are silent with nothing alive beside",
    .silentAlone),
  lostOnes(
    "the hour's look's of a page of processes that are silent beside others", .silentBesideOthers),
  CountedWrite("the minute's look's as it begins") { shop in
    try await shop.haveLookedAtNext { tx in try shop.failures(1, in: tx) }
    let refused = [ServersNotHeard(project: "shop", time: Absence(from: noon, to: noon))]
    return { tx in
      let new = try tx.beginMinute(at: aDayLater, isTheFirst: false, refused: refused)
      try #require(new.count == 2)
    }
  },
  CountedWrite("the minute's look's of a run that failed") { shop in
    try await shop.haveLookedAtNext { tx in try shop.failures(1, in: tx) }
    return { tx in try #require(try tx.lookAtRuns(at: aDayLater).problems.count == 1) }
  },
  CountedWrite(
    "the hour's look's of a flow that is silent", comesTo: .back
  ) { shop in
    try await shop.lose("last")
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
      try tx.markFixed(
        try #require(try tx.read.problem(told)), by: shop.fix, who: "claude", at: noon)
      try shop.haveEveryRelease(holdTheFixOf: told, in: tx)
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
    return [silent]
  },
  CountedWrite(
    "the hour's look's of a page of runs that nothing followed",
    comesTo: .allWithNews
  ) { shop in
    let judged = try await shop.judgedPage(followedBy: "receipt", subject: "order:1") {
      $0 == .notFollowed
    }
    return judged
  },
  CountedWrite("the hour's look's of a page of runs that were followed", comesTo: .all) { shop in
    let judged = try await shop.judgedPage(followedBy: "receipt", subject: "order:2") {
      $0 == .throughWith
    }
    return judged
  },
  CountedWrite(
    "the hour's look's of a page of runs whose follower nothing names", comesTo: .all
  ) { shop in
    let judged = try await shop.judgedPage(followedBy: "nobody", subject: "order:1") {
      $0 == .throughWith
    }
    return judged
  },
  CountedWrite(
    "the hour's look's of a page of runs that are asked again", comesTo: .all
  ) { shop in
    // when no process has been heard for as long as the follower has
    let judged = try await shop.judgedPage(
      followedBy: "receipt", subject: "order:1", at: noon.adding(aSecond)
    ) {
      if case .toAskAgain = $0 { true } else { false }
    }
    return judged
  },
  CountedWrite("the hour's look's of a rise", comesTo: .news(1)) { shop in
    let cause = try await shop.refusals("pay")
    let rise = Rise(
      suspect: Suspect(
        cause: cause, title: SentText("pay"), service: shop.api,
        facts: .more(.init(since: Share(9, of: 10), before: Share(1, of: 100))),
        release: shop.release, chance: 0))
    return [rise]
  },
  CountedWrite(
    "the hour's look's of a group whose release went live", comesTo: .news(1)
  ) { shop in
    let group = try await shop.groups(1)[0]
    let toOpen = GroupToOpen(group: group, release: shop.release, project: shop.project)
    return [toOpen]
  },
  CountedWrite("a batch's of a new group of errors") { shop in
    let group = try await shop.groups(1)[0]
    return { tx in
      var wholes = WholesReadOnce(at: noon)
      let told = try tx.met(group, in: shop.release, trace: nil, reading: &wholes)
      try #require(told.count == 1)
    }
  },
  CountedWrite(
    "the hour's look's of a marked problem that is gone", comesTo: .news(1)
  ) { shop in
    let problem = try await shop.marked()
    let measure = FixMeasure(
      since: Share(0, of: 9), during: Share(1, of: 2), before: Share(0, of: 9))
    return [Judgement(problem: problem, cameTo: .gone(measure))]
  },
  CountedWrite(
    "the hour's look's of a marked problem that is back", comesTo: .news(1)
  ) { shop in
    let problem = try await shop.marked()
    let facts = ProblemFacts.restarted(ProblemFacts.Restart(lastSign: noon, startedAt: noon))
    return [Judgement(problem: problem, cameTo: .back(facts, in: shop.release))]
  },
  CountedWrite("the minute's look's of a run that is refused too often") { shop in
    try await shop.haveLookedAtNext { tx in
      try shop.run("pay", .refused, word: "full", times: 5, in: tx)
    }
    return { tx in
      try #require(try tx.lookAtRuns(at: aDayLater).problems.map(\.rule).contains(.repeated))
    }
  },
  CountedWrite("the minute's look's of a run that another is to follow") { shop in
    try await shop.haveLookedAtNext { tx in try shop.run("order", .ok, in: tx) }
    return { tx in
      try #require(try tx.lookAtRuns(at: aDayLater).flows == 1)
      try #require(try tx.read.awaitedRuns(dueAt: aDayLater, after: nil, limit: 2).count == 1)
    }
  },
  CountedWrite("a batch's sign of a process that is new") { shop in
    { tx in try shop.sign(of: "new", startedAt: noon, in: tx) }
  },
  CountedWrite("a batch's sign of a process that is known") { shop in
    try await shop.lose("known")
    return { tx in try shop.sign(of: "known", startedAt: noon.adding(-anHour), in: tx) }
  },
  CountedWrite("a batch's sign of a process whose start is given as a thousand years ago") { shop in
    { tx in try shop.sign(of: "old", startedAt: noon.adding(-1000 * 8766 * anHour), in: tx) }
  },
  CountedWrite("the hour's look's as it ends") { shop in
    try await shop.haveLookedAtNext { tx in try shop.failures(1, in: tx) }
    return { tx in try tx.endHour(at: noon) }
  },
  CountedWrite("a dismissal", comesTo: .all) { shop in
    try await shop.dismissal()
  },
  CountedWrite("a dismissal of a problem that is marked fixed", comesTo: .all) {
    shop in
    _ = try await shop.marked()
    return try await shop.dismissal()
  },
  CountedWrite("a reopening of a problem that is marked fixed") { shop in
    let problem = try await shop.marked()
    return { tx in try tx.reopen(problem, who: "claude", at: noon) }
  },
  CountedWrite("a mark of a problem that is marked fixed") { shop in
    let problem = try await shop.marked()
    return { tx in try tx.markFixed(problem, by: sha(1_000_001), who: "claude", at: noon) }
  },
]

extension KeptShop {
  fileprivate func dismissal() async throws -> [Dismissal] {
    let read = try await store.read { tx in
      try tx.dismissal(of: open, reason: "r", who: "claude", at: noon)
    }
    return [try #require(read)]
  }
}

/// What holds the writer touches the rows of the one thing or the one page that it writes, by their keys: beside ten times as much of everything
/// that is kept, wherever it stands towards what is judged, no statement of it takes a step more or runs once more. The few are more than
/// `maxReleasesRead`, which is what a registration and a mark read of the releases. A new write is a new case of `writes`.
@Test(arguments: ReleasesNamed.allCases)
func aWriteCostsNoMoreBesideMoreThatIsKept(releases: ReleasesNamed) async throws {
  try await withFolder { folder in
    let shops = try await KeptShops(in: folder, releases: releases)
    for write in writes {
      async let besideFew = write.ran(beside: KeptShops.few, of: shops)
      async let besideMany = write.ran(beside: KeptShops.many, of: shops)
      let (few, many) = try await (besideFew, besideMany)
      print(
        "\(write.name), releases \(releases): \(few.reduce(0) { $0 + $1.steps }) steps beside few, \(many.reduce(0) { $0 + $1.steps }) beside many"
      )
      for grown in try GrownStatement.among(few: few, many: many) {
        Issue.record("\(write.name), releases \(releases), grows by \(grown)")
      }
      for statement in many {
        for one in growBesideTheWriter where asExcused(statement.sql).contains(one.words) {
          Issue.record(
            "\(write.name) runs what growBesideTheWriter has beside the writer alone: \(one.words)")
        }
      }
    }
  }
}

/// Each type that a look or a person judges has a write above.
@Test func eachTypeThatIsJudgedHasAWriteThatIsCounted() throws {
  let sources = URL(filePath: #filePath).appending(path: "../../../Sources/Store").standardized
  let types = try FileManager.default.contentsOfDirectory(
    at: sources, includingPropertiesForKeys: nil
  )
  .flatMap { file in
    try String(contentsOf: file, encoding: .utf8).matches(of: /extension (\w+): Judged\b/).map {
      String($0.output.1)
    }
  }
  print("judged: \(Set(types).sorted())")
  #expect(Set(types) == Set(writes.compactMap(\.judged)))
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
      let judged = try await shop.judgedPage(followedBy: "receipt", subject: "order:1") {
        $0 == .notFollowed
      }
      let ran = try await statementsThatRan(on: shop.store.database) {
        try await shop.store.write { tx in
          try #require(try tx.carryOut(judged, at: aDayLater).moved == 0)
        }
      }
      let first = ran.first { $0.sql.contains("INDEXED BY runs_by_subject") }
      let asked = try #require(first)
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
      // the service has nearly all the names that one may have
      for number in 3..<maxRunNames {
        let name = try tx.runName("name \(number)", kind: .flow, of: shop.api.id)
        let end = try tx.runEnd(of: name, part: "", outcome: .ok, word: "")
        try tx.addRuns(oneRun, of: end, release: shop.release, hour: noon.hour)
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
        for _ in 0..<4 { try tx.addRuns(oneRun, of: end, release: release, hour: noon.hour) }
        try #require(try tx.countEvents(1, in: group, release: release, at: noon, on: day))
        return (group, release)
      }
    }
    try await shop.haveLookedAtNext { tx in try shop.failures(opened, in: tx) }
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
      func ran(_ times: Int, _ kind: RunKind, in release: ReleaseID) throws {
        let name = try tx.runName("a \(kind)", kind: kind, of: shop.api.id)
        let end = try tx.runEnd(of: name, part: "", outcome: .ok, word: "")
        for _ in 0..<times { try tx.addRuns(oneRun, of: end, release: release, hour: noon.hour) }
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
