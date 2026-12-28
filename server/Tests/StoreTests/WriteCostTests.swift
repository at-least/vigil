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

/// A server with so many of each thing that is kept: releases, 25 of a day, marked problems, absences, processes, runs, and hours of counts.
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

  init(_ store: Store, keeping kept: Int) async throws {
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
        SELECT \(api.id.rawValue), 'kept ' || value, '', \(noon.day) - value / 25, \(noon.day) - value / 25, \(noon.rawValue), \(noon.rawValue),
        json_array(printf('%040x', 1000000 + value)) FROM json_each(\(numbers))
        """)
      try tx.db.execute(
        """
        INSERT INTO absences (project_id, from_at, to_at) SELECT CASE WHEN value % 2 THEN \(project.rawValue) END,
        \(noon.rawValue) + (value + 20) * 60000000, \(noon.rawValue) + (value + 20) * 60000000 + 1000 FROM json_each(\(numbers))
        """)
      try tx.db.execute(
        """
        INSERT INTO instances (service_id, instance, host, release_id, started_at, last_at, stopped_at, counts)
        SELECT \(api.id.rawValue), 'kept ' || value, 'web-1', \(release.rawValue), \(noon.rawValue) + (value + 20) * 60000000,
        \(noon.rawValue) + (value + 20) * 60000000 + 1000, \(noon.rawValue) + (value + 20) * 60000000 + 1000, 1 FROM json_each(\(numbers))
        """)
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
  keeping kept: Int, _ body: @Sendable (KeptShop) async throws -> Answer
) async throws -> Answer {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let answer = try await body(try await KeptShop(store, keeping: kept))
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
  fileprivate func steps(beside kept: Int) async throws -> Int {
    try await withShop(keeping: kept) { shop in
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
          "SELECT release_id FROM problem_fix_releases WHERE release_id = \(made.rawValue)")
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
    return { tx in _ = try #require(try tx.carryOut(lost[0], of: shop.api, at: aDayLater)) }
  },
  CountedWrite("the hour's look's of a process that is silent") { shop in
    try await shop.lose("lost", next: nil)
    let lost = try await shop.store.read { tx in
      try tx.silentProcesses(of: shop.api, after: nil, limit: 100, at: aDayLater).lost
    }
    try #require(lost.count == 1)
    return { tx in _ = try #require(try tx.carryOut(lost[0], of: shop.api, at: aDayLater)) }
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
        "INSERT INTO problem_fix_releases (problem_id, release_id) SELECT \(told.rawValue), id FROM releases ORDER BY id DESC LIMIT 50"
      )
      // which went live before the last process was heard no more
      try tx.db.execute("UPDATE releases SET live_at = \(noon.adding(-anHour).rawValue)")
      return flow
    }
    let read = try await shop.store.read { tx in
      try tx.silence(of: flow, of: shop.api, at: aDayLater)
    }
    let silent = try #require(read)
    return { tx in
      let told = try tx.tell(of: silent, of: shop.api, at: aDayLater)
      try #require(told?.what == .back)
    }
  },
  CountedWrite("the hour's look's of a run that nothing followed") { shop in
    let run = try await shop.store.write { tx in
      let order = try tx.runName("order", kind: .flow, of: shop.api.id)
      _ = try tx.runEnd(
        of: tx.runName("receipt", kind: .flow, of: shop.api.id), part: "", outcome: .ok, word: "")
      try tx.db.execute(
        """
        INSERT INTO awaited (name_id, release_id, flow, subject, at, within_seconds, due_at)
        VALUES (\(order.rawValue), \(shop.release.rawValue), 'receipt', 'order:1', \(noon.rawValue), 60, \(noon.rawValue))
        """)
      return try #require(try tx.read.awaitedRuns(dueAt: noon, limit: 1).first)
    }
    return { tx in _ = try #require(try tx.carryOut(.notFollowed, of: run, at: aDayLater)) }
  },
  CountedWrite("the hour's look's of a rise") { shop in
    let cause = try await shop.refusals("pay")
    return { tx in
      let told = try tx.found(
        cause, by: .more, title: SentText("pay"), of: shop.api, in: shop.release, at: noon
      ) { .more(.init(since: Share(9, of: 10), before: Share(1, of: 100))) }
      _ = try #require(told)
    }
  },
  CountedWrite("a batch's, or the hour's look's, of a new group of errors") { shop in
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
      let told = try tx.carryOut(Judgement(problem: problem, cameTo: .gone(measure)), at: noon)
      _ = try #require(told)
    }
  },
  CountedWrite("the hour's look's of a marked problem that is back") { shop in
    let problem = try await shop.marked()
    let facts = ProblemFacts.restarted(ProblemFacts.Restart(lastSign: noon, startedAt: noon))
    return { tx in
      let told = try tx.carryOut(
        Judgement(problem: problem, cameTo: .back(facts, in: shop.release)), at: noon)
      _ = try #require(told)
    }
  },
  CountedWrite("the hour's look's as it ends") { shop in
    try await shop.failures(1)
    return { tx in try tx.endHour(at: noon) }
  },
  CountedWrite("a dismissal") { shop in
    { tx in
      try tx.dismiss(shop.open, rate: Share(1, of: 2), reason: "r", who: "claude", at: noon)
    }
  },
]

/// What holds the writer touches the rows of the one thing that it writes, by their keys: beside four times as much of everything that is
/// kept it takes no step more. The few are more than `maxReleasesRead`, which is what a registration and a mark read of the releases.
@Test(arguments: writes)
private func aWriteCostsNoMoreBesideMoreThatIsKept(write: CountedWrite) async throws {
  async let few = write.steps(beside: maxReleasesRead + 50)
  async let many = write.steps(beside: 4 * (maxReleasesRead + 50))
  let steps = try await (few: few, many: many)
  print("\(write.testDescription): \(steps.few) steps beside few, \(steps.many) beside many")
  #expect(steps.many <= steps.few)
}

/// How often each statement ran that reads the counts of runs.
private func readsOfTheCounts(_ ran: [StatementThatRan]) -> [Int] {
  ran.filter { $0.sql.contains("SUM(runs)") }.map(\.runs)
}

/// A batch or a page of a look that opens many problems reads what they are shares of once: the runs of all the service's names, and those of one
/// name.
@Test(arguments: [1, 40])
func whatNewProblemsAreSharesOfIsReadOnceATransaction(opened: Int) async throws {
  try await withShop(keeping: 10) { shop in
    let store = shop.store
    // the service has nearly all the names that one may have
    try await store.write { tx in
      var durations = RunDurations()
      durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
      for number in 3..<maxRunNames {
        let name = try tx.runName("name \(number)", kind: .flow, of: shop.api.id)
        let end = try tx.runEnd(of: name, part: "", outcome: .ok, word: "")
        try tx.addRuns(durations, of: end, release: shop.release, hour: noon.hour)
      }
    }
    let groups = try await shop.groups(opened)
    try await shop.failures(opened)
    let ofABatch = try await statementsThatRan(on: store.database) {
      try await store.write { tx in
        var wholes = WholesReadOnce(at: noon)
        for group in groups {
          let told = try tx.met(group, in: shop.release, trace: nil, reading: &wholes)
          try #require(told.count == 1)
        }
      }
    }
    // of the requests, of which there are none, and then of all the runs
    #expect(readsOfTheCounts(ofABatch) == [1, 1])
    let ofALook = try await statementsThatRan(on: store.database) {
      try await store.write { tx in
        let looked = try tx.lookAtRuns(at: aDayLater)
        try #require(looked.problems.count == opened)
      }
    }
    #expect(readsOfTheCounts(ofALook) == [1])
    print(
      "\(opened) opened: \(ofABatch.reduce(0) { $0 + $1.steps }) steps of a batch, \(ofALook.reduce(0) { $0 + $1.steps }) of a look"
    )
  }
}

/// What comes between the two of a look: that it judged a process beside the writer, and that it writes what it judged.
private enum Between: CaseIterable {
  case nothing, itsOwnSign, oneInItsPlace, theSignOfAnother
}

/// That a process is silent is written only where it still is so as it is written, and else nothing is: the next look judges it anew.
@Test(arguments: Between.allCases)
private func aProcessThatWasJudgedIsToldOfWhereThatStillStands(between: Between) async throws {
  try await withShop(keeping: 1) { shop in
    // no other gave a sign after its last one
    _ = try await shop.store.write { tx in try tx.db.execute("DELETE FROM instances") }
    try await shop.lose("lost", next: nil)
    func silent() async throws -> [LostProcess] {
      try await shop.store.read { tx in
        try tx.silentProcesses(of: shop.api, after: nil, limit: 9, at: aDayLater).lost
      }
    }
    let lost = try #require(try await silent().first)
    try await shop.store.write { tx in
      func saw(_ instance: String, on host: String, from start: Timestamp) throws {
        try tx.sawInstance(
          instance, host: host, of: shop.api.id, release: shop.release, startedAt: start,
          stoppedAt: nil, counts: true, at: aDayLater)
      }
      switch between {
      case .nothing: break
      case .itsOwnSign: try saw("lost", on: "lost", from: noon.adding(-anHour))
      case .oneInItsPlace: try saw("next", on: "lost", from: noon.adding(1))
      case .theSignOfAnother: try saw("other", on: "other", from: noon.adding(-anHour))
      }
    }
    let told = try await shop.store.write { tx in
      try tx.carryOut(lost, of: shop.api, at: aDayLater)
    }
    #expect((told != nil) == (between == .nothing))
    let silences = try await shop.store.read { tx in
      try tx.db.values("SELECT from_at FROM silences") as [Int64]
    }
    #expect(silences == (between == .nothing ? [noon.rawValue] : []))
    // one that another served on beside is silent still, and the next look says so
    #expect(try await silent().count == (between == .theSignOfAnother ? 1 : 0))
  }
}
