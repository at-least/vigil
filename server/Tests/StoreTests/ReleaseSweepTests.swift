import Domain
import OneSQLite
import Testing

@testable import Store

private let day: Int64 = 86_400_000_000
private let first = Timestamp(rawValue: 20_000 * day)

extension Store {
  /// The releases and the groups there are, each group with its first release, and how many rows hang on them.
  fileprivate func left() async throws -> [String] {
    try await storedValues(
      ["what"],
      """
      SELECT version || ' ' || seen_day AS what FROM releases
      UNION ALL SELECT title || iif(first_release_is_swept, ' now of ', ' first in ') || version FROM groups JOIN releases ON releases.id = first_release_id
      UNION ALL SELECT 'group_hours ' || COUNT(*) FROM group_hours
      UNION ALL SELECT 'release_debug_ids ' || COUNT(*) FROM release_debug_ids ORDER BY 1
      """
    ).map { String($0[0].dropFirst("TEXT ".count)) }
  }
}

/// Each app's release named on the first day alone but the one that says so, and each with a group of its own and an id.
private func fill(_ tx: WriteTx) throws {
  let project = try #require(try tx.insertProject(slug: "shop"))
  let app = try tx.ensureService(project: project, name: "ios").id
  let api = try tx.ensureService(project: project, name: "api").id
  func made(_ version: String, of service: ServiceID, build: String = "1") throws -> ReleaseID {
    let release = try tx.ensureRelease(
      service: service, version: version, build: build, at: first)
    _ = try tx.addDebugIDs(
      [NamedDebugID(DebugID(kind: .elf, id: "0a"), binary: nil)], to: release)
    return release
  }
  func meet(_ title: String, in releases: ReleaseID..., at time: Timestamp = first) throws
    -> GroupID
  {
    let day = ArrivalDay(service: app, sender: .app, at: time)
    let group = try #require(
      try tx.group(
        fingerprint: title, title: title, outcome: .crash, isAWarning: false, release: releases[0],
        on: day))
    for release in releases {
      _ = try tx.countEvents(1, in: group, release: release, at: time, on: day)
    }
    return group
  }
  let alone = try made("alone", of: app)
  let other = try made("other", of: app)
  let again = try made("named again", of: app)
  let registered = try tx.register(
    service: app, version: "registered", build: "1", commits: [], at: first)
  _ = try made("a server's", of: api, build: "")
  for title in ["a", "b", "c"] { _ = try meet(title, in: alone) }
  _ = try meet("of two that go", in: alone, other)
  _ = try meet(
    "of one that stays", in: alone, other, again, registered, at: first.adding(2 * day))
  // a call a day later names it, and one of the clock's before changes nothing
  for days: Int64 in [1, 0] {
    _ = try tx.ensureRelease(
      service: app, version: "named again", build: "1", at: first.adding(days * day))
  }
}

/// Whoever has an app names releases without end, so one that nobody registered goes with what hangs on it once no call named
/// it for the kept days, in pages, whatever a page ends after. A registered one stays, and a server's; a group that was first met in one that goes is of the first of its others, and told from one first met there.
/// The groups that were met in none but such ones have no event of the kept days, and go too.
@Test(arguments: [1, 2, 3, 1_000]) func releasesThatNobodyNamedGoWithWhatHangsOnThem(rows: Int)
  async throws
{
  try await withStore { store, _ in
    try await store.write { tx in try fill(tx) }
    func sweep(before time: Timestamp) async throws -> Swept {
      var all = Swept()
      for _ in 0..<200 {
        let page = try await store.write { tx in
          try tx.sweepReportsPage(before: time, rows: rows)
        }
        guard let page else { return all }
        all += page
      }
      Issue.record("the sweep has not ended after 200 pages")
      return all
    }
    let none = try await sweep(before: first.adding(day - 1))
    #expect(none == Swept(), "each was named on the day that the bound is in")
    let swept = try await sweep(before: first.adding(day))
    #expect(swept.releases == 2)
    #expect(swept.groups == 4)
    #expect(
      try await store.left() == [
        "a server's 20000", "group_hours 2", "named again 20001",
        "of one that stays now of named again", "registered 20000", "release_debug_ids 2",
      ])
    let later = try await sweep(before: first.adding(2 * day))
    #expect(later.releases == 1)
    #expect(later.groups == 0)
    let left = try await store.left()
    #expect(left.contains("of one that stays now of registered"))
  }
}

/// A group without a count by the hour, as those of a year ago have gone, that nobody met in the kept days goes, in pages,
/// whatever a page ends after, and one that was met a day later stays. One met again after it went is a new one.
@Test(arguments: [1, 2, 3, 1_000])
func aGroupThatNobodyMetInTheKeptDaysGoes(rows: Int) async throws {
  try await withStore { store, _ in
    let (app, release) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let app = try tx.ensureService(project: project, name: "ios").id
      return (
        app,
        try tx.register(service: app, version: "1", build: "1", commits: [], at: first)
      )
    }
    @Sendable func meet(_ title: String, at time: Timestamp) async throws -> GroupID {
      try await store.write { tx in
        let day = ArrivalDay(service: app, sender: .app, at: time)
        let group = try #require(
          try tx.group(
            fingerprint: title, title: title, outcome: .crash, isAWarning: false, release: release,
            on: day))
        _ = try tx.countEvents(1, in: group, release: release, at: time, on: day)
        return group
      }
    }
    func titles() async throws -> [String] {
      try await store.storedRows("groups", ["title"]).map { String($0[0].dropFirst("TEXT ".count)) }
    }
    let old = try await meet("the last moment of the day before", at: first.adding(-1))
    _ = try await meet("the day's first moment", at: first)
    _ = try await meet("met again", at: first.adding(-day))
    _ = try await meet("met again", at: first.adding(day))
    // the worker reads a report of the day before late: the day does not go back
    _ = try await meet("met again", at: first.adding(-1))
    try await store.write { tx in
      try tx.db.execute(ofATest("DELETE FROM group_hours"))
      try tx.db.execute(ofATest("UPDATE groups SET has_hours = 0"))
    }
    var swept = Swept()
    for _ in 0..<200 {
      let page = try await store.write { tx in
        try tx.sweepReportsPage(before: first, rows: rows)
      }
      guard let page else { break }
      swept += page
    }
    #expect(swept.groups == 1)
    #expect(try await titles() == ["the day's first moment", "met again"])
    #expect(
      try await meet("the last moment of the day before", at: first.adding(day)) != old)
  }
}

/// The tables whose rows go with a release, by the lists that the sweep goes by: one that is added to them is held by the tests below
/// with nothing written here.
private let hangingOnARelease = [groupHoursOfARelease] + ofARelease

/// The columns that name a release and are in no list of the sweep, each with why no row of them names one that a page takes.
// lookup: the reason, found by the table and its column
private let namingNoSweptRelease = [
  "groups.first_release_id": "groupsMovedOn gives the group another release, or takeOut deletes it",
  "reports.release_id":
    "a release is swept once nobody named it in the kept days, and its reports went before",
  "batch_launches.release_id": "they go with their batches, before the releases",
  "instances.release_id": "it is of servers' processes, and a server's release is not swept",
  "problems.release_id":
    "a problem opens in a live release alone, which is registered or a server's",
  "problem_fix_releases.release_id": "only a registered release or a server's holds a fix",
]

/// Every table that names a release, as the schema has it, is in the sweep's lists or says why it need not be: a table that is made later
/// and left out would keep its rows, or lose them to a cascade that no page counts.
@Test func everyTableThatNamesAReleaseIsSweptWithItOrSaysWhyNot() async throws {
  try await withStore { store, _ in
    let naming = try await store.read { tx in
      try tx.db.rows(
        ofATest(
          """
          SELECT made.name AS child, keys."from" AS place FROM sqlite_schema AS made
          JOIN pragma_foreign_key_list(made.name) AS keys WHERE made.type = 'table' AND keys."table" = 'releases'
          """)
      ).map { "\(try $0["child"] as String).\(try $0["place"] as String)" }
    }
    let swept = hangingOnARelease.map { "\($0.name).\($0.column)" }
    #expect(naming.sorted() == (swept + namingNoSweptRelease.keys).sorted())
  }
}

extension WriteTx {
  /// Gives the release `count` rows of the table, whatever its columns are: each refers to the release and to the last row made of
  /// every other table that it names, has the number that SQLite gives it as its own id, and one of `count` in all else.
  fileprivate func hang(_ count: Int, on release: ReleaseID, in table: ReferringTable) throws {
    // lookup: the table that a column refers to
    var parents: [String: String] = [:]
    for key in try db.rows(
      ofATest(
        """
        SELECT "from" AS child, "table" AS parent FROM pragma_foreign_key_list(\(table.name))
        """))
    { parents[try key["child"]] = try key["parent"] }
    let columns = try db.rows(
      ofATest("SELECT name, type, pk FROM pragma_table_info(\(table.name)) ORDER BY cid"))
    try #require(!columns.isEmpty, "\(table.name) is no table")
    let hasAnID = try columns.count { try $0["pk"] as Int > 0 } == 1
    for number in 1...count {
      var values: [SQL] = []
      for column in columns {
        let name: String = try column["name"]
        let type: String = try column["type"]
        if name == table.column {
          values.append("\(release.rawValue)")
        } else if let parent = parents[name] {
          values.append("(SELECT MAX(id) FROM \(identifier: parent))")
        } else if try hasAnID && column["pk"] == 1 {
          values.append("NULL")
        } else {
          values.append(
            type == "JSONTEXT" ? "'{}'" : type == "TEXT" ? "\("n\(number)")" : "\(number)")
        }
      }
      let row = values.dropFirst().reduce(values[0]) { "\(sql: $0), \(sql: $1)" }
      try db.execute(ofATest("INSERT INTO \(identifier: table.name) VALUES (\(sql: row))"))
    }
  }

  /// How many rows of each of `hangingOnARelease` the release has, and last what it counts of its debug ids beside them.
  fileprivate func hanging(on release: ReleaseID) throws -> [Int] {
    var counts = try hangingOnARelease.map { table in
      try db.value(
        ofATest(
          """
          SELECT COUNT(*) FROM \(identifier: table.name) WHERE \(identifier: table.column) = \(release.rawValue)
          """)) ?? 0
    }
    counts.append(
      try db.value(ofATest("SELECT debug_ids FROM releases WHERE id = \(release.rawValue)")) ?? 0)
    return counts
  }

  fileprivate func rowsOfAll(_ tables: [String]) throws -> Int {
    try tables.reduce(0) { sum, table in
      sum + (try db.value(ofATest("SELECT COUNT(*) FROM \(identifier: table)")) ?? 0)
    }
  }
}

/// A call that names a release between two pages, or a day after a stop between them, finds it with all its rows and a count
/// that is that of its rows, or makes a new one that has none: after whichever page it comes, and whatever a page ends after.
@Test(arguments: [2, 7, 30, 1_000])
func aReleaseThatIsNamedAgainBetweenTwoPagesHasAllItsRows(rows: Int) async throws {
  let versions = ["1", "2", "3"]
  let later = first.adding(day)
  let ofEach = 3
  var hasEnded = false
  var pagesBefore = 0
  while !hasEnded {
    try #require(pagesBefore < 200, "the sweep has not ended after 200 pages")
    pagesBefore += 1
    let namedAfter = pagesBefore
    hasEnded = try await withStore { store, _ in
      func sweepPage() async throws -> Bool {
        try await store.write { tx in try tx.sweepReportsPage(before: later, rows: rows) } != nil
      }
      let (app, old) = try await store.write { tx in
        let project = try #require(try tx.insertProject(slug: "shop"))
        let app = try tx.ensureService(project: project, name: "ios").id
        var ends = RunEnds(of: app, sender: .app, counts: true)
        let name = try ends.name("met", kind: .work, in: tx)
        _ = try ends.end(of: name, part: "", outcome: .ok, word: "", in: tx)
        let old = try versions.map { version in
          let release = try tx.ensureRelease(service: app, version: version, build: "1", at: first)
          _ = try tx.group(
            fingerprint: version, title: version, outcome: .crash, isAWarning: false,
            release: release,
            on: ArrivalDay(service: app, sender: .app, at: first))
          for table in hangingOnARelease { try tx.hang(ofEach, on: release, in: table) }
          try tx.db.execute(
            ofATest("UPDATE releases SET debug_ids = \(ofEach) WHERE id = \(release.rawValue)"))
          return release
        }
        try tx.db.execute(ofATest("UPDATE groups SET has_hours = 1"))
        return (app, old)
      }
      var isOver = false
      for _ in 0..<namedAfter where !isOver { isOver = try await !sweepPage() }
      let named = try await store.write { tx in
        try versions.map {
          try tx.ensureRelease(service: app, version: $0, build: "1", at: later)
        }
      }
      var pagesAfter = 0
      while try await sweepPage() {
        pagesAfter += 1
        try #require(pagesAfter < 200, "the sweep has not ended after 200 pages")
      }
      try await store.write { tx in
        for (before, now) in zip(old, named) {
          let whole = Array(
            repeating: before == now ? ofEach : 0, count: hangingOnARelease.count + 1)
          let found = try tx.hanging(on: now)
          #expect(found == whole, "named after \(namedAfter) pages")
          let ofTheOld = before == now ? [] : try tx.hanging(on: before)
          #expect(ofTheOld.reduce(0, +) == 0)
        }
        let releases = try tx.rowsOfAll(["releases"])
        #expect(releases == versions.count)
      }
      return isOver
    }
  }
}

/// The same of a group: one that is met again has all its hours, or is a new one that has the hour of now alone. It is met in a
/// release that goes, whose own page moves it on or deletes it, or in a registered one, where `sweepGroups` deletes it.
@Test(arguments: [1, 2, 7, 30, 1_000], [true, false])
func aGroupThatIsMetAgainBetweenTwoPagesHasAllItsRows(rows: Int, isItsReleaseSwept: Bool)
  async throws
{
  let titles = ["a", "b", "c"]
  let later = first.adding(day)
  let hours = 4
  var hasEnded = false
  var pagesBefore = 0
  while !hasEnded {
    try #require(pagesBefore < 200, "the sweep has not ended after 200 pages")
    pagesBefore += 1
    let namedAfter = pagesBefore
    hasEnded = try await withStore { store, _ in
      @Sendable func meet(_ title: String, in release: ReleaseID, _ tx: WriteTx, at time: Timestamp)
        throws -> GroupID
      {
        let day = ArrivalDay(service: ServiceID(rawValue: 1), sender: .app, at: time)
        let group = try #require(
          try tx.group(
            fingerprint: title, title: title, outcome: .crash, isAWarning: false, release: release,
            on: day))
        _ = try tx.countEvents(1, in: group, release: release, at: time, on: day)
        return group
      }
      func sweepPage() async throws -> Bool {
        try await store.write { tx in try tx.sweepReportsPage(before: later, rows: rows) } != nil
      }
      let (old, new) = try await store.write { tx in
        let project = try #require(try tx.insertProject(slug: "shop"))
        let app = try tx.ensureService(project: project, name: "ios").id
        let release = try tx.ensureRelease(service: app, version: "1", build: "1", at: first)
        let old = try (0..<hours).map { hour in
          try titles.map {
            try meet($0, in: release, tx, at: first.adding(Int64(hour) * 3_600_000_000))
          }
        }[0]
        if !isItsReleaseSwept {
          _ = try tx.register(service: app, version: "1", build: "1", commits: [], at: first)
          // the counts of a year ago have gone before
          try tx.db.execute(ofATest("DELETE FROM group_hours"))
          try tx.db.execute(ofATest("UPDATE groups SET has_hours = 0"))
        }
        return (old, try tx.ensureRelease(service: app, version: "2", build: "1", at: later))
      }
      var isOver = false
      for _ in 0..<namedAfter where !isOver { isOver = try await !sweepPage() }
      let held = isItsReleaseSwept ? hours : 0
      let met = try await store.write { tx in
        try titles.map { title in
          let group = try meet(title, in: new, tx, at: later)
          let found =
            try tx.db.value(
              ofATest("SELECT COUNT(*) FROM group_hours WHERE group_id = \(group.rawValue)")) ?? 0
          return (group, found)
        }
      }
      for (before, (now, found)) in zip(old, met) {
        #expect(found == (before == now ? held : 0) + 1, "met after \(namedAfter) pages")
      }
      var pagesAfter = 0
      while try await sweepPage() {
        pagesAfter += 1
        try #require(pagesAfter < 200, "the sweep has not ended after 200 pages")
      }
      let isMoved = zip(old, met).map { isItsReleaseSwept && $0 == $1.0 }
      let left = try await store.storedValues(
        ["what"],
        """
        SELECT title || ' ' || first_release_is_swept || ' ' || has_hours || ' ' || (SELECT COUNT(*) FROM group_hours
        WHERE group_id = groups.id) AS what FROM groups ORDER BY title
        """
      ).map { String($0[0].dropFirst("TEXT ".count)) }
      let wanted = zip(titles, isMoved).map { "\($0) \($1 ? 1 : 0) 1 1" }
      #expect(left == wanted)
      return isOver
    }
  }
}

/// An app's key gives a release any number of rows. One of more than a page goes in several, none of which takes more than the
/// bound, and from the first on no call can name it and no answer shows it, while its day still counts it as made.
@Test func whatIsMoreThanAPageIsNamedAnewFromItsFirstPageOn() async throws {
  try await withStore { store, _ in
    let later = first.adding(day)
    let rows = 6
    let tables = hangingOnARelease.map(\.name) + ["groups", "releases"]
    let (app, old, kept) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let app = try tx.ensureService(project: project, name: "ios").id
      // the older id is the kept one's, so the one that goes is the service's newest
      let kept = try tx.ensureRelease(service: app, version: "kept", build: "1", at: first)
      let old = try tx.ensureRelease(service: app, version: "old", build: "1", at: first)
      _ = try tx.ensureRelease(service: app, version: "kept", build: "1", at: later)
      let day = ArrivalDay(service: app, sender: .app, at: first)
      for number in 1...9 {
        let title = "\(number)"
        let group = try #require(
          try tx.group(
            fingerprint: title, title: title, outcome: .crash, isAWarning: false, release: old,
            on: day))
        for hour: Int64 in 0...1 {
          let time = first.adding(hour * 3_600_000_000)
          _ = try tx.countEvents(1, in: group, release: old, at: time, on: day)
        }
        if number > 4 { _ = try tx.countEvents(1, in: group, release: kept, at: first, on: day) }
      }
      var ends = RunEnds(of: app, sender: .app, counts: true)
      let name = try ends.name("met", kind: .work, in: tx)
      _ = try ends.end(of: name, part: "", outcome: .ok, word: "", in: tx)
      for table in ofARelease { try tx.hang(10, on: old, in: table) }
      try tx.db.execute(
        ofATest("UPDATE releases SET debug_ids = 10 WHERE id = \(old.rawValue)"))
      return (app, old, kept)
    }
    let made = try await store.read { tx in try tx.unregisteredReleases(of: app, madeOn: first.day)
    }
    #expect(made == 2)
    @Sendable func sweepPage() async throws -> Swept? {
      try await store.write { tx in
        let before = try tx.rowsOfAll(tables)
        let page = try tx.sweepReportsPage(before: later, rows: rows)
        let taken = before - (try tx.rowsOfAll(tables))
        #expect(taken <= rows)
        return page
      }
    }
    var swept = try #require(try await sweepPage())
    #expect(swept.releases == 0)
    try await store.read { tx in
      #expect(try !tx.hasRelease(service: app, ReleaseName(version: "old", build: "1")))
      #expect(try tx.newestRelease(of: app) == ReleaseName(version: "kept", build: "1"))
      #expect(try tx.unregisteredReleases(of: app, madeOn: first.day) == made)
      let read = try tx.readReleases(
        of: app, project: ProjectID(rawValue: 1), keptFrom: later.day, limit: 9)
      #expect(read == ReadReleases(missing: [], full: []))
      #expect(try tx.releases([old]).map(\.version) == [versionOfNoCaller])
    }
    let again = try await store.write { tx in
      try tx.ensureRelease(service: app, version: "old", build: "1", at: later)
    }
    #expect(again != old)
    while let page = try await sweepPage() {
      swept += page
    }
    #expect(swept.releases == 1)
    #expect(swept.groups == 4, "those that were met in no other release")
    try await store.write { tx in
      let hanging = try tx.hanging(on: old) + tx.hanging(on: again)
      #expect(hanging.reduce(0, +) == 0)
      let moved =
        try tx.db.value(
          ofATest(
            """
            SELECT COUNT(*) FROM groups WHERE first_release_id = \(kept.rawValue) AND first_release_is_swept
            """)) ?? 0
      #expect(moved == 5)
      let releases = try tx.rowsOfAll(["releases"])
      #expect(releases == 2)
    }
  }
}
