public import Domain
import OneSQLite

/// A release of an app's that nobody registered: any copy of the app may name one. A server's, whose build is empty, is named by
/// a server's key alone. The partial index `releases_unregistered` and
/// the queries that use it say it in the same words.
let isUnregistered: SQL = "registered_at IS NULL AND build <> ''"

/// Every other release. The partial index `releases_registered` says it in the same words.
let isRegisteredOrAServers: SQL = "(registered_at IS NOT NULL OR build = '')"

/// The version of a release that the sweep has begun to delete, which no caller can name (`releaseText` refuses an empty one). Its
/// build is its id then.
let versionOfNoCaller = ""

extension WriteTx {
  /// Deletes the next page of the groups that no event was counted of since `day` began, of which no count by the hour is left,
  /// `rows` at the most: nil once none is left. Their reports are swept before them. One that is met again is a new one. One that a
  /// problem is of stays as long as that does.
  func sweepGroups(before day: Int64, rows: Int) throws -> Swept? {
    let going: [Int64] = try db.rows(groupsNobodyMet(since: day, limit: rows)).map { try $0["id"] }
    return going.isEmpty ? nil : try deleteGroups(going)
  }

  private func deleteGroups(_ going: [Int64]) throws -> Swept {
    var swept = Swept()
    swept.groups = try db.execute(
      "DELETE FROM groups WHERE id IN (\(sql: idsListed(try storedJSON(going))))")
    return swept
  }

  /// Deletes the next page of the releases that nobody registered, that no call named since `day` began,
  /// with what hangs on them, the counts by the hour among it, `rows` rows at the most: nil once none is left.
  /// Their reports and runs are swept before them, being older than their last call. A group first met in one is from then on
  /// of the first of its other releases; one that was met in none but such ones goes with them.
  ///
  /// A release goes whole in one page, so a call that names it between two finds all of it or makes a new one. One with more rows
  /// than a page may take has pages of its own (`sweepAPage`).
  func sweepReleases(before day: Int64, rows: Int) throws -> Swept? {
    let going: [Int64] = try db.values(releasesNobodyNamed(since: day, limit: rows))
    guard let first = going.first else { return nil }
    let groups = ReferringTable(name: "groups", column: "first_release_id")
    let whole = try firstOnesThatFit(
      going, with: [groupHoursOfARelease, groups] + ofARelease, rows: rows
    ).owners
    guard !whole.isEmpty else { return try sweepAPage(ofRelease: first, rows: rows) }
    let releases = idsListed(try storedJSON(whole))
    _ = try deleteGroupHours(groupHoursOfARelease.deletion(of: releases, limit: rows))
    let met: [Int64] = try db.values(groupsFirstMet(in: releases, limit: rows))
    var swept = try takeOut(met, of: releases)
    for table in ofARelease { try db.execute(table.deletion(of: releases, limit: rows)) }
    swept.releases = try db.execute("DELETE FROM releases WHERE id IN (\(sql: releases))")
    return swept
  }

  /// Deletes a page of a release that has more rows than one may take, and the release with its last. The first page gives it a name
  /// that no call can have, so what names it from then on makes a new one, with counts of its own. A group that was met in it goes
  /// out of it whole, with all its hours there, so one that is met again between two pages has them all or none of them.
  private func sweepAPage(ofRelease release: Int64, rows: Int) throws -> Swept {
    try db.execute(
      """
      UPDATE releases SET version = \(versionOfNoCaller), build = \("\(release)")
      WHERE id = \(release) AND version <> \(versionOfNoCaller)
      """)
    let releases: SQL = "\(release)"
    let met = try groupsWithHours(in: release, atMost: rows)
    var (whole, left) = try firstOnesThatFit(
      met, with: [hoursOfAGroup], where: " AND release_id = \(release)", rows: rows)
    if whole.isEmpty, let first = met.first {
      // a group has a row a day of `countedDays` in one release, so in a page of `rowsAPage` it fits
      (whole, left) = ([first], 0)
    }
    var swept = Swept()
    if !whole.isEmpty {
      let groups = idsListed(try storedJSON(whole))
      _ = try deleteGroupHours(
        "DELETE FROM group_hours WHERE group_id IN (\(sql: groups)) AND release_id = \(release)")
      swept += try takeOut(whole, of: releases)
    }
    guard left > 0 else { return swept }
    guard try groupsWithHours(in: release, atMost: 1).isEmpty else { return swept }
    // those that have no hour in it any more: the counts of a year ago have gone before
    let first: [Int64] = try db.values(groupsFirstMet(in: releases, limit: left))
    swept += try takeOut(first, of: releases)
    left -= first.count
    for table in ofARelease where left > 0 {
      left -= try db.execute(table.deletion(of: releases, limit: left))
    }
    if left > 0 { swept.releases = try db.execute("DELETE FROM releases WHERE id = \(release)") }
    return swept
  }

  /// The first of the owners that go whole in one page, each with its row and those of the tables that refer to it, and the rows that
  /// the page has left then. One statement counts them all and ends in each table at the page's bound: one a release took a page
  /// of small ones ten times as long.
  private func firstOnesThatFit(
    _ owners: [Int64], with tables: [ReferringTable], where also: SQL = "", rows: Int
  ) throws -> (owners: [Int64], left: Int) {
    // lookup: how many rows refer to an owner
    var referring: [Int64: Int] = [:]
    for row in try db.rows(
      rowsReferring(to: try storedJSON(owners), in: tables, where: also, limit: rows))
    { referring[try row["owner"]] = try row["count"] }
    var left = rows
    let fitting = owners.prefix { owner in
      let count = referring[owner, default: 0]
      guard count < left else { return false }
      left -= count + 1
      return true
    }
    return (Array(fitting), left)
  }

  /// The groups of the first `count` rows of `group_hours` of the release, each once.
  private func groupsWithHours(in release: Int64, atMost count: Int) throws -> [Int64] {
    // lookup: whether a group came already; the answer has the order of the query
    var seen: Set<Int64> = []
    return try db.values(groupsMet(in: release, limit: count)).filter { seen.insert($0).inserted }
  }

  /// Of the groups, which have no hour in the releases any more, those that were first met in one of them are from now on of the first
  /// of their other releases, or go where they have none.
  private func takeOut(_ groups: [Int64], of releases: SQL) throws -> Swept {
    let met: [Int64] = try db.values(groupsLeft(of: groups, in: releases))
    guard !met.isEmpty else { return Swept() }
    try db.execute(groupsMovedOn(idsListed(try storedJSON(met))))
    let alone: [Int64] = try db.values(groupsLeft(of: met, in: releases))
    return alone.isEmpty ? Swept() : try deleteGroups(alone)
  }
}

/// What says that a group was met in a release.
let groupHoursOfARelease = ReferringTable(
  name: "group_hours", column: "release_id", key: "group_id, release_id, hour")

/// A group's own rows of the same.
private let hoursOfAGroup = ReferringTable(name: "group_hours", column: "group_id")

/// The groups that a page of `sweepGroups` takes.
func groupsNobodyMet(since day: Int64, limit: Int) -> SQL {
  """
  SELECT id FROM groups WHERE has_hours = 0 AND seen_day < \(day)
  AND NOT EXISTS (SELECT 1 FROM problems WHERE group_id = groups.id) LIMIT \(limit)
  """
}

/// What a release has beside its reports and runs, which are swept, and its groups.
let ofARelease: [ReferringTable] = [
  .init(name: "first_installs", column: "release_id", key: "release_id, instance"),
  .init(name: "release_debug_ids", column: "release_id", key: "release_id, kind, debug_id"),
  .init(name: "awaited", column: "release_id"),
  .init(name: "run_hours", column: "release_id", key: "end_id, release_id, hour"),
  .init(name: "launch_hours", column: "release_id", key: "release_id, hour"),
]

/// How many rows of the tables refer to each of a JSON list of owners, in the list's order and up to `limit` rows of each table: past
/// those an owner's count is short, and the owners up to it have more than `limit` rows together.
func rowsReferring(to owners: String, in tables: [ReferringTable], where also: SQL, limit: Int)
  -> SQL
{
  let rows = tables.map { table -> SQL in
    """
    SELECT * FROM (SELECT going.value AS owner FROM json_each(\(owners)) AS going CROSS JOIN \(identifier: table.name)
    ON \(identifier: table.column) = going.value\(sql: also) LIMIT \(limit))
    """
  }
  let all = rows.dropFirst().reduce(rows[0]) { "\(sql: $0) UNION ALL \(sql: $1)" }
  return "SELECT owner, COUNT(*) AS count FROM (\(sql: all)) GROUP BY owner"
}

/// The groups of the first rows of `group_hours` of the release.
func groupsMet(in release: Int64, limit: Int) -> SQL {
  "SELECT group_id FROM group_hours WHERE release_id = \(release) LIMIT \(limit)"
}

/// The ids of a JSON list, as rows.
func idsListed(_ json: String) -> SQL { "SELECT value FROM json_each(\(json))" }

/// The releases that a page of `sweepReleases` takes.
func releasesNobodyNamed(since day: Int64, limit: Int) -> SQL {
  """
  SELECT id FROM releases INDEXED BY releases_unregistered WHERE \(sql: isUnregistered)
  AND seen_day < \(day) LIMIT \(limit)
  """
}

func groupsFirstMet(in releases: SQL, limit: Int) -> SQL {
  "SELECT id FROM groups WHERE first_release_id IN (\(sql: releases)) LIMIT \(limit)"
}

/// Those of the groups that were first met in the releases: after `groupsMovedOn`, the ones that it left as they were.
func groupsLeft(of met: [Int64], in releases: SQL) throws -> SQL {
  """
  SELECT id FROM groups WHERE id IN (\(sql: idsListed(try storedJSON(met)))) AND first_release_id IN (\(sql: releases))
  """
}

/// Of groups that no row says any more to be met in the releases that go, those with a row in another release, or with a problem, which
/// was opened in a release that stays: one with neither stays as it is, and `takeOut` deletes it.
func groupsMovedOn(_ groups: SQL) -> SQL {
  """
  UPDATE groups SET first_release_is_swept = 1,
  first_release_id = met.first_release_id
  FROM (SELECT going.value AS id, COALESCE((SELECT MIN(release_id) FROM group_hours WHERE group_id = going.value),
  (SELECT release_id FROM problems WHERE group_id = going.value)) AS first_release_id
  FROM (\(sql: groups)) AS going) AS met
  WHERE groups.id = met.id AND met.first_release_id IS NOT NULL
  """
}

extension ReadTx {
  public func hasRelease(service: ServiceID, _ name: ReleaseName) throws -> Bool {
    try db.row(
      """
      SELECT 1 FROM releases WHERE service_id = \(service.rawValue) AND version = \(name.version) AND build = \(name.build)
      """) != nil
  }

  /// How many releases of the service that nobody has registered were first named on the day.
  public func unregisteredReleases(of service: ServiceID, madeOn day: Int64) throws -> Int {
    try db.value(unregisteredReleasesQuery(of: service, madeOn: day)) ?? 0
  }
}

/// The read of `ReadTx.unregisteredReleases`, of an index's entries alone: `maxNewReleasesPerDay` at the most.
func unregisteredReleasesQuery(of service: ServiceID, madeOn day: Int64) -> SQL {
  """
  SELECT COUNT(*) FROM releases INDEXED BY releases_unregistered_by_day WHERE \(sql: isUnregistered)
  AND service_id = \(service.rawValue) AND made_day = \(day)
  """
}
