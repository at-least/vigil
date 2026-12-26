import Domain
import Foundation
import OneSQLite
import Testing

@testable import Store

// What the sweep does with what the timed batches brought: which rows it takes, and how the hours become days.

private let day: Int64 = 86_400_000_000
private let hour: Int64 = 3_600_000_000
/// Noon of a day, UTC.
private let noon = Timestamp(rawValue: 20_500 * day + day / 2)

/// A project with an app and a server, and the ids that its rows need.
private struct Shop {
  let project: ProjectID
  let app: ServiceID
  let api: ServiceID
  /// Two of the app's, registered, so that no sweep takes them.
  let releases: [ReleaseID]
  let ofServer: ReleaseID

  init(_ tx: WriteTx) throws {
    project = try #require(try tx.insertProject(slug: "shop"))
    let service = try tx.ensureService(project: project, name: "ios").id
    app = service
    api = try tx.ensureService(project: project, name: "api").id
    releases = try ["1", "2"].map {
      try tx.register(service: service, version: $0, build: "1", commits: [], at: noon)
    }
    ofServer = try tx.ensureRelease(service: api, version: "c1", build: "", at: noon)
  }
}

extension Store {
  /// Sweeps page by page as a pass at `time` does, and answers what they took.
  fileprivate func sweepTimed(
    at time: Timestamp, rows: Int, afterEach: () async throws -> Void = {}
  ) async throws -> Swept {
    var swept = Swept()
    for _ in 0..<2_000 {
      let page = try await write { tx in try tx.sweepTimedPage(TimedKeeping(at: time), rows: rows) }
      guard let page else { return swept }
      swept += page
      try await afterEach()
    }
    Issue.record("the sweep has not ended after 2,000 pages")
    return swept
  }

  fileprivate func texts(_ query: SQL) async throws -> [String] {
    try await storedValues(["what"], query).map {
      String($0[0].split(separator: " ", maxSplits: 1).last ?? "")
    }
  }
}

/// An `ok` run of what is no flow has its row for a week, any other for the kept days, both by whole days; a flow's `ok` is the
/// word that another flow is joined by, so it stays as long.
@Test(arguments: [1, 3, 1_000]) func aRunIsKeptByItsKindAndItsOutcome(rows: Int) async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      let shop = try Shop(tx)
      for (kind, service, release) in [
        (RunKind.app, shop.app, shop.releases[0]), (.request, shop.api, shop.ofServer),
        (.work, shop.api, shop.ofServer), (.flow, shop.api, shop.ofServer),
      ] {
        let name = try tx.runName("of \(kind)", kind: kind, of: service).id
        for outcome in RunOutcome.allCases {
          let end = try tx.runEnd(of: name, part: "", outcome: outcome, word: "").id
          // the first and the last moment of a day, each side of a bound
          for days in [soundRunDays, keptDays] {
            for time in [(noon.day - Int64(days)) * day, (noon.day - Int64(days)) * day - 1] {
              var one = run(of: end, at: Timestamp(rawValue: time))
              one.detail =
                "\(kind) \(outcome) \(time < (noon.day - Int64(days)) * day ? "past" : "of") \(days)"
              _ = try tx.insertRun(one, release: release, instance: "i")
            }
          }
        }
      }
    }
    let swept = try await store.sweepTimed(at: noon, rows: rows)
    let left = try await store.texts("SELECT detail AS what FROM runs ORDER BY detail")
    var kept: [String] = []
    for kind in ["app", "flow", "request", "work"] {
      for outcome in ["failed", "ok", "refused"] {
        kept.append("\(kind) \(outcome) of 7")
        if kind == "flow" || outcome != "ok" {
          kept += ["\(kind) \(outcome) of 30", "\(kind) \(outcome) past 7"]
        }
      }
    }
    #expect(left == kept.sorted())
    #expect(swept.runs == 48 - kept.count)
  }
}

/// The id of a timed batch is kept a day longer than the oldest record that one may bring, and any other for the kept days.
@Test func aTimedBatchsIdGoesOnceItsRecordsWouldBeTooOld() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      let shop = try Shop(tx)
      let bound = noon.adding(-Int64(timedBatchDays) * day)
      for (id, isTimed, time) in [
        ("timed past", true, bound.adding(-1)), ("timed of", true, bound),
        ("today's", false, bound.adding(-1)),
      ] {
        _ = try tx.insertBatch(
          project: shop.project, service: shop.app, batchID: id, isTimed: isTimed, at: time)
      }
    }
    #expect(oldestRecordTaken < Int64(timedBatchDays) * day)
    #expect(try await store.sweepTimed(at: noon, rows: 1).batches == 1)
    #expect(
      try await store.texts("SELECT batch_id AS what FROM batches ORDER BY 1")
        == ["timed of", "today's"])
  }
}

/// Hours of two ends, two groups and launches in two releases, over days on both sides of the bound: an hour each fifth, whose
/// numbers differ.
private func fillHours(_ tx: WriteTx, _ shop: Shop, days: ClosedRange<Int64>) throws {
  let name = try tx.runName("checkout", kind: .app, of: shop.app).id
  let ends = try [RunOutcome.ok, .failed].map {
    try tx.runEnd(of: name, part: "", outcome: $0, word: "").id
  }
  let groups = try ["a", "b"].map {
    try #require(
      try tx.group(
        service: shop.app, fingerprint: $0, title: $0, outcome: .loggedError,
        release: shop.releases[0], sender: .app, at: noon))
  }
  for ago in days {
    for ofDay in stride(from: ago % 5, to: 24, by: 5) {
      let at = Timestamp(rawValue: (noon.day - ago) * day + ofDay * hour)
      for (place, release) in shop.releases.enumerated() {
        let count = Int(ofDay) + place + 1
        for (number, end) in ends.enumerated() {
          var durations = RunDurations()
          for run in 0..<count + number {
            durations.add(
              microseconds: Int64(run) * 400_000, databaseMicroseconds: Int64(run),
              outsideMicroseconds: Int64(number))
          }
          try tx.addRuns(durations, of: end, release: release, hour: at.hour)
        }
        for group in groups {
          try tx.countEvents(count, in: group, release: release, at: at, now: noon)
        }
        try tx.countLaunch(of: release, at: at, isCrashed: false)
        try tx.countLaunch(of: release, at: at, isCrashed: true)
      }
    }
  }
}

extension Store {
  /// What is counted of each day, by whatever it is of, the runs by their bucket: it adds up the rows as a reader does.
  fileprivate func daysCounted() async throws -> [String] {
    try await texts(
      """
      SELECT 'run ' || end_id || ' ' || release_id || ' ' || hour / 24 || ' ' || (value ->> 0) || ': ' || SUM(value ->> 1)
      || ' ' || SUM(value ->> 2) || ' ' || SUM(value ->> 3) AS what
      FROM run_hours, json_each(durations, '$.buckets') GROUP BY end_id, release_id, hour / 24, value ->> 0
      UNION ALL SELECT 'runs ' || end_id || ' ' || release_id || ' ' || hour / 24 || ': ' || SUM(runs)
      FROM run_hours GROUP BY end_id, release_id, hour / 24
      UNION ALL SELECT 'events ' || group_id || ' ' || release_id || ' ' || hour / 24 || ': ' || SUM(events)
      FROM group_hours GROUP BY group_id, release_id, hour / 24
      UNION ALL SELECT 'launches ' || release_id || ' ' || hour / 24 || ': ' || SUM(launches) || ' ' || SUM(crashed)
      FROM launch_hours GROUP BY release_id, hour / 24 ORDER BY 1
      """)
  }

  /// The rows of each table of hours that are of a day before the kept ones, and how many of them are of its first hour.
  fileprivate func oldHours() async throws -> [String] {
    let bound = (noon.day - Int64(keptDays)) * 24
    return try await texts(
      """
      SELECT 'runs ' || COUNT(*) || ' ' || SUM(hour % 24 = 0) AS what FROM run_hours WHERE hour < \(bound)
      UNION ALL SELECT 'events ' || COUNT(*) || ' ' || SUM(hour % 24 = 0) FROM group_hours WHERE hour < \(bound)
      UNION ALL SELECT 'launches ' || COUNT(*) || ' ' || SUM(hour % 24 = 0) FROM launch_hours WHERE hour < \(bound)
      """)
  }
}

/// Once a day is older than the kept ones its hours stand in one row. After each page a stop closes the database and the next
/// one is opened: whatever page that is, what is counted of each day is what was counted before the sweep, neither twice nor
/// not at all; and the last page leaves what one page of all leaves.
@Test(arguments: [1, 5, 1_000]) func aDaysHoursBecomeOneRowAndNoStopLosesOrDoublesACount(
  rows: Int
) async throws {
  try await withStore { made, path in
    try await made.write { tx in try fillHours(tx, Shop(tx), days: 29...32) }
    let counted = try await made.daysCounted()
    #expect(counted.count > 50)
    var pages = 0
    var isOver = false
    while !isOver, pages < 2_000 {
      try await withStore(at: path) { store in
        let page = try await store.write { tx in
          try tx.sweepTimedPage(TimedKeeping(at: noon), rows: rows)
        }
        guard let page else {
          isOver = true
          return
        }
        #expect(page.hoursFolded <= rows)
        #expect(try await store.daysCounted() == counted, "after page \(pages)")
      }
      pages += 1
    }
    #expect(isOver)
    // two days are before the bound: a row each for every end, group and release of each
    #expect(try await made.oldHours() == ["runs 8 8", "events 8 8", "launches 4 4"])
    #expect(try await made.daysCounted() == counted)
  }
}

/// What was counted a year ago goes, and then what it was of: a group that nobody met since, a release that no call named since
/// and that nobody registered, the ends and the names without a run, which give their place to others; a flow's name whose rule
/// was said since stays, as do a registered release, a group that a finding names and each with a count.
@Test(arguments: [1, 2, 1_000]) func aYearsOldCountsGoAndThenWhatTheyWereOf(rows: Int) async throws
{
  try await withStore { store, _ in
    let long = noon.adding(-Int64(countedDays + 9) * day)
    let before = noon.adding(-Int64(countedDays + 1) * day)
    let shop = try await store.write { tx in try Shop(tx) }
    func count(_ what: String, seen: Timestamp, happened: Timestamp) async throws -> GroupID {
      try await store.write { tx in
        let release = try tx.ensureRelease(service: shop.app, version: what, build: "9", at: seen)
        let group = try #require(
          try tx.group(
            service: shop.app, fingerprint: what, title: what, outcome: .crash, release: release,
            sender: .app, at: seen))
        try tx.countEvents(1, in: group, release: release, at: happened, now: seen)
        try tx.countLaunch(of: release, at: happened, isCrashed: true)
        let name = try tx.runName(what, kind: .app, of: shop.app).id
        let end = try tx.runEnd(of: name, part: "", outcome: .ok, word: "").id
        var durations = RunDurations()
        durations.add(microseconds: 1, databaseMicroseconds: 0, outsideMicroseconds: 0)
        try tx.addRuns(durations, of: end, release: release, hour: happened.hour)
        return group
      }
    }
    _ = try await count("old", seen: long, happened: long)
    // met by a batch of a year ago, and in it what had happened days before
    _ = try await count(
      "just kept", seen: noon.adding(-Int64(countedDays) * day),
      happened: noon.adding(-Int64(countedDays) * day - oldestRecordTaken))
    let named = try await count("named by a finding", seen: long, happened: long)
    // its first release goes, and it is met in another
    let moved = try await count("moved on", seen: long, happened: long)
    try await store.write { tx in
      try tx.countEvents(1, in: moved, release: shop.releases[1], at: noon, now: noon)
      let rule = FlowRule(
        faults: [], repeatedAfter: 3, longestSilenceSeconds: nil, followedBy: [])
      for (flow, said) in [("a rule of now", noon), ("a rule of long ago", long)] {
        let name = try tx.runName(flow, kind: .flow, of: shop.api).id
        try tx.setRule(rule, of: name, saidByAProcessFrom: said)
      }
      // today's sweep leaves what is counted by the hour, however old its last call is
      let bound = Timestamp(rawValue: (noon.day - Int64(keptDays)) * day)
      while try tx.sweepPage(eventsBefore: bound, aggregatesBefore: bound, rows: rows) != nil {}
      _ = try tx.db.execute(
        ofATest(
          """
          INSERT INTO findings (project_id, subject, state, opened_at, evidence) VALUES (\(shop.project.rawValue),
          json_object('group', json_object('id', \(named.rawValue))), '{}', 1, '{}')
          """))
      for sent in [bound.day - 1, bound.day] {
        _ = try tx.addToDay(
          rows: 1, bytes: 1, of: shop.project, sender: .app, SenderDay(day: sent), at: before)
      }
    }
    func left(_ query: SQL) async throws -> [String] { try await store.texts(query) }
    let titles: SQL = "SELECT title AS what FROM groups ORDER BY 1"
    #expect(
      try await left(titles) == ["just kept", "moved on", "named by a finding", "old"])
    let swept = try await store.sweepTimed(at: noon, rows: rows)
    #expect(swept.groups == 1)
    #expect(swept.releases == 2)
    #expect(try await left(titles) == ["just kept", "moved on", "named by a finding"])
    #expect(
      try await left("SELECT version AS what FROM releases ORDER BY 1")
        == ["1", "2", "c1", "just kept", "named by a finding"])
    #expect(
      try await left(
        """
        SELECT title || iif(first_release_is_swept, ' now of ', ' of ') || version AS what
        FROM groups JOIN releases ON releases.id = first_release_id ORDER BY 1
        """)
        == [
          "just kept of just kept", "moved on now of 2", "named by a finding of named by a finding",
        ])
    #expect(
      try await left("SELECT name AS what FROM run_names ORDER BY 1")
        == ["a rule of now", "just kept"])
    #expect(try await left("SELECT COUNT(*) AS what FROM run_ends") == ["1"])
    #expect(try await left("SELECT COUNT(*) AS what FROM launch_hours") == ["1"])
    #expect(try await left("SELECT COUNT(*) AS what FROM sender_days") == ["1"])
    // a year and a day later the last of it
    _ = try await store.sweepTimed(at: noon.adding(Int64(2 * countedDays) * day), rows: rows)
    #expect(try await left("SELECT COUNT(*) AS what FROM group_hours") == ["0"])
    #expect(try await left("SELECT COUNT(*) AS what FROM run_names") == ["0"])
    #expect(
      try await left("SELECT version AS what FROM releases ORDER BY 1") == [
        "1", "2", "c1", "named by a finding",
      ])
  }
}

/// A row of counts stays at the most it holds, so none of a sum over them passes what SQLite adds up.
@Test func aRowOfHoursHoldsAMost() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      let shop = try Shop(tx)
      let group = try #require(
        try tx.group(
          service: shop.app, fingerprint: "a", title: "a", outcome: .loggedError,
          release: shop.releases[0], sender: .app, at: noon))
      let old = noon.adding(-40 * day)
      for hours: Int64 in [1, 2] {
        for _ in 0..<2 {
          try tx.countEvents(
            maxStoredCount, in: group, release: shop.releases[0], at: old.adding(hours * hour),
            now: noon)
        }
      }
    }
    #expect(
      try await store.texts("SELECT events AS what FROM group_hours")
        == ["\(maxStoredCount)", "\(maxStoredCount)"])
    _ = try await store.sweepTimed(at: noon, rows: 10)
    #expect(
      try await store.texts("SELECT events AS what FROM group_hours") == ["\(maxStoredCount)"])
  }
}
