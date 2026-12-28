import Domain
import Foundation
import OneSQLite
import Testing

@testable import Store

// What stays for a problem, what goes with one, and that no statement of the looks and the marks reads a whole table.

private let day: Int64 = 86_400_000_000
private let hour: Int64 = 3_600_000_000
/// Noon of a day, UTC.
private let noon = Timestamp(rawValue: 20_500 * day + day / 2)

private struct Shop {
  let project: ProjectID
  let app: StoredService
  let api: StoredService
  /// Live: the app's is registered, and three installs launched it.
  let ofApp: ReleaseID
  let ofServer: ReleaseID

  init(_ tx: WriteTx) throws {
    project = try #require(try tx.insertProject(slug: "shop"))
    app = try tx.ensureService(project: project, name: "ios")
    api = try tx.ensureService(project: project, name: "api")
    ofApp = try tx.register(service: app.id, version: "1", build: "1", commits: [], at: noon)
    for install in ["a", "b", "c"] { try tx.launched(ofApp, by: install, at: noon) }
    ofServer = try tx.ensureRelease(service: api.id, version: "c1", build: "", at: noon)
  }

  func crash(
    _ tx: WriteTx, _ title: String, at time: Timestamp = noon, in release: ReleaseID? = nil
  ) throws -> GroupID {
    let day = ArrivalDay(service: app.id, sender: .app, at: time)
    let release = release ?? ofApp
    let group = try #require(
      try tx.group(
        fingerprint: title, title: title, outcome: .crash, isAWarning: false, release: release,
        on: day))
    _ = try tx.countEvents(1, in: group, release: release, at: time, on: day)
    var wholes = WholesReadOnce(at: time)
    _ = try tx.met(group, in: release, trace: nil, reading: &wholes)
    return group
  }

  /// A run of the app's that was refused, as counted, and a problem of its end.
  func refusal(_ tx: WriteTx, _ name: String, at time: Timestamp = noon) throws -> RunNameID {
    let id = try tx.runName(name, kind: .flow, of: app.id)
    let end = try tx.runEnd(of: id, part: "", outcome: .refused, word: "full")
    var durations = RunDurations()
    durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
    try tx.addRuns(durations, of: end, release: ofApp, hour: time.hour)
    _ = try tx.found(
      .end(id, .refused, word: SentText("full")), by: .more, title: SentText(name), of: app,
      in: ofApp,
      at: time
    ) { .more(.init(since: Share(1, of: 1), before: Share(0, of: 1))) }
    return id
  }
}

extension Store {
  /// A whole sweep at `time`, in pages of so many rows.
  fileprivate func sweep(at time: Timestamp, rows: Int) async throws -> Swept {
    var swept = Swept()
    var place: SweepPlace? = .start
    for _ in 0..<2_000 {
      if let from = place {
        let page = try await write { tx in
          try tx.sweepRunsPage(Keeping(at: time), from: from, rows: rows)
        }
        place = page?.next
        if let page { swept += page.swept }
      } else {
        let page = try await write { tx in
          try tx.sweepReportsPage(before: Keeping(at: time).runsBefore, rows: rows)
        }
        guard let page else { return swept }
        swept += page
      }
    }
    Issue.record("the sweep has not ended after 2,000 pages")
    return swept
  }

  fileprivate func titles(of project: ProjectID) async throws -> [String] {
    try await read { tx in
      try tx.problems(of: project, after: nil, limit: 100).map(\.title.rawValue)
    }
  }
}

/// An app's problem goes with its log once nothing of it was met for the kept days, as whoever has a copy of the app makes any number.
/// One that is met still, that somebody wrote to, or that is a server's stays, and with it its group and its name, however long nothing was met.
@Test(arguments: [1, 2, 1_000]) func whatAnAppMadeUpGoesAndWhatSomebodyMarkedStays(rows: Int)
  async throws
{
  try await withStore { store, _ in
    let shop = try await store.write { tx in
      let shop = try Shop(tx)
      for title in ["made up", "met still", "noted"] { _ = try shop.crash(tx, title) }
      for name in ["made up op", "op met still", "op noted"] { _ = try shop.refusal(tx, name) }
      // each call names its release
      _ = try tx.ensureRelease(
        service: shop.app.id, version: "1", build: "1", at: noon.adding(10 * day))
      _ = try shop.crash(tx, "met still", at: noon.adding(10 * day))
      _ = try shop.refusal(tx, "op met still", at: noon.adding(10 * day))
      _ = try tx.found(
        .silent(shop.api.id, host: SentText("web-1")), by: .silent, title: SentText("web-1"),
        of: shop.api,
        in: shop.ofServer, at: noon
      ) { .silentProcess(.init(lastSign: noon)) }
      for problem in try tx.read.problems(of: shop.project, after: nil, limit: 100)
      where problem.title.rawValue.hasSuffix("noted") {
        try tx.note("a stranger's?", on: problem.id, who: "claude", at: noon)
      }
      return shop
    }
    let all = ["made up", "met still", "noted", "made up op", "op met still", "op noted", "web-1"]
    #expect(try await store.titles(of: shop.project) == all)
    let onTheDay = try await store.sweep(at: noon.adding(Int64(keptDays) * day), rows: rows)
    #expect(onTheDay.problems == 0, "met on a day that is kept")
    let later = try await store.sweep(at: noon.adding(Int64(keptDays + 1) * day), rows: rows)
    #expect(later.problems == 2)
    #expect(
      try await store.titles(of: shop.project) == [
        "met still", "noted", "op met still", "op noted", "web-1",
      ])
    // two years on no count is left, nor the groups and the names of what went
    let end = try await store.sweep(at: noon.adding(2 * Int64(countedDays) * day), rows: rows)
    #expect(end.problems == 2)
    #expect(try await store.titles(of: shop.project) == ["noted", "op noted", "web-1"])
    #expect(try await store.storedRows("groups", ["title"]) == [["TEXT noted"]])
    #expect(try await store.storedRows("run_names", ["name"]) == [["TEXT op noted"]])
    let logged = try await store.storedValues(
      ["n"], "SELECT COUNT(DISTINCT problem_id) AS n FROM problem_log")
    #expect(logged == [["INTEGER 3"]], "the log of one that is gone")
  }
}

/// A group first met in a release that nobody registered, which goes, is of the release of its problem once no count says where else it was met.
@Test func aGroupOfAProblemOutlivesTheReleaseThatMetItFirst() async throws {
  try await withStore { store, _ in
    let (shop, group) = try await store.write { tx in
      let shop = try Shop(tx)
      let strange = try tx.ensureRelease(
        service: shop.app.id, version: "strange", build: "1", at: noon)
      _ = try shop.crash(tx, "gone", in: strange)
      let group = try shop.crash(tx, "gone")
      try tx.note("ours", on: ProblemID(rawValue: 1), who: "claude", at: noon)
      // the counts of a year ago went, and the copy of the strange release called until lately
      try tx.db.execute(
        ofATest("DELETE FROM group_hours WHERE release_id = \(shop.ofApp.rawValue)"))
      return (shop, group)
    }
    let swept = try await store.sweep(at: noon.adding(Int64(keptDays + 1) * day), rows: 1_000)
    #expect(swept.releases == 1)
    let left = try await store.storedRows("groups", ["id", "first_release_id"])
    #expect(left == [["INTEGER \(group.rawValue)", "INTEGER \(shop.ofApp.rawValue)"]])
  }
}

/// A problem whose group or name is gone all the same is read as any other, and its share is of nothing.
@Test func aProblemOfWhatIsGoneIsReadAllTheSame() async throws {
  try await withStore { store, _ in
    let shop = try await store.write { tx in
      let shop = try Shop(tx)
      _ = try shop.crash(tx, "gone")
      _ = try shop.refusal(tx, "op")
      try tx.db.execute(ofATest("DELETE FROM groups"))
      try tx.db.execute(ofATest("DELETE FROM run_names"))
      return shop
    }
    try await store.write { tx in
      let problems = try tx.read.problems(of: shop.project, after: nil, limit: 9)
      #expect(problems.map(\.title.rawValue) == ["gone", "op"])
      let commit = CommitSHA(rawValue: String(repeating: "a", count: 40))
      _ = try tx.register(
        service: shop.app.id, version: "2", build: "1", commits: [commit], at: noon)
      for problem in problems {
        #expect(try tx.read.changes(of: problem.id, limit: 9).count == 1)
        let shares = try tx.read.sharesOfAProblem(problem, days: keptDays, at: noon)
        let events = shares.reduce(0) { $0 + $1.share.count }
        #expect(events == 0)
        try tx.markFixed(problem, by: commit, who: "claude", at: noon)
        #expect(try tx.read.judge(problem.id, asking: 1, at: noon) == nil)
        try tx.dismiss(
          problem.id, rate: tx.read.rate(of: problem, at: noon), reason: "of nothing",
          who: "claude", at: noon)
        #expect(try tx.read.judge(problem.id, asking: 1, at: noon.adding(hour)) == nil)
      }
    }
    #expect(try await store.sweep(at: noon.adding(400 * day), rows: 2).problems == 0)
  }
}

/// A look asks of every name and group each hour, so what it asks, and what a mark does, reads by an index whatever there is beside it: `withStore`
/// refuses each statement here that would not.
@Test func theLooksAndTheMarksReadNoWholeTable() async throws {
  try await withStore { store, _ in
    let shop = try await store.write { tx in
      let shop = try Shop(tx)
      let later = try tx.ensureRelease(service: shop.api.id, version: "c2", build: "", at: noon)
      let pay = try tx.runName("pay", kind: .flow, of: shop.api.id)
      let ok = try tx.runEnd(of: pay, part: "", outcome: .ok, word: "")
      let refused = try tx.runEnd(of: pay, part: "", outcome: .refused, word: "full")
      let failed = try tx.runEnd(of: pay, part: "", outcome: .failed, word: "timeout")
      _ = try tx.beginMinute(at: noon, isTheFirst: true, refused: [])
      try tx.setRule(
        FlowRule(
          faults: [], repeatedAfter: 3, longestSilenceSeconds: 60,
          followedBy: [FollowRule(word: nil, flow: "ship", withinSeconds: 60)]),
        of: pay, saidByAProcessFrom: noon, at: noon.adding(-day))
      func add(
        _ count: Int, _ end: RunEndID, in release: ReleaseID, microseconds: Int64 = 5_000,
        subject: String? = nil
      ) throws {
        var durations = RunDurations()
        for _ in 0..<count {
          durations.add(microseconds: microseconds, databaseMicroseconds: 1, outsideMicroseconds: 1)
        }
        try tx.addRuns(durations, of: end, release: release, hour: noon.hour)
        for _ in 0..<min(count, 5) {
          var one = run(of: end, at: noon)
          one.subject = subject
          one.durationMicroseconds = microseconds
          _ = try tx.insertRun(one, of: shop.api.id, release: release, instance: "i")
        }
      }
      try add(300, ok, in: shop.ofServer, subject: "order")
      try add(300, ok, in: later, microseconds: 900_000)
      try add(200, refused, in: later)
      try add(1, failed, in: later)
      let day = ArrivalDay(service: shop.api.id, sender: .server, at: noon)
      let group = try #require(
        try tx.group(
          fingerprint: "w", title: "w", outcome: .loggedError, isAWarning: true,
          release: shop.ofServer, on: day))
      _ = try tx.countEvents(9, in: group, release: later, at: noon, on: day)
      // one that the next came after on its host, and one that none did
      for (instance, host, start, last) in [
        ("i", "web-1", -hour, 0), ("next", "web-1", minute, 20 * minute),
        ("lone", "web-2", -hour, 0),
      ] {
        try tx.sawInstance(
          instance, host: host, of: shop.api.id, release: shop.ofServer,
          startedAt: noon.adding(start),
          stoppedAt: nil, counts: true, at: noon.adding(last))
      }
      _ = try shop.crash(tx, "a crash")
      return shop
    }
    let commit = CommitSHA(rawValue: String(repeating: "b", count: 40))
    for hours in 0...2 {
      let now = noon.adding(Int64(hours) * hour + 20 * minute)
      let found = try await store.write { tx -> Set<Rule> in
        var news: [ProblemNews] = []
        for minutes in stride(from: -20, through: 0, by: 4) {
          let then = now.adding(Int64(minutes) * minute)
          _ = try tx.beginMinute(
            at: then, isTheFirst: false,
            refused: minutes == 0
              ? ["shop", nil].map {
                ServersNotHeard(project: $0, time: Absence(from: then, to: then))
              } : [])
          news += try tx.lookAtRuns(at: then).problems
        }
        for service in try tx.read.servers() {
          for lost in try tx.read.killedProcesses(of: service, after: nil, limit: 9, at: now).lost {
            news += try [tx.carryOut(lost, of: service, at: now)].compactMap(\.self)
          }
          for lost in try tx.read.silentProcesses(of: service, after: nil, limit: 9, at: now).lost {
            news += try [tx.carryOut(lost, of: service, at: now)].compactMap(\.self)
          }
          for flow in try tx.read.flowsWithALongestSilence(of: service.id) {
            guard let silent = try tx.read.silence(of: flow, of: service, at: now) else { continue }
            news += try [tx.tell(of: silent, of: service, at: now)].compactMap(\.self)
          }
        }
        for run in try tx.read.awaitedRuns(dueAt: now.adding(hour), limit: 100) {
          let judged = try tx.read.judge(run, at: now.adding(hour))
          news += try [tx.carryOut(judged, of: run, at: now.adding(hour))].compactMap(\.self)
        }
        let groups = try tx.read.askOfGroups(after: nil, limit: 100, at: now)
        var suspects = groups.suspects
        for service in [shop.app, shop.api] {
          let (releases, counted) = try tx.read.countedLately(of: service, at: now)
          for name in try tx.read.namesAsked(of: service.id) {
            suspects += try tx.read.askOf(name, of: service, releases: releases, in: counted)
              .suspects
          }
        }
        for suspect in suspects {
          _ = try tx.found(
            suspect.cause, by: suspect.facts.rule, title: suspect.title, of: suspect.service,
            in: suspect.release, at: now
          ) { suspect.facts }
        }
        _ = try tx.read.whatIsNotTold(of: shop.project, at: now)
        for problem in try tx.read.problems(of: shop.project, after: nil, limit: 100) {
          try tx.markFixed(problem, by: commit, who: "claude", at: now)
        }
        for service in [shop.app, shop.api] {
          let name = service.kind == .app ? "3" : commit.rawValue
          if service.kind == .app {
            _ = try tx.register(
              service: service.id, version: name, build: "1", commits: [commit], at: now)
          } else {
            _ = try tx.ensureRelease(service: service.id, version: name, build: "", at: now)
          }
          _ = try tx.read.commits(beginningWith: "bbbbbbb", of: service.id)
          for id in try tx.read.markedProblems(of: service.id, after: nil, limit: 100) {
            _ = try tx.read.judge(id, asking: 1, at: now).map { try tx.carryOut($0, at: now) }
            let problem = try #require(try tx.read.problem(id))
            try tx.dismiss(
              id, rate: tx.read.rate(of: problem, at: now), reason: "x", who: "claude", at: now)
            _ = try tx.read.judge(id, asking: 1, at: now).map { try tx.carryOut($0, at: now) }
            try tx.reopen(problem, who: "claude", at: now)
          }
        }
        try tx.endHour(at: now)
        return Set(news.map(\.rule) + suspects.map(\.facts.rule))
      }
      if hours == 0 {
        // else a rule's statements did not run here
        #expect(found == Set(Rule.allCases).subtracting([.crash, .error]))
      }
    }
  }
}

private let minute: Int64 = 60_000_000
