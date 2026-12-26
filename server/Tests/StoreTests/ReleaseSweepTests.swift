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
      UNION ALL SELECT 'group_releases ' || COUNT(*) FROM group_releases
      UNION ALL SELECT 'group_shares ' || COUNT(*) FROM group_shares
      UNION ALL SELECT 'release_installs ' || COUNT(*) FROM release_installs
      UNION ALL SELECT 'release_debug_ids ' || COUNT(*) FROM release_debug_ids ORDER BY 1
      """
    ).map { String($0[0].dropFirst("TEXT ".count)) }
  }
}

/// Each app's release named on the first day alone but the one that says so, and each with a group of its own, an install
/// and an id.
private func fill(_ tx: WriteTx) throws {
  let project = try #require(try tx.insertProject(slug: "shop"))
  let app = try tx.ensureService(project: project, name: "ios").id
  let api = try tx.ensureService(project: project, name: "api").id
  func made(_ version: String, of service: ServiceID, build: String = "1") throws -> ReleaseID {
    let release = try tx.ensureRelease(
      service: service, version: version, build: build, at: first)
    _ = try tx.addInstall(1, to: release, at: first)
    _ = try tx.addDebugIDs(
      [NamedDebugID(DebugID(kind: .elf, id: "0a"), binary: nil)], to: release)
    return release
  }
  func meet(_ title: String, in releases: ReleaseID..., at time: Timestamp = first) throws
    -> GroupID
  {
    let group = try #require(
      try tx.group(
        service: app, fingerprint: title, title: title, outcome: .crash, release: releases[0],
        at: time))
    for release in releases {
      try tx.db.execute(
        ofATest(
          "INSERT INTO group_releases VALUES (\(group.rawValue), \(release.rawValue), 1)"))
    }
    for os in ["17", "18"] {
      try tx.db.execute(
        ofATest("INSERT INTO group_shares VALUES (\(group.rawValue), 'os', \(os), 1)"))
    }
    return group
  }
  let alone = try made("alone", of: app)
  let other = try made("other", of: app)
  let named = try made("named by a finding", of: app)
  let again = try made("named again", of: app)
  let registered = try tx.register(
    service: app, version: "registered", build: "1", commits: [], at: first)
  _ = try made("a server's", of: api, build: "")
  for title in ["a", "b", "c"] { _ = try meet(title, in: alone) }
  _ = try meet("of two that go", in: alone, other)
  _ = try meet(
    "of one that stays", in: alone, other, again, registered, at: first.adding(2 * day))
  let found = try meet("found", in: named)
  try tx.db.execute(
    ofATest(
      """
      INSERT INTO findings (project_id, subject, state, opened_at, evidence) VALUES (\(project.rawValue),
      json_object('group', json_object('id', \(found.rawValue))), '{}', 1, '{}')
      """))
  // a call a day later names it, and one of the clock's before changes nothing
  for days: Int64 in [1, 0] {
    _ = try tx.ensureRelease(
      service: app, version: "named again", build: "1", at: first.adding(days * day))
  }
}

/// Whoever has an app names releases without end, so one that nobody registered goes with what hangs on it once no call named
/// it for the kept days, in pages, whatever a page ends after. A registered one stays, a server's, and one with a group a
/// finding is of; a group that was first met in one that goes is of the first of its others, and told from one first met there.
/// The groups that were met in none but such ones have no event of the kept days, and go before them.
@Test(arguments: [1, 2, 3, 1_000]) func releasesThatNobodyRanGoWithWhatHangsOnThem(rows: Int)
  async throws
{
  try await withStore { store, _ in
    try await store.write { tx in try fill(tx) }
    func sweep(before time: Timestamp) async throws -> Swept {
      var all = Swept()
      for _ in 0..<200 {
        let page = try await store.write { tx in
          try tx.sweepPage(eventsBefore: time, aggregatesBefore: time, rows: rows)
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
        "a server's 20000", "found first in named by a finding", "group_releases 3",
        "group_shares 4", "named again 20001", "named by a finding 20000",
        "of one that stays now of named again", "registered 20000", "release_debug_ids 3",
        "release_installs 3",
      ])
    let later = try await sweep(before: first.adding(2 * day))
    #expect(later.releases == 1)
    #expect(later.groups == 0)
    let left = try await store.left()
    #expect(left.contains("of one that stays now of registered"))
  }
}

/// A group whose last event is of a day before the kept ones goes with what hangs on it, in pages, whatever a page ends after,
/// and one of a day later stays, as does one that a finding names, however old. One met again after it went is a new one. The
/// kept days are those of the earlier of the two bounds: a look that is yet to come may hold back the counts, and what they
/// count of a group that went would be of none.
@Test(arguments: [1, 2, 3, 1_000], [(first, first.adding(day)), (first.adding(day), first)])
func aGroupThatNobodyMetInTheKeptDaysGoesWithWhatHangsOnIt(
  rows: Int, _ bounds: (events: Timestamp, aggregates: Timestamp)
) async throws {
  try await withStore { store, _ in
    let (project, app, release) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let app = try tx.ensureService(project: project, name: "ios").id
      return (
        project, app,
        try tx.register(service: app, version: "1", build: "1", commits: [], at: first)
      )
    }
    @Sendable func meet(_ title: String, at time: Timestamp) async throws -> GroupID {
      try await store.write { tx in
        let group = try #require(
          try tx.group(
            service: app, fingerprint: title, title: title, outcome: .crash, release: release,
            at: time))
        _ = try tx.countErrors(
          1, in: group, release: release, instance: "i",
          launch: ReportLaunch(osVersion: "18", deviceModel: "a", appBinaries: [], sampledAt: nil),
          at: time)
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
    let named = try await meet("named by a finding", at: first.adding(-day))
    try await store.write { tx in
      _ = try tx.db.execute(
        ofATest(
          """
          INSERT INTO findings (project_id, subject, state, opened_at, evidence) VALUES (\(project.rawValue),
          json_object('group', json_object('id', \(named.rawValue))), '{}', 1, '{}')
          """))
    }
    var swept = Swept()
    for _ in 0..<200 {
      let page = try await store.write { tx in
        try tx.sweepPage(
          eventsBefore: bounds.events, aggregatesBefore: bounds.aggregates, rows: rows)
      }
      guard let page else { break }
      swept += page
    }
    #expect(swept.groups == 1)
    #expect(try await titles() == ["the day's first moment", "met again", "named by a finding"])
    #expect(try await store.storedRows("group_shares", ["value"]).count == 6)
    #expect(try await store.storedRows("group_releases", ["events"]).count == 3)
    #expect(
      try await meet("the last moment of the day before", at: first.adding(day)) != old)
  }
}

extension WriteTx {
  /// What a release counts of its ids, beside the rows that it has: they are the same whatever a sweep ended after.
  fileprivate func idsCounted(of release: ReleaseID) throws -> [Int] {
    try db.rows(
      ofATest(
        """
        SELECT debug_ids AS counted, (SELECT COUNT(*) FROM release_debug_ids WHERE release_id = releases.id) AS held
        FROM releases WHERE id = \(release.rawValue)
        """)
    ).flatMap { [try $0["counted"], try $0["held"]] }
  }
}

/// A call may name a release between two pages, which then has all that it had: a page leaves none of which it deleted a part.
@Test func aReleaseThatIsNamedAgainBetweenTwoPagesHasAllItsRows() async throws {
  try await withStore { store, _ in
    let versions = ["1", "2", "3"]
    let app = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let app = try tx.ensureService(project: project, name: "ios").id
      let ids = (0..<maxDebugIDsPerRelease).map {
        NamedDebugID(DebugID(kind: .elf, id: String($0 + 0x10000, radix: 16)), binary: nil)
      }
      for version in versions {
        let release = try tx.ensureRelease(service: app, version: version, build: "1", at: first)
        #expect(try tx.addDebugIDs(ids, to: release) == 0)
        for install in 1...3 { _ = try tx.addInstall(Int64(install), to: release, at: first) }
      }
      return app
    }
    let later = first.adding(day)
    let page = try await store.write { tx in
      try tx.sweepPage(eventsBefore: later, aggregatesBefore: later, rows: rowsAPage)
    }
    #expect(page?.releases == 2)
    let named = try await store.write { tx in
      let left: [String] = try tx.db.rows(ofATest("SELECT version FROM releases ORDER BY id"))
        .map { try $0["version"] }
      return try tx.ensureRelease(
        service: app, version: try #require(left.first), build: "1", at: later)
    }
    while try await store.write({ tx in
      try tx.sweepPage(eventsBefore: later, aggregatesBefore: later, rows: rowsAPage)
    }) != nil {}
    let counted = try await store.write { tx in try tx.idsCounted(of: named) }
    #expect(counted == [maxDebugIDsPerRelease, maxDebugIDsPerRelease])
    #expect(try await store.storedRows("releases", ["version"]).count == 1)
    #expect(try await store.storedRows("release_installs", ["install"]).count == 3)
  }
}

/// The same of a group that is met again: it has its shares and its events by release, or it is a new one.
@Test func aGroupThatIsMetAgainBetweenTwoPagesHasAllItsRows() async throws {
  try await withStore { store, _ in
    let titles = ["a", "b", "c"]
    let (app, release) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let app = try tx.ensureService(project: project, name: "ios").id
      return (
        app, try tx.register(service: app, version: "1", build: "1", commits: [], at: first)
      )
    }
    @Sendable func meet(_ title: String, os: String, at time: Timestamp) async throws -> Int {
      try await store.write { tx in
        let group = try #require(
          try tx.group(
            service: app, fingerprint: title, title: title, outcome: .crash, release: release,
            at: time))
        return try tx.countErrors(
          1, in: group, release: release, instance: "i",
          launch: ReportLaunch(osVersion: os, deviceModel: "a", appBinaries: [], sampledAt: nil),
          at: time)
      }
    }
    for title in titles {
      for os in 1...5 { _ = try await meet(title, os: "\(os)", at: first) }
    }
    let later = first.adding(day)
    @Sendable func sweepPage() async throws -> Swept? {
      try await store.write { tx in
        try tx.sweepPage(eventsBefore: later, aggregatesBefore: later, rows: 10)
      }
    }
    // the counts of the events go first; a group has five versions, a model, a release and its own row
    while let page = try await sweepPage(), page.groups == 0 {}
    let left = try await store.storedRows("groups", ["title"]).map {
      String($0[0].dropFirst("TEXT ".count))
    }
    #expect(left == ["c"])
    #expect(try await meet(try #require(left.first), os: "6", at: later) == 6)
    while try await sweepPage() != nil {}
    #expect(try await store.storedRows("groups", ["title"]).count == 1)
    #expect(try await store.storedRows("group_shares", ["value"]).count == 7)
  }
}

/// An app's key has a release meet any number of groups, and a group any number of releases. One of more than a page goes in
/// several, and from the first on nobody can name it or meet it: what comes meanwhile is of a new one, with all that it counts.
@Test func whatIsMoreThanAPageIsNamedAnewFromItsFirstPageOn() async throws {
  try await withStore { store, _ in
    let later = first.adding(day)
    @Sendable func name(_ tx: WriteTx, _ version: String, at time: Timestamp) throws -> ReleaseID {
      let app = try #require(try tx.read.projects().first).id
      let service = try tx.ensureService(project: app, name: "ios").id
      let release = try tx.ensureRelease(
        service: service, version: version, build: "1", at: time)
      _ = try tx.addDebugIDs(
        [NamedDebugID(DebugID(kind: .elf, id: "0a"), binary: nil)], to: release)
      return release
    }
    @Sendable func meet(_ tx: WriteTx, _ title: String, in release: ReleaseID, at time: Timestamp)
      throws -> GroupID
    {
      let project = try #require(try tx.read.projects().first).id
      let service = try tx.ensureService(project: project, name: "ios").id
      let group = try #require(
        try tx.group(
          service: service, fingerprint: title, title: title, outcome: .crash, release: release,
          at: time))
      _ = try tx.countErrors(1, in: group, release: release, instance: "i", launch: nil, at: time)
      return group
    }
    let (old, met) = try await store.write { tx in
      _ = try tx.insertProject(slug: "shop")
      let old = try name(tx, "old", at: first)
      let new = try name(tx, "new", at: later)
      for group in 1...5 {
        for release in [old, new] {
          _ = try meet(tx, "of two \(group)", in: release, at: release == old ? first : later)
        }
      }
      var met: GroupID?
      for version in 1...5 {
        met = try meet(tx, "of five", in: try name(tx, "\(version)", at: later), at: first)
      }
      return (old, try #require(met))
    }
    func sweepPage() async throws -> Swept? {
      try await store.write { tx in
        try tx.sweepPage(eventsBefore: later, aggregatesBefore: later, rows: 2)
      }
    }
    @Sendable func rows(_ tx: WriteTx, _ table: SQL, of id: Int64) throws -> Int {
      try tx.db.value(
        ofATest("SELECT COUNT(*) FROM group_releases WHERE \(sql: table) = \(id)")) ?? 0
    }
    // the first page of the group, then the first of the release, each followed by a call that names it
    while try await store.write({ tx in try rows(tx, "group_id", of: met.rawValue) }) == 5 {
      try #require(try await sweepPage() != nil)
    }
    try await store.write { tx in
      let again = try meet(tx, "of five", in: try name(tx, "1", at: later), at: later)
      #expect(again != met)
      #expect(try rows(tx, "group_id", of: again.rawValue) == 1)
    }
    while try await store.write({ tx in try rows(tx, "release_id", of: old.rawValue) }) == 5 {
      try #require(try await sweepPage() != nil)
    }
    let again = try await store.write { tx in
      let left = try rows(tx, "release_id", of: old.rawValue)
      #expect(left == 3, "a page deletes no more of it than its rows")
      let again = try name(tx, "old", at: later)
      #expect(again != old)
      // a finding of a group that is still to be moved on holds the release that goes no longer
      try tx.db.execute(
        ofATest(
          """
          INSERT INTO findings (project_id, subject, state, opened_at, evidence) SELECT services.project_id,
          json_object('group', json_object('id', groups.id)), '{}', 1, '{}' FROM groups
          JOIN services ON services.id = groups.service_id WHERE first_release_id = \(old.rawValue)
          """))
      return again
    }
    while try await sweepPage() != nil {}
    let counted = try await store.write { tx in
      [try tx.idsCounted(of: again), try tx.idsCounted(of: old)]
    }
    #expect(counted == [[1, 1], []])
    let ofMet = try await store.write { tx in try rows(tx, "group_id", of: met.rawValue) }
    #expect(ofMet == 0)
    let titles = try await store.left().filter { $0.hasPrefix("of two") }
    let moved = (1...5).map { "of two \($0) now of new" }
    #expect(titles == moved)
    #expect(try await store.storedRows("group_releases", ["events"]).count == 6)
  }
}
