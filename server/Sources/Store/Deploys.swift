public import Domain
import Foundation
import OneSQLite

/// A deploy whose verification looks now.
public struct DueDeploy: Equatable, Sendable {
  public var id: DeployID
  public var projectID: ProjectID
  public var serviceID: ServiceID
  public var releaseID: ReleaseID
  public var watched: WatchedDeploy
}

/// One group's events in a look's windows.
public struct GroupWindowCount: Equatable, Sendable {
  public var group: GroupID
  public var kind: FaultKind
  /// Its first production report is in the deployed release.
  public var isNew: Bool
  /// Its newest finding no look of this deploy opened was verified by an earlier deploy, and not error_rate's.
  public var wasVerified: Bool
  /// A finding names it, whatever the rule and the state.
  public var isNamed: Bool
  public var before: Int
  public var after: Int
}

/// The groups with events in a look's window after, as far as the look has a use for them.
public struct WindowGroups: Equatable, Sendable {
  public var read: [GroupWindowCount]
  /// The new ones without a finding that are not in `read`, each with no more events than those of its kind there that
  /// no finding names either.
  public var unread: NewErrorsLeftOut
}

/// What a deploy's range is computed from.
public struct RangeInputs: Equatable, Sendable {
  /// The release's registered commits, newest first; nil when it was never registered.
  public var commits: [CommitSHA]?
  /// Whether a deploy came before it in the service.
  public var hasPrevious: Bool
  /// The previous deploy's release's commits, nil when it was never registered or there is none.
  public var previousCommits: [CommitSHA]?
}

/// What `WatchedDeploy(row:)` reads, of `deploys` joined with its release's `services` row.
let watchedColumns: SQL = """
  deploys.at, services.kind, deploys.previous_id IS NULL AS is_baseline,
  (SELECT MIN(next.at) FROM deploys AS next WHERE next.previous_id = deploys.id) AS replaced_at
  """

extension WatchedDeploy {
  init(row: SQLiteRow) throws {
    self.init(
      at: try row.raw("at"), kind: try row.raw("kind"), isBaseline: try row["is_baseline"],
      replacedAt: (try row["replaced_at"] as Int64?).map(Timestamp.init(rawValue:)))
  }
}

/// When a watching deploy looks next, as the index over the watching ones holds it: SQLite uses that index for a query of
/// the same words alone, so each query says them by these names.
let nextLookAt: SQL = "json_extract(verification, '$.watching.nextLookAt')"

/// A watching deploy's row, as the partial index over them says it.
let isWatching: SQL = "\(sql: nextLookAt) IS NOT NULL"

/// The commits the release registered, none of one never registered: asked of in SQL, as they may be megabytes.
func registeredCommits(of release: ReleaseID) -> SQL {
  """
  SELECT registered.value FROM releases, json_each(releases.commits) AS registered
  WHERE releases.id = \(release.rawValue)
  """
}

/// The ids of the service's releases but `release`.
func otherReleases(of service: ServiceID, than release: ReleaseID) -> SQL {
  "SELECT id FROM releases WHERE service_id = \(service.rawValue) AND id <> \(release.rawValue)"
}

/// The sums of the exposure of `releases`, the ids or the query of them, in the minutes: both name the service, which
/// the key of `exposure_minutes` begins with.
func exposureQuery(service: ServiceID, releases: SQL, minutes: ClosedRange<Int64>) -> SQL {
  """
  SELECT \(sql: exposureSums) FROM exposure_minutes WHERE service_id = \(service.rawValue)
  AND release_id IN (\(sql: releases)) AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)
  """
}

extension ReadTx {
  /// The deploys still watching whose next look is due at `now`, the longest due first, at most `limit`.
  public func dueDeploys(now: Timestamp, limit: Int) throws -> [DeployID] {
    try db.rows(dueDeploysQuery(now: now, limit: limit)).map { try $0.raw("id") }
  }

  /// The deploy as its look reads it, beside the writer and again in its write: the service's next deploy may have been
  /// made since, and ends its window.
  public func dueDeploy(_ id: DeployID) throws -> DueDeploy {
    guard
      let row = try db.row(dueDeployQuery(id))
    else { throw StoreError.noDeploy(id) }
    return DueDeploy(
      id: try row.raw("id"), projectID: try row.raw("project_id"),
      serviceID: try row.raw("service_id"), releaseID: try row.raw("release_id"),
      watched: try WatchedDeploy(row: row))
  }

  /// The exposure of `release` in the minutes `after`, and of the service's other releases in the
  /// minutes `before`.
  public func exposures(
    service: ServiceID, release: ReleaseID, before: ClosedRange<Int64>, after: ClosedRange<Int64>
  ) throws -> (before: Exposure, after: Exposure) {
    func exposure(of releases: SQL, in minutes: ClosedRange<Int64>) throws -> Exposure {
      let row = try db.row(exposureQuery(service: service, releases: releases, minutes: minutes))
      guard let row else {
        fatalError(
          "the sums of a release's exposure answered no row, where an aggregate with no GROUP BY answers one"
        )
      }
      return try Exposure(sums: row)
    }
    return (
      try exposure(of: otherReleases(of: service, than: release), in: before),
      try exposure(of: "\(release.rawValue)", in: after)
    )
  }

  /// The units of the service's exposure in the minutes, over all its releases.
  public func exposedUnits(service: ServiceID, minutes: ClosedRange<Int64>) throws -> Counted {
    guard
      let row = try db.row(
        """
        SELECT \(sql: exposureSums) FROM exposure_minutes WHERE service_id = \(service.rawValue)
        AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)
        """)
    else {
      fatalError(
        "the sums of a service's exposure answered no row, where an aggregate with no GROUP BY answers one"
      )
    }
    return try Exposure(sums: row).units
  }

  /// The groups with events of `deploy`'s release in the minutes `after`, by id, with their events in the service's other
  /// releases in the minutes `before`: those a finding names; of those new in the release that none names the
  /// `newOfAKind` of each kind with the most events, and how many more there are; and of the older ones those with events
  /// enough to have risen (`roseMinCount`). An app's key is enough to make any number of groups, so what a look has no
  /// use for is left to the query.
  public func windowGroups(
    deploy: DeployID, release: ReleaseID, before: ClosedRange<Int64>, after: ClosedRange<Int64>,
    newOfAKind: Int
  ) throws -> WindowGroups {
    var groups = WindowGroups(read: [], unread: .none)
    for row in try db.rows(
      windowGroupsQuery(
        deploy: deploy, release: release, before: before, after: after, newOfAKind: newOfAKind))
    {
      let kind = FaultKind(ofGroup: try row.raw("outcome"))
      groups.read.append(
        GroupWindowCount(
          group: try row.raw("id"), kind: kind, isNew: try row["is_new"],
          wasVerified: try row["was_verified"], isNamed: try row["is_named"],
          before: try row["before"], after: try row["after"]))
      // each of its kind's says the same
      let more: Int = try row["more"]
      switch kind {
      case .loggedError: groups.unread.loggedErrors = max(groups.unread.loggedErrors, more)
      case .crashOrHang, .operation:
        groups.unread.crashesAndHangs = max(groups.unread.crashesAndHangs, more)
      }
    }
    return groups
  }

  /// What the findings of the service's operations name, each once: an operation has a finding for each of its faults.
  public func namedOperations(of service: ServiceID) throws -> [FindingSubject] {
    try db.rows(
      """
      SELECT DISTINCT subject FROM findings
      WHERE json_extract(subject, '$.operation.service') = \(service.rawValue)
      """
    ).map { try $0.json("subject") }
  }

  /// The deploy of `release` and the one after it, the deploys whose range its registration decides.
  public func deploysRangedBy(release: ReleaseID) throws -> [DeployID] {
    try db.rows(deploysRangedByQuery(release)).map { try $0.raw("id") }
  }

  public func rangeInputs(of deploy: DeployID) throws -> RangeInputs {
    guard
      let row = try db.row(
        """
        SELECT releases.commits, deploys.previous_id IS NOT NULL AS has_previous,
        (SELECT previous.commits FROM deploys AS before
        JOIN releases AS previous ON previous.id = before.release_id
        WHERE before.id = deploys.previous_id) AS previous_commits
        FROM deploys JOIN releases ON releases.id = deploys.release_id WHERE deploys.id = \(deploy.rawValue)
        """)
    else { throw StoreError.noDeploy(deploy) }
    return RangeInputs(
      commits: try commits(try row["commits"]),
      hasPrevious: try row["has_previous"],
      previousCommits: try commits(try row["previous_commits"]))
  }

  private func commits(_ stored: String?) throws -> [CommitSHA]? {
    try stored.map { try decoded([CommitSHA].self, $0) }
  }
}

extension WriteTx {
  public func setVerification(_ verification: Verification, of deploy: DeployID) throws {
    try db.execute(
      """
      UPDATE deploys SET verification = \(try storedJSON(verification)) WHERE id = \(deploy.rawValue)
      """)
  }

  /// Sets when a watching deploy looks next, and leaves the rest of its verification as it stands.
  public func setNextLook(_ time: Timestamp, of deploy: DeployID) throws {
    try db.execute(
      """
      UPDATE deploys SET verification = json_set(verification, '$.watching.nextLookAt', \(time.rawValue))
      WHERE id = \(deploy.rawValue) AND \(sql: isWatching)
      """)
  }

  public func setRange(_ range: CommitRange, of deploy: DeployID) throws {
    try db.execute(
      """
      UPDATE deploys SET range = \(try storedJSON(range)) WHERE id = \(deploy.rawValue)
      """)
  }

  /// Registers the release's commits, newest first, adding the release; answers its id.
  public func register(
    service: ServiceID, version: String, build: String, commits: [CommitSHA], at now: Timestamp
  ) throws -> ReleaseID {
    let release = try self.release(service: service, version: version, build: build, debugIDs: [])
    try db.execute(
      """
      UPDATE releases SET registered_at = \(now.rawValue), commits = \(try storedJSON(commits))
      WHERE id = \(release.rawValue)
      """)
    return release
  }

  /// Opens a finding of `deploy`'s `regression` at `now`, with its first log entry: what the look compared, the
  /// regression, and the deploy.
  public func openFinding(
    project: ProjectID, regression: Regression, deploy: DeployID, look: Evidence,
    by author: String, at now: Timestamp
  ) throws -> FindingID {
    let finding = try insertFinding(
      project: project, evidence: .regression(regression, deploy: deploy), at: now)
    try log(.opened(look, found: regression, deploy: deploy), on: finding, by: author, at: now)
    return finding
  }

  /// Opens the daily pass's finding of a group no finding named.
  public func openUntracked(
    project: ProjectID, _ week: Untracked, by author: String, at now: Timestamp
  ) throws -> FindingID {
    let finding = try insertFinding(project: project, evidence: .untracked(week), at: now)
    try log(.openedUntracked(week), on: finding, by: author, at: now)
    return finding
  }

  private func insertFinding(project: ProjectID, evidence: FindingEvidence, at now: Timestamp)
    throws -> FindingID
  {
    let id = try db.insert(
      """
      INSERT INTO findings (project_id, subject, state, opened_at, evidence)
      VALUES (\(project.rawValue), \(try storedJSON(evidence.subject)), \(try storedJSON(FindingState.open)),
      \(now.rawValue), \(try storedJSON(evidence)))
      """)
    return FindingID(rawValue: id)
  }
}

/// The read of `ReadTx.dueDeploys`, made each second beside every deploy there ever was.
func dueDeploysQuery(now: Timestamp, limit: Int) -> SQL {
  """
  SELECT id FROM deploys WHERE \(sql: isWatching) AND \(sql: nextLookAt) <= \(now.rawValue)
  ORDER BY \(sql: nextLookAt), id LIMIT \(limit)
  """
}

/// The read of `ReadTx.dueDeploy`.
func dueDeployQuery(_ id: DeployID) -> SQL {
  """
  SELECT deploys.id, services.project_id, releases.service_id, deploys.release_id,
  \(sql: watchedColumns) FROM deploys
  JOIN releases ON releases.id = deploys.release_id JOIN services ON services.id = releases.service_id
  WHERE deploys.id = \(id.rawValue)
  """
}

/// The read of `ReadTx.deploysRangedBy`.
func deploysRangedByQuery(_ release: ReleaseID) -> SQL {
  """
  SELECT id FROM deploys WHERE release_id = \(release.rawValue) UNION
  SELECT id FROM deploys WHERE previous_id IN (SELECT id FROM deploys WHERE release_id = \(release.rawValue))
  ORDER BY id
  """
}

/// The read of `ReadTx.windowGroups`. The groups with events are read first, and by themselves, and the findings once for
/// all of them: the groups they name, and those whose newest is a verified error, are lists SQLite makes once and seeks
/// each group in. `more`
/// is, of a group new and without a finding, how many of its kind are past the first `newOfAKind`.
func windowGroupsQuery(
  deploy: DeployID, release: ReleaseID, before: ClosedRange<Int64>, after: ClosedRange<Int64>,
  newOfAKind: Int
) -> SQL {
  """
  WITH met AS MATERIALIZED (SELECT group_id, SUM(count) AS events FROM error_minutes
  WHERE release_id = \(release.rawValue)
  AND minute BETWEEN \(after.lowerBound) AND \(after.upperBound) GROUP BY group_id),
  seen AS (SELECT groups.id, groups.outcome, groups.first_release_id = \(release.rawValue) AS is_new, met.events,
  groups.id IN (SELECT json_extract(subject, '$.group.id') FROM findings
  WHERE json_extract(subject, '$.group.id') IS NOT NULL) AS is_named, \(sql: isLoggedError) AS is_logged
  FROM met JOIN groups ON groups.id = met.group_id),
  ranked AS (SELECT *, is_new AND NOT is_named AS is_unnamed_new,
  ROW_NUMBER() OVER (PARTITION BY is_new AND NOT is_named, is_logged ORDER BY events DESC, id) AS place,
  COUNT(*) OVER (PARTITION BY is_new AND NOT is_named, is_logged) AS of_its_kind
  FROM seen WHERE is_new OR is_named OR events >= \(roseMinCount))
  SELECT id, outcome, is_new, is_named, events AS after,
  IIF(is_unnamed_new, MAX(0, of_its_kind - \(newOfAKind)), 0) AS more,
  -- not a logged error's, whose fix leaves a rate as error_rate's does
  NOT is_logged AND id IN (SELECT json_extract(subject, '$.group.id') FROM findings
  WHERE id IN (SELECT MAX(id) FROM findings WHERE json_extract(subject, '$.group.id') IS NOT NULL
  -- not a finding this deploy's own regression stands for (whoever opened it): the group's state before it
  AND COALESCE(json_extract(evidence, '$.regression.deploy'), 0) <> \(deploy.rawValue)
  GROUP BY json_extract(subject, '$.group.id'))
  AND json_extract(state, '$.verified.byDeploy') < \(deploy.rawValue)
  AND json_extract(subject, '$.group.rule') <> 'errorRate'
  -- the build holds the fix that was verified: an old build that never did brings no return
  AND (SELECT json_extract(entry, '$.moved._0.fixed.commit') FROM finding_log WHERE finding_id = findings.id
  AND json_extract(entry, '$.moved._0.fixed.commit') IS NOT NULL ORDER BY id DESC LIMIT 1)
  IN (\(sql: registeredCommits(of: release)))) AS was_verified,
  (SELECT COALESCE(SUM(count), 0) FROM error_minutes WHERE group_id = ranked.id
  AND release_id <> \(release.rawValue)
  AND minute BETWEEN \(before.lowerBound) AND \(before.upperBound)) AS before
  FROM ranked WHERE NOT is_unnamed_new OR place <= \(newOfAKind) ORDER BY id
  """
}
