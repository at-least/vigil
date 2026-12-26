public import Domain
import OneSQLite

/// A release of an app's that nobody registered: any copy of the app may name one, and only one that CI registered becomes
/// a deploy. A server's, whose build is empty, is its deploy all the same. The partial index `releases_unregistered` and
/// the queries that use it say it in the same words.
let isUnregistered: SQL = "registered_at IS NULL AND build <> ''"

/// Every other release: those that may be a deploy. The partial index `releases_registered` says it in the same words.
let isRegisteredOrAServers: SQL = "(registered_at IS NOT NULL OR build = '')"

extension WriteTx {
  /// Deletes the next page of the groups that no event was counted of since `day` began, of which no count by the hour is left
  /// and that no finding names, with what hangs on them, `rows` rows at the most: nil once none is left. Their reports and the
  /// counts of their events by the minute are swept before them. One that is met again is a new one.
  func sweepGroups(before day: Int64, rows: Int) throws -> Swept? {
    let going: [Int64] = try db.rows(groupsNobodyMet(since: day, limit: rows)).map { try $0["id"] }
    return going.isEmpty ? nil : try deleteGroups(going, rows: rows)
  }

  /// Deletes the groups with what hangs on them, `rows` rows at the most.
  private func deleteGroups(_ going: [Int64], rows: Int) throws -> Swept {
    let groups = idsListed(try storedJSON(going))
    var swept = Swept()
    var left = rows
    for table in ofAGroup {
      left -= try db.execute(table.deletion(of: groups, limit: left))
      guard left > 0 else { return swept }
    }
    swept.groups = try db.execute("DELETE FROM groups WHERE id IN (\(sql: groups) LIMIT \(left))")
    return swept
  }

  /// Deletes the next page of the releases that nobody registered, that no call named since `day` began and that no finding's
  /// group was met in, with what hangs on them, the counts by the hour among it, `rows` rows at the most: nil once none is left.
  /// Their events, runs and counts by the minute are swept before them, being older than their last call. A group first met in
  /// one is from then on of the first of its other releases, and new in none (`isNewIn`); one that was met in none but such ones
  /// goes with them, whichever way it was counted.
  func sweepReleases(before day: Int64, rows: Int) throws -> Swept? {
    let going: [Int64] = try db.rows(releasesNobodyNamed(since: day, limit: rows)).map {
      try $0["id"]
    }
    guard !going.isEmpty else { return nil }
    let releases = idsListed(try storedJSON(going))
    var swept = Swept()
    var left = rows
    left -= try db.execute(groupReleasesOfARelease.deletion(of: releases, limit: left))
    guard left > 0 else { return swept }
    left -= try deleteGroupHours(groupHoursOfARelease.deletion(of: releases, limit: left))
    guard left > 0 else { return swept }
    let met: [Int64] = try db.rows(groupsFirstMet(in: releases, limit: left)).map { try $0["id"] }
    if !met.isEmpty {
      left -= try db.execute(groupsMovedOn(idsListed(try storedJSON(met))))
      guard left > 0 else { return swept }
      let alone: [Int64] = try db.rows(groupsLeft(of: met, in: releases)).map { try $0["id"] }
      // the next page has the releases' other groups, and then the releases
      return alone.isEmpty ? swept : try deleteGroups(alone, rows: left)
    }
    for table in ofARelease {
      left -= try db.execute(table.deletion(of: releases, limit: left))
      guard left > 0 else { return swept }
    }
    swept.releases = try db.execute(
      "DELETE FROM releases WHERE id IN (\(sql: releases) LIMIT \(left))")
    return swept
  }
}

/// What a group has beside its reports and the counts of its events by the minute, which are swept, and those by the hour, of
/// which it has none by then.
let ofAGroup: [ReferringTable] = [
  .init(name: "group_shares", column: "group_id"),
  .init(name: "group_releases", column: "group_id"),
]

/// What says that a group was met in a release, by either way of counting.
let groupReleasesOfARelease = ReferringTable(name: "group_releases", column: "release_id")
let groupHoursOfARelease = ReferringTable(
  name: "group_hours", column: "release_id", key: "group_id, release_id, hour")

/// The groups that a page of `sweepGroups` takes. The `+` lets a finding be sought in `findings_by_group`, whose values are of
/// no column.
func groupsNobodyMet(since day: Int64, limit: Int) -> SQL {
  """
  SELECT id FROM groups WHERE has_hours = 0 AND seen_day < \(day)
  AND NOT EXISTS (SELECT 1 FROM findings WHERE json_extract(subject, '$.group.id') = +groups.id) LIMIT \(limit)
  """
}

/// What a release has beside its events and counts by the minute, which are swept, and its groups.
let ofARelease: [ReferringTable] = [
  .init(name: "release_installs", column: "release_id"),
  .init(name: "release_debug_ids", column: "release_id", key: "release_id, kind, debug_id"),
  .init(name: "run_hours", column: "release_id", key: "end_id, release_id, hour"),
  .init(name: "launch_hours", column: "release_id", key: "release_id, hour"),
]

/// The ids of a JSON list, as rows.
func idsListed(_ json: String) -> SQL { "SELECT value FROM json_each(\(json))" }

/// The releases that a page of `sweepReleases` takes. A finding's group keeps its first release though nothing is counted of it
/// any more, as the hours in which it was met go after `countedDays` and the finding does not. What the findings name is read
/// once and from their side, as they are few and a release may have any number of groups.
func releasesNobodyNamed(since day: Int64, limit: Int) -> SQL {
  """
  WITH named AS MATERIALIZED (SELECT group_releases.release_id FROM findings CROSS JOIN group_releases
  ON group_releases.group_id = json_extract(findings.subject, '$.group.id')
  UNION SELECT group_hours.release_id FROM findings CROSS JOIN group_hours
  ON group_hours.group_id = json_extract(findings.subject, '$.group.id')
  UNION SELECT groups.first_release_id FROM findings CROSS JOIN groups
  ON groups.id = json_extract(findings.subject, '$.group.id'))
  SELECT id FROM releases INDEXED BY releases_unregistered WHERE \(sql: isUnregistered)
  AND seen_day < \(day)
  AND id NOT IN (SELECT release_id FROM named) LIMIT \(limit)
  """
}

func groupsFirstMet(in releases: SQL, limit: Int) -> SQL {
  "SELECT id FROM groups WHERE first_release_id IN (\(sql: releases)) LIMIT \(limit)"
}

/// Those of the groups that `groupsMovedOn` left as they were.
func groupsLeft(of met: [Int64], in releases: SQL) throws -> SQL {
  """
  SELECT id FROM groups WHERE id IN (\(sql: idsListed(try storedJSON(met)))) AND first_release_id IN (\(sql: releases))
  """
}

/// Of groups that no row says any more to be met in the releases that go, those with a row in another release: one with none
/// stays as it is, and `sweepReleases` deletes it.
func groupsMovedOn(_ groups: SQL) -> SQL {
  """
  UPDATE groups SET first_release_is_swept = 1,
  first_release_id = MIN(IFNULL(met.by_release, met.by_hour), IFNULL(met.by_hour, met.by_release))
  FROM (SELECT going.value AS id,
  (SELECT MIN(release_id) FROM group_releases WHERE group_id = going.value) AS by_release,
  (SELECT MIN(release_id) FROM group_hours WHERE group_id = going.value) AS by_hour
  FROM (\(sql: groups)) AS going) AS met
  WHERE groups.id = met.id AND IFNULL(met.by_release, met.by_hour) IS NOT NULL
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
