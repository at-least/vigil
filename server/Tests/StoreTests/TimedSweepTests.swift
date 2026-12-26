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

  /// The app's day of an arrival.
  func day(_ time: Timestamp) -> ArrivalDay { ArrivalDay(service: app, sender: .app, at: time) }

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
  /// Sweeps page by page as a whole pass at `time` does, and answers what the pages took.
  fileprivate func sweepAll(at time: Timestamp, rows: Int) async throws -> Swept {
    var swept = try await sweepTimed(at: time, rows: rows)
    let bound = Timestamp(rawValue: (time.day - Int64(keptDays)) * day)
    for _ in 0..<2_000 {
      let page = try await write { tx in
        try tx.sweepPage(eventsBefore: bound, aggregatesBefore: bound, rows: rows)
      }
      guard let page else { return swept }
      swept += page
    }
    Issue.record("the sweep has not ended after 2,000 pages")
    return swept
  }

  /// Sweeps what the timed batches brought alone.
  fileprivate func sweepTimed(
    at time: Timestamp, rows: Int, afterEach: () async throws -> Void = {}
  ) async throws -> Swept {
    var swept = Swept()
    var place = TimedSweepPlace.start
    for _ in 0..<2_000 {
      let page = try await write { [place] tx in
        try tx.sweepTimedPage(TimedKeeping(at: time), from: place, rows: rows)
      }
      guard let page else { return swept }
      place = page.next
      swept += page.swept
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
        let name = try tx.runName("of \(kind)", kind: kind, of: service)
        for outcome in RunOutcome.allCases {
          let end = try tx.runEnd(of: name, part: "", outcome: outcome, word: "")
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
  let name = try tx.runName("checkout", kind: .app, of: shop.app)
  let ends = try [RunOutcome.ok, .failed].map {
    try tx.runEnd(of: name, part: "", outcome: $0, word: "")
  }
  let groups = try ["a", "b"].map {
    try #require(
      try tx.group(
        fingerprint: $0, title: $0, outcome: .loggedError, release: shop.releases[0],
        on: shop.day(noon)))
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
          _ = try tx.countEvents(count, in: group, release: release, at: at, on: shop.day(noon))
        }
        try tx.countLaunch(of: release, at: at, isCrashed: false, on: shop.day(noon))
        try tx.countLaunch(of: release, at: at, isCrashed: true, on: shop.day(noon))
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
    var place = TimedSweepPlace.start
    while !isOver, pages < 2_000 {
      try await withStore(at: path) { store in
        let page = try await store.write { [place] tx in
          try tx.sweepTimedPage(TimedKeeping(at: noon), from: place, rows: rows)
        }
        guard let page else {
          isOver = true
          return
        }
        place = page.next
        #expect(page.swept.hoursFolded <= rows)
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

/// A page writes the days that it adds its hours to by their end, then by their release and their hour, the same in every
/// process.
@Test func thePagesDaysAreWrittenInAnOrder() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      try fillHours(tx, Shop(tx), days: 31...32)
      _ = try tx.db.execute(
        ofATest("CREATE TABLE written (id INTEGER PRIMARY KEY, end_id, release_id, hour)"))
      _ = try tx.db.execute(
        ofATest(
          """
          CREATE TRIGGER day_written AFTER INSERT ON run_hours BEGIN INSERT INTO written (end_id, release_id, hour)
          VALUES (NEW.end_id, NEW.release_id, NEW.hour); END
          """))
    }
    _ = try await store.sweepTimed(at: noon, rows: 1_000)
    let day: SQL = "end_id || ' ' || release_id || ' ' || hour"
    let written = try await store.texts("SELECT \(sql: day) AS what FROM written ORDER BY id")
    #expect(written.count == 8)
    #expect(
      try await store.texts(
        "SELECT \(sql: day) AS what FROM run_hours ORDER BY end_id, release_id, hour")
        == written)
  }
}

/// A thing that was counted, of a release of its own: a run, an error and a launch in the hour of `happened`, which a batch
/// brought at `seen`.
private func count(
  _ tx: WriteTx, _ shop: Shop, _ what: String, seen: Timestamp, happened: Timestamp,
  in named: ReleaseID? = nil
) throws -> GroupID {
  let release =
    try named ?? tx.ensureRelease(service: shop.app, version: what, build: "9", at: seen)
  let day = shop.day(seen)
  let group = try #require(
    try tx.group(fingerprint: what, title: what, outcome: .crash, release: release, on: day))
  _ = try tx.countEvents(1, in: group, release: release, at: happened, on: day)
  try tx.countLaunch(of: release, at: happened, isCrashed: true, on: day)
  let name = try tx.runName(what, kind: .app, of: shop.app)
  let end = try tx.runEnd(of: name, part: "", outcome: .ok, word: "")
  var durations = RunDurations()
  durations.add(microseconds: 1, databaseMicroseconds: 0, outsideMicroseconds: 0)
  try tx.addRuns(durations, of: end, release: release, hour: happened.hour)
  return group
}

extension Store {
  /// How many rows each table of counts by the hour has.
  fileprivate func hours() async throws -> [String] {
    try await texts(
      """
      SELECT 'runs ' || COUNT(*) AS what FROM run_hours UNION ALL SELECT 'events ' || COUNT(*) FROM group_hours
      UNION ALL SELECT 'launches ' || COUNT(*) FROM launch_hours
      """)
  }

  fileprivate func titles() async throws -> [String] {
    try await texts("SELECT title AS what FROM groups ORDER BY 1")
  }
}

/// A release that nobody registered goes with its counts by the hour once no call named it for the kept days, whatever a page
/// ends after, and so do the groups that were met in none but such ones: so a year holds the counts of the releases alone that
/// are registered. One that a finding's group was met in stays, and a group that was met in a registered one too.
@Test(arguments: [1, 2, 1_000]) func aReleaseThatNobodyRegisteredGoesWithItsHours(rows: Int)
  async throws
{
  try await withStore { store, _ in
    let shop = try await store.write { tx in try Shop(tx) }
    let (past, of) = (noon.adding(-Int64(keptDays + 1) * day), noon.adding(-Int64(keptDays) * day))
    try await store.write { tx in
      for hours in 0..<5 {
        _ = try count(tx, shop, "gone", seen: past, happened: past.adding(-Int64(hours) * hour))
      }
      _ = try count(tx, shop, "kept", seen: of, happened: of.adding(-oldestRecordTaken))
      _ = try count(tx, shop, "moved on", seen: past, happened: past)
      _ = try count(tx, shop, "moved on", seen: past, happened: past, in: shop.releases[1])
      let named = try count(tx, shop, "named by a finding", seen: past, happened: past)
      try nameByAFinding(tx, shop, named)
    }
    let swept = try await store.sweepAll(at: noon, rows: rows)
    #expect(swept.releases == 2)
    #expect(swept.groups == 1)
    #expect(try await store.hours() == ["runs 3", "events 3", "launches 3"])
    #expect(try await store.titles() == ["kept", "moved on", "named by a finding"])
    #expect(
      try await store.texts("SELECT version AS what FROM releases ORDER BY 1")
        == ["1", "2", "c1", "kept", "named by a finding"])
    #expect(
      try await store.texts(
        """
        SELECT title || iif(first_release_is_swept, ' now of ', ' of ') || version AS what
        FROM groups JOIN releases ON releases.id = first_release_id ORDER BY 1
        """)
        == [
          "kept of kept", "moved on now of 2", "named by a finding of named by a finding",
        ])
    // the ends without a count, which give their places to others, go with the next pass
    _ = try await store.sweepAll(at: noon, rows: rows)
    #expect(
      try await store.texts("SELECT name AS what FROM run_names ORDER BY 1")
        == ["kept", "moved on", "named by a finding"])
  }
}

private func nameByAFinding(_ tx: WriteTx, _ shop: Shop, _ group: GroupID) throws {
  _ = try tx.db.execute(
    ofATest(
      """
      INSERT INTO findings (project_id, subject, state, opened_at, evidence) VALUES (\(shop.project.rawValue),
      json_object('group', json_object('id', \(group.rawValue))), '{}', 1, '{}')
      """))
}

/// What was counted of a registered release a year ago goes, and then a group of which no hour is left and that nobody met for
/// the kept days, but one that a finding names; the ends and the names without a run, which give their place to others; and the
/// days' bounds. A flow's name whose rule was said since stays, and each release that is registered.
@Test(arguments: [1, 2, 1_000]) func aYearsOldCountsGoAndThenWhatTheyWereOf(rows: Int) async throws
{
  try await withStore { store, _ in
    let shop = try await store.write { tx in try Shop(tx) }
    let first = Timestamp(rawValue: (noon.day - Int64(countedDays)) * day)
    let release = shop.releases[0]
    try await store.write { tx in
      _ = try count(tx, shop, "old", seen: first, happened: first.adding(-1), in: release)
      _ = try count(tx, shop, "just kept", seen: first, happened: first, in: release)
      let named = try count(
        tx, shop, "named by a finding", seen: first, happened: first.adding(-1), in: release)
      try nameByAFinding(tx, shop, named)
      // no hour of it is left, and it was met this month
      let met = try count(
        tx, shop, "met since", seen: first, happened: first.adding(-1), in: release)
      _ = try tx.countErrors(1, in: met, release: release, instance: "i", launch: nil, at: noon)
      let rule = FlowRule(
        faults: [], repeatedAfter: 3, longestSilenceSeconds: nil, followedBy: [])
      for (flow, said) in [("a rule of now", first), ("a rule of long ago", first.adding(-1))] {
        let name = try tx.runName(flow, kind: .flow, of: shop.api)
        try tx.setRule(rule, of: name, saidByAProcessFrom: said)
      }
      let bound = noon.day - Int64(keptDays)
      for sent in [bound - 1, bound] {
        _ = try tx.addToDay(
          rows: 1, bytes: 1, of: shop.project, sender: .server, SenderDay(day: sent), at: first)
      }
    }
    let swept = try await store.sweepAll(at: noon, rows: rows)
    #expect(swept.countedDays == 7, "three runs, three errors, and their launches in one row")
    #expect(swept.groups == 1)
    #expect(swept.releases == 0)
    #expect(try await store.titles() == ["just kept", "met since", "named by a finding"])
    #expect(try await store.hours() == ["runs 1", "events 1", "launches 1"])
    #expect(
      try await store.texts("SELECT name AS what FROM run_names ORDER BY 1")
        == ["a rule of now", "just kept"])
    #expect(try await store.texts("SELECT COUNT(*) AS what FROM run_ends") == ["1"])
    #expect(
      try await store.texts("SELECT COUNT(*) AS what FROM sender_days WHERE sender = 'server'") == [
        "1"
      ])
    // a year later the last of it
    _ = try await store.sweepAll(at: noon.adding(Int64(countedDays) * day), rows: rows)
    #expect(try await store.hours() == ["runs 0", "events 0", "launches 0"])
    #expect(try await store.titles() == ["named by a finding"])
    #expect(try await store.texts("SELECT COUNT(*) AS what FROM run_names") == ["0"])
    #expect(
      try await store.texts("SELECT version AS what FROM releases ORDER BY 1") == ["1", "2", "c1"])
  }
}

/// A finding's group was first met in a release that nobody registered. Once its hours are too old to be counted no row says that
/// it was met there but the group itself: the release stays all the same, and the group with it.
@Test(arguments: [1, 1_000]) func theFirstReleaseOfAFindingsGroupOutlivesItsHours(rows: Int)
  async throws
{
  try await withStore { store, _ in
    let shop = try await store.write { tx in try Shop(tx) }
    try await store.write { tx in
      try nameByAFinding(tx, shop, try count(tx, shop, "found", seen: noon, happened: noon))
    }
    for (days, hours) in [(Int64(keptDays) + 1, "events 1"), (Int64(countedDays) + 1, "events 0")] {
      for _ in 1...2 {
        _ = try await store.sweepAll(at: noon.adding(days * day), rows: rows)
        #expect(try await store.hours().contains(hours))
        #expect(
          try await store.texts(
            """
            SELECT title || iif(first_release_is_swept, ' now of ', ' of ') || version AS what
            FROM groups JOIN releases ON releases.id = first_release_id
            """) == ["found of found"])
      }
    }
  }
}

/// A row of counts stays at the most it holds, so none of a sum over them passes what SQLite adds up.
@Test func aRowOfHoursHoldsAMost() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      let shop = try Shop(tx)
      let group = try #require(
        try tx.group(
          fingerprint: "a", title: "a", outcome: .loggedError, release: shop.releases[0],
          on: shop.day(noon)))
      let old = noon.adding(-40 * day)
      for hours: Int64 in [1, 2] {
        for _ in 0..<2 {
          _ = try tx.countEvents(
            maxStoredCount, in: group, release: shop.releases[0], at: old.adding(hours * hour),
            on: shop.day(noon))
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

/// A group that both ways met, whose events are counted by the release and by the hour, outlives any of its releases and goes
/// after the last, whichever goes first and whatever is left of it by then: no pass of two years fails.
@Test(arguments: [1, 2, 1_000], [[true, false], [false, true]])
func aGroupMetByBothWaysOutlivesItsFirstRelease(rows: Int, byTheHour: [Bool]) async throws {
  try await withStore { store, _ in
    let shop = try await store.write { tx in try Shop(tx) }
    func meet(_ version: String, _ days: Int64, byTheHour: Bool) async throws {
      try await store.write { tx in
        let at = noon.adding(days * day)
        let release = try tx.ensureRelease(service: shop.app, version: version, build: "9", at: at)
        let group = try #require(
          try tx.group(
            fingerprint: "g", title: "g", outcome: .crash, release: release, on: shop.day(at)))
        if byTheHour {
          _ = try tx.countEvents(1, in: group, release: release, at: at, on: shop.day(at))
        } else {
          _ = try tx.countErrors(1, in: group, release: release, instance: "i", launch: nil, at: at)
        }
      }
    }
    // the second is met while the first is there, and long after it has gone
    for (number, days) in [Int64(0), 20, 300].enumerated() {
      try await meet("\(number)", days, byTheHour: byTheHour[number % 2])
    }
    for (days, left) in [(Int64(30), 1), (31, 1), (300, 1), (331, 0), (374, 0), (700, 0)] {
      _ = try await store.sweepAll(at: noon.adding(days * day), rows: rows)
      #expect(try await store.titles().count == left, "day \(days)")
    }
  }
}

/// The ends that no run and no count is left of go in pages, as their number is an app's to make: no transaction deletes more
/// than a page of them, and none that looks for the runs under the ends passes more. What is of an end that others follow, or
/// is more than a page of one end, is found all the same.
@Test func aPageOfASweepPassesNoMoreEndsThanItsRows() async throws {
  try await withStore { store, _ in
    let ends = try await store.write { tx in
      let shop = try Shop(tx)
      let name = try tx.runName("checkout", kind: .app, of: shop.app)
      let ends = try (1...7).map {
        try tx.runEnd(of: name, part: "", outcome: .ok, word: "word\($0)")
      }
      let old = noon.adding(-Int64(soundRunDays + 1) * day)
      for (end, runs, at) in [(ends[2], 3, old), (ends[5], 1, old), (ends[6], 1, noon)] {
        for _ in 0..<runs {
          _ = try tx.insertRun(run(of: end, at: at), release: shop.releases[0], instance: "i")
        }
      }
      return ends
    }
    let left: SQL = "SELECT COUNT(*) AS what FROM run_ends"
    var places: [TimedSweepPlace] = []
    var endsTaken: [Int] = []
    var counts: [String] = []
    var place = TimedSweepPlace.start
    while let page = try await store.write({ [place] tx in
      try tx.sweepTimedPage(TimedKeeping(at: noon), from: place, rows: 2)
    }) {
      place = page.next
      places.append(place)
      endsTaken.append(page.swept.runEnds)
      counts += try await store.texts(left)
    }
    // the first page of runs is full, so the next one passes its ends again
    #expect(
      places == [
        .soundRuns(after: ends[1]), .soundRuns(after: ends[1]), .soundRuns(after: ends[3]),
        .soundRuns(after: ends[5]), .soundRuns(after: ends[6]), .ends(after: ends[1]),
        .ends(after: ends[3]), .ends(after: ends[5]), .ends(after: ends[6]),
      ])
    #expect(counts == ["7", "7", "7", "7", "7", "5", "3", "1", "1"])
    #expect(endsTaken == [0, 0, 0, 0, 0, 2, 2, 2, 0])
    #expect(try await store.texts("SELECT end_id AS what FROM runs") == ["\(ends[6].rawValue)"])
  }
}
