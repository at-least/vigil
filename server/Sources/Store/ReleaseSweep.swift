public import Domain
import OneSQLite

/// A release of an app's that nobody registered: any copy of the app may name one, and only one that CI registered becomes
/// a deploy. A server's, whose build is empty, is its deploy all the same. The partial index `releases_unregistered` and
/// the queries that use it say it in the same words.
let isUnregistered: SQL = "registered_at IS NULL AND build <> ''"

/// Every other release: those that may be a deploy. The partial index `releases_registered` says it in the same words.
let isRegisteredOrAServers: SQL = "(registered_at IS NOT NULL OR build = '')"

/// The version of a release that goes in more than one page, which no caller can name (`releaseText` refuses an empty one). Its
/// build is its id then.
let versionOfNoCaller = ""

extension WriteTx {
  /// Deletes the next page of the groups that no event was counted of since `day` began and that no finding names, with what
  /// hangs on them: nil once none is left. Their reports and the counts of their events are swept before them. A group goes whole,
  /// with all that hangs on it, in one page, so one that is met again has all that it had or is a new one.
  ///
  /// One that more than `rows` releases met has pages of its own (`rowsAPage` says why): the first gives it a fingerprint that no
  /// error has, so one that is met again is a new one from then on.
  func sweepGroups(before day: Int64, rows: Int) throws -> Swept? {
    let going: [Int64] = try db.rows(groupsNobodyMet(since: day, limit: rows)).map {
      try $0["id"]
    }
    guard let first = going.first else { return nil }
    let ofReleases = ReferringTable(name: "group_releases", column: "group_id")
    var whole: [Int64] = []
    var left = rows
    for group in going where left > 0 {
      let releases = try count(releasesThatMet(group, limit: rows + 1))
      guard releases <= rows else { break }
      left -= try count(sharesOf(group)) + releases + 1
      whole.append(group)
    }
    guard !whole.isEmpty else {
      try db.execute("UPDATE groups SET fingerprint = \("swept \(first)") WHERE id = \(first)")
      try db.execute(ofReleases.deletion(of: "\(first)", limit: rows))
      return Swept()
    }
    let groups = idsListed(try storedJSON(whole))
    try db.execute(ofReleases.deletion(of: groups, limit: .max))
    try db.execute(
      ReferringTable(name: "group_shares", column: "group_id").deletion(of: groups, limit: .max))
    var swept = Swept()
    swept.groups = try db.execute("DELETE FROM groups WHERE id IN (\(sql: groups))")
    return swept
  }

  /// Deletes the next page of the releases that nobody registered, that no call named since `day` began and that no finding's
  /// group was met in, with what hangs on them: nil once none is left. Their events and counts are swept before them, being older
  /// than their last call, and so is each group that was met in none but such ones, as `sweepGroups` ended before. A group first
  /// met in one is from then on of the first of its other releases, and new in none (`isNewIn`). A release goes whole, with all
  /// that hangs on it, in one page, so one that is named again has all that it had or is a new one.
  ///
  /// One that more than `rows` groups were met in has pages of its own (`rowsAPage` says why): the first gives it a name that no
  /// call can (`versionOfNoCaller`), so one that is named again is a new one from then on.
  func sweepReleases(before day: Int64, rows: Int) throws -> Swept? {
    let going: [(id: Int64, ids: Int)] = try db.rows(releasesNobodyNamed(since: day, limit: rows))
      .map { (id: try $0["id"], ids: try $0["debug_ids"]) }
    guard let first = going.first?.id else { return nil }
    var whole: [Int64] = []
    var left = rows
    for release in going where left > 0 {
      let groups = try count(groupsMet(in: release.id, limit: rows + 1))
      guard groups <= rows else { break }
      left -= 2 * groups + release.ids + liveInstalls + 1
      whole.append(release.id)
    }
    guard !whole.isEmpty else {
      try db.execute(
        "UPDATE releases SET version = \(versionOfNoCaller), build = \("\(first)") WHERE id = \(first)"
      )
      try takeOut(of: [first], groups: rows)
      return Swept()
    }
    try takeOut(of: whole, groups: .max)
    let releases = idsListed(try storedJSON(whole))
    for table in ofARelease { try db.execute(table.deletion(of: releases, limit: .max)) }
    var swept = Swept()
    swept.releases = try db.execute("DELETE FROM releases WHERE id IN (\(sql: releases))")
    return swept
  }

  /// Takes the first `most` groups that were met in the releases out of them, and moves those on that were first met there.
  private func takeOut(of releases: [Int64], groups most: Int) throws {
    let releases = idsListed(try storedJSON(releases))
    let met: [Int64] = try db.rows(
      "SELECT group_id FROM group_releases WHERE release_id IN (\(sql: releases)) LIMIT \(most)"
    ).map { try $0["group_id"] }
    let groups = idsListed(try storedJSON(met))
    try db.execute(
      "DELETE FROM group_releases WHERE group_id IN (\(sql: groups)) AND release_id IN (\(sql: releases))"
    )
    try db.execute(groupsMovedOn(groups, from: releases))
  }

  private func count(_ rows: SQL) throws -> Int {
    try db.value("SELECT COUNT(*) FROM (\(sql: rows))") ?? 0
  }
}

/// The groups that a page of `sweepGroups` takes. The `+` lets a finding be sought in `findings_by_group`, whose values are of
/// no column.
func groupsNobodyMet(since day: Int64, limit: Int) -> SQL {
  """
  SELECT id FROM groups WHERE seen_day < \(day)
  AND NOT EXISTS (SELECT 1 FROM findings WHERE json_extract(subject, '$.group.id') = +groups.id) LIMIT \(limit)
  """
}

func releasesThatMet(_ group: Int64, limit: Int) -> SQL {
  "SELECT 1 FROM group_releases WHERE group_id = \(group) LIMIT \(limit)"
}

func sharesOf(_ group: Int64) -> SQL { "SELECT 1 FROM group_shares WHERE group_id = \(group)" }

/// What a release has beside its events and counts, which are swept, and its groups.
let ofARelease: [ReferringTable] = [
  .init(name: "release_installs", column: "release_id"),
  .init(name: "release_debug_ids", column: "release_id", key: "release_id, kind, debug_id"),
]

/// The ids of a JSON list, as rows.
func idsListed(_ json: String) -> SQL { "SELECT value FROM json_each(\(json))" }

/// The releases that a page of `sweepReleases` takes. What the findings name is read once and from their side, as they are
/// few and a release may have any number of groups. One that a page has begun goes on, though a finding came to name a group that
/// was met in it: nobody can be told its name any more.
func releasesNobodyNamed(since day: Int64, limit: Int) -> SQL {
  """
  WITH named AS MATERIALIZED (SELECT group_releases.release_id FROM findings CROSS JOIN group_releases
  ON group_releases.group_id = json_extract(findings.subject, '$.group.id'))
  SELECT id, debug_ids FROM releases INDEXED BY releases_unregistered WHERE \(sql: isUnregistered) AND seen_day < \(day)
  AND (version = \(versionOfNoCaller) OR id NOT IN (SELECT release_id FROM named)) LIMIT \(limit)
  """
}

func groupsMet(in release: Int64, limit: Int) -> SQL {
  "SELECT 1 FROM group_releases WHERE release_id = \(release) LIMIT \(limit)"
}

/// Of the listed groups, whose rows of `group_releases` in the releases are deleted already, those that were first met in one of
/// them. Each has a row in another release: where it had none, its last event would be older than the last call of a release that
/// goes, and `sweepGroups` would have taken it. So a group of none is a fault, and its NULL is refused by the column.
func groupsMovedOn(_ groups: SQL, from releases: SQL) -> SQL {
  """
  UPDATE groups SET first_release_is_swept = 1,
  first_release_id = (SELECT MIN(release_id) FROM group_releases WHERE group_id = groups.id)
  WHERE id IN (\(sql: groups)) AND first_release_id IN (\(sql: releases))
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
