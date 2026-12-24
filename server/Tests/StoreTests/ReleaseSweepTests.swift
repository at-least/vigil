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
        "INSERT INTO group_releases VALUES (\(group.rawValue), \(release.rawValue), 1)")
    }
    for os in ["17", "18"] {
      try tx.db.execute("INSERT INTO group_shares VALUES (\(group.rawValue), 'os', \(os), 1)")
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
    """
    INSERT INTO findings (project_id, subject, state, opened_at, evidence) VALUES (\(project.rawValue),
    json_object('group', json_object('id', \(found.rawValue))), '{}', 1, '{}')
    """)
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
        """
        INSERT INTO findings (project_id, subject, state, opened_at, evidence) VALUES (\(project.rawValue),
        json_object('group', json_object('id', \(named.rawValue))), '{}', 1, '{}')
        """)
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

/// A page reads what it deletes, the entries of the index of those left out by a finding, and the findings: no release that
/// stays for another reason, and no group.
@Test func aPageOfReleasesThatNobodyRanReadsNoOther() async throws {
  try await withStore { store, _ in
    let releases = idsListed("[1]")
    let byGroup = "(group_id=?)"
    let ofList = ["SCAN json_each VIRTUAL TABLE INDEX 1:"]
    let cases: [(SQL, [String])] = [
      (
        groupsNobodyMet(since: 1, limit: 10),
        [
          "SEARCH groups USING COVERING INDEX groups_by_day (seen_day<?)",
          "SEARCH findings USING COVERING INDEX findings_by_group (<expr>=?)",
        ]
      ),
      (
        releasesNobodyNamed(since: 1, limit: 10),
        [
          "SEARCH releases USING COVERING INDEX releases_unregistered (seen_day<?)",
          "SCAN findings USING COVERING INDEX findings_by_group",
          "SEARCH group_releases USING COVERING INDEX sqlite_autoindex_group_releases_1 \(byGroup)",
          "SCAN named",
        ]
      ),
      (
        groupsFirstMet(in: releases, limit: 10),
        ["SEARCH groups USING COVERING INDEX groups_by_first_release (first_release_id=?)"] + ofList
      ),
      (
        unregisteredReleasesQuery(of: ServiceID(rawValue: 1), madeOn: 1),
        [
          "SEARCH releases USING COVERING INDEX releases_unregistered_by_day (service_id=? AND made_day=?)"
        ]
      ),
    ]
    for (statement, steps) in cases {
      let read = try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: statement)")
        .flatMap { $0 }.map { String($0.dropFirst("TEXT ".count)) }
        .filter { $0.hasPrefix("SEARCH ") || $0.hasPrefix("SCAN ") }
      #expect(read == steps, "\(statement.text)")
    }
    let writes: [SQL] = [
      "DELETE FROM groups WHERE id IN (\(sql: releases))", groupsMovedOn(releases),
      "DELETE FROM releases WHERE id IN (\(sql: releases))",
    ]
    for statement in writes {
      let scanned = try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: statement)")
        .flatMap { $0 }.filter { $0.hasPrefix("TEXT SCAN ") && !$0.contains("json_each") }
      #expect(scanned == [], "\(statement.text)")
    }
  }
}
