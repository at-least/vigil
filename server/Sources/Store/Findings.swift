public import Domain
import Foundation
import OneSQLite

/// A finding as the verdicts and the verbs read it.
public struct StoredFinding: Equatable, Sendable {
  public var id: FindingID
  public var projectID: ProjectID
  /// Its subject's service: a group's, or the one an operation or a crash rate is of.
  public var serviceID: ServiceID
  public var subject: FindingSubject
  public var state: FindingState
  public var evidence: FindingEvidence
  public var openedAt: Timestamp
  /// Its group's outcome, nil when its subject is no group.
  public var groupOutcome: Outcome?
}

extension StoredFinding {
  init(row: SQLiteRow) throws {
    self.init(
      id: try row.raw("id"), projectID: try row.raw("project_id"),
      serviceID: try row.raw("service_id"), subject: try row.json("subject"),
      state: try row.json("state"),
      evidence: try row.json("evidence"), openedAt: try row.raw("opened_at"),
      groupOutcome: try row.rawIfAny("group_outcome"))
  }
}

/// A finding's columns, its subject's service and group's outcome among them, for a query that reads `findings` (joined or not).
let findingColumns: SQL = """
  findings.id, findings.project_id, \(sql: subjectService) AS service_id, findings.subject, findings.state,
  findings.evidence, findings.opened_at,
  (SELECT outcome FROM groups WHERE groups.id = json_extract(findings.subject, '$.group.id')) AS group_outcome
  """

/// The service of a finding's subject: the crash rate's or the operation's own, or its group's.
let subjectService: SQL = """
  COALESCE(json_extract(findings.subject, '$.crashRate.service'),
  json_extract(findings.subject, '$.operation.service'),
  (SELECT service_id FROM groups WHERE groups.id = json_extract(findings.subject, '$.group.id')))
  """

/// Whether a row of `findings` is of the subject's fault: of a group whatever its rule, of an operation the rules that
/// find the same of it, so each has one finding to work on (`FindingSubject.isOfTheSameFault`).
func isOf(_ subject: FindingSubject) throws -> SQL {
  switch subject {
  case .group(let group, _):
    "json_extract(findings.subject, '$.group.id') = \(group.rawValue)"
  case .operation(let service, let name, let rule):
    """
    json_extract(findings.subject, '$.operation.service') = \(service.rawValue)
    AND json_extract(findings.subject, '$.operation.name') = \(name)
    AND json_extract(findings.subject, '$.operation.rule')
      IN (SELECT value FROM json_each(\(try storedJSON(rule.ofTheSameFault))))
    """
  case .crashRate:
    "findings.subject = \(try storedJSON(subject))"
  }
}

/// The read of `ReadTx.latestFinding`, which a look makes for each of its regressions, in the transaction it moves findings
/// in: a group's is sought in the index over the groups, an operation's or a crash rate's goes through the findings.
func latestFindingQuery(project: ProjectID, subject: FindingSubject) throws -> SQL {
  """
  SELECT \(sql: findingColumns) FROM findings WHERE project_id = \(project.rawValue)
  AND \(sql: try isOf(subject)) ORDER BY id DESC LIMIT 1
  """
}

extension ReadTx {
  public func finding(_ id: FindingID) throws -> StoredFinding? {
    try db.row("SELECT \(sql: findingColumns) FROM findings WHERE id = \(id.rawValue)").map(
      StoredFinding.init(row:))
  }

  /// The project's newest finding of the subject.
  public func latestFinding(project: ProjectID, subject: FindingSubject) throws -> StoredFinding? {
    try db.row(try latestFindingQuery(project: project, subject: subject)).map(
      StoredFinding.init(row:))
  }

  /// Whether `deploy`'s looks opened `finding` or logged its recurrence.
  public func hasSettled(_ finding: FindingID, by deploy: DeployID) throws -> Bool {
    try db.value(
      """
      SELECT EXISTS (SELECT 1 FROM finding_log WHERE finding_id = \(finding.rawValue)
      AND \(deploy.rawValue) IN
      (json_extract(entry, '$.opened.deploy'), json_extract(entry, '$.recurred.deploy')))
      """)
      ?? false
  }

  /// The fixed findings of the service's subjects whose commit `release` registered, by id: a deploy judges its own
  /// service's fixes alone, as a project's apps register the same commits.
  public func fixedFindings(service: ServiceID, heldBy release: ReleaseID) throws -> [(
    finding: StoredFinding, fix: DeclaredFix
  )] {
    try db.rows(fixedFindingsQuery(service: service, heldBy: release)).map(fixedFinding)
  }

  /// The service's deploy whose release registered `commit`, if any did.
  public func deployOf(commit: CommitSHA, service: ServiceID) throws -> DeployID? {
    try db.row(
      """
      SELECT deploys.id FROM deploys JOIN releases ON releases.id = deploys.release_id,
      json_each(releases.commits) AS registered WHERE releases.service_id = \(service.rawValue)
      AND registered.value = \(commit.rawValue) ORDER BY deploys.id LIMIT 1
      """)?.raw("id")
  }

  /// The service's deploys whose releases registered `commit`, by id.
  public func deploys(holding commit: CommitSHA, service: ServiceID) throws -> [FixDeploy] {
    try db.rows(
      """
      SELECT deploys.id, releases.registered_at, deploys.verification FROM deploys
      JOIN releases ON releases.id = deploys.release_id, json_each(releases.commits) AS registered
      WHERE releases.service_id = \(service.rawValue) AND registered.value = \(commit.rawValue)
      ORDER BY deploys.id
      """
    ).map { row in
      FixDeploy(
        deploy: try row.raw("id"), registeredAt: try row.rawIfAny("registered_at"),
        verification: try row.json("verification"))
    }
  }

  /// Every finding, or those an agent can start (open), after `after`, by id, at most `limit`.
  public func findings(all: Bool, after: FindingID?, limit: Int) throws
    -> [(StoredFinding, project: String)]
  {
    let started: SQL =
      all ? "" : "AND \(sql: isOpen)"
    return try db.rows(
      """
      SELECT \(sql: findingColumns), projects.slug FROM findings
      JOIN projects ON projects.id = findings.project_id
      WHERE findings.id > \(after?.rawValue ?? 0) \(sql: started)
      ORDER BY findings.id LIMIT \(limit)
      """
    ).map { (try StoredFinding(row: $0), try $0["slug"]) }
  }
}

extension WriteTx {
  /// Moves a finding to `state`, logging the move by `author`.
  public func move(
    _ finding: FindingID, to state: FindingState, by author: String, at now: Timestamp
  )
    throws
  {
    try db.execute(
      """
      UPDATE findings SET state = \(try storedJSON(state)) WHERE id = \(finding.rawValue)
      """)
    try log(.moved(state), on: finding, by: author, at: now)
  }

  /// The regression a finding now stands for, with its subject: a dismissed finding reopened by a rate, which a later
  /// dismissal holds at, and which a fix's judgment and error_returned read as error_rate's; or the deploy's that
  /// opened it, as its window has grown since.
  public func standFor(_ evidence: FindingEvidence, finding: FindingID) throws {
    try db.execute(
      """
      UPDATE findings SET evidence = \(try storedJSON(evidence)),
      subject = \(try storedJSON(evidence.subject)) WHERE id = \(finding.rawValue)
      """)
  }

  public func log(
    _ entry: FindingLogEntry, on finding: FindingID, by author: String, at now: Timestamp
  )
    throws
  {
    try db.execute(
      """
      INSERT INTO finding_log (finding_id, at, author, entry)
      VALUES (\(finding.rawValue), \(now.rawValue), \(author), \(try storedJSON(entry)))
      """)
  }
}

/// A production release, as its setup gaps are computed from.
public struct ProductionRelease: Equatable, Sendable {
  public var id: ReleaseID
  /// Its service's name.
  public var service: String
  public var version: String
  public var build: String
  /// `liveInstalls` production installs ran it, or it is a server's deploy.
  public var isLive: Bool
  public var isRegistered: Bool
  /// An app's, live before its service's newest deploy was made.
  public var isReplaced: Bool
  /// The first by kind and id of the debug ids of the app's own it named that have no symbol file and no binary declared
  /// symbol-less.
  public var missing: [NamedDebugID]
  /// It has more such than those: at least one, as the rest are not counted.
  public var lacksMore: Bool
  /// It holds as many debug ids as a release may (`maxDebugIDsPerRelease`), and a call named it on `seenFrom` or later.
  public var isFull: Bool
}

/// Which of a service's releases `ReadTx.productionReleases` reads.
public enum ReleasesAsked: Sendable {
  /// The newest so many that a release step registered or that are a server's, and as many that nobody registered, the live
  /// ones first, as a made-up one needs installs to be one, of those that a call named on the day `keptFrom` or later.
  case newest(Int, keptFrom: Int64)
  case named([ReleaseName])
}

extension ReadTx {
  /// Those of the `asked` releases of the project's service that a production install sent or that were deployed (a server's,
  /// which has no install), or that a production report named (as an exit record does the release before an update, whose
  /// installs may never reach the server), by id, each with the first `limit` of its missing symbol files.
  public func productionReleases(
    _ asked: ReleasesAsked, of service: ServiceID, project: ProjectID, missing limit: Int,
    seenFrom day: Int64
  ) throws -> [ProductionRelease] {
    let query = productionReleasesQuery(
      try releasesAsked(asked, of: service), of: service, project: project, missing: limit,
      seenFrom: day)
    return try db.rows(query).map { row in
      let missing: [NamedDebugID] = try row.json("first_missing")
      return ProductionRelease(
        id: try row.raw("id"), service: try row["service"], version: try row["version"],
        build: try row["build"], isLive: try row["is_live"],
        isRegistered: try row["is_registered"], isReplaced: try row["is_replaced"],
        missing: Array(missing.prefix(limit)), lacksMore: missing.count > limit,
        isFull: try row["is_full"])
    }
  }

  /// How many releases of the service `.newest(most, keptFrom:)` does not read of those named since, but for those of a
  /// server that no call named since the day of its newest deploy: a server that is deployed often has many. All that is
  /// known of such a one is that nothing of it came after that day: its missing registration is owed still, and that and the
  /// files that it lacks are told nowhere.
  public func releasesUnread(of service: ServiceID, newest most: Int, keptFrom: Int64) throws -> Int
  {
    try db.value(releasesUnreadQuery(of: service, newest: most, keptFrom: keptFrom)) ?? 0
  }
}

/// The ids of the releases asked for, each kind of the newest by an index of its own.
func releasesAsked(_ asked: ReleasesAsked, of service: ServiceID) throws -> SQL {
  switch asked {
  case .newest(let most, let keptFrom):
    """
    SELECT id FROM (SELECT id FROM releases INDEXED BY releases_registered WHERE \(sql: isRegisteredOrAServers)
      AND service_id = \(service.rawValue) AND seen_day >= \(keptFrom) ORDER BY id DESC LIMIT \(most))
    UNION ALL
    SELECT id FROM (SELECT id FROM releases INDEXED BY releases_unregistered_by_day WHERE \(sql: isUnregistered)
      AND service_id = \(service.rawValue) AND seen_day >= \(keptFrom) ORDER BY live_at IS NULL, made_day DESC, id DESC
      LIMIT \(most))
    """
  case .named(let names):
    """
    SELECT id FROM releases WHERE service_id = \(service.rawValue) AND (version, build) IN
    (SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]')
    FROM json_each(\(try storedJSON(names.map { [$0.version, $0.build] }))))
    """
  }
}

/// When the service's newest deploy was made: the one of the greatest id, as a clock that was set back gives a later one an
/// earlier time. SQLite takes `at` from the row that has the MAX. Null of a service with no deploy.
private func newestDeployQuery(of service: ServiceID) -> SQL {
  """
  SELECT deploys.at AS at, MAX(deploys.id) FROM releases INDEXED BY releases_registered
  JOIN deploys ON deploys.release_id = releases.id
  WHERE \(sql: isRegisteredOrAServers) AND releases.service_id = \(service.rawValue)
  """
}

/// The read of `ReadTx.releasesUnread`.
func releasesUnreadQuery(of service: ServiceID, newest most: Int, keptFrom: Int64) -> SQL {
  """
  SELECT (SELECT COUNT(*) FROM (SELECT build, seen_day FROM releases INDEXED BY releases_registered
    WHERE \(sql: isRegisteredOrAServers) AND service_id = \(service.rawValue) AND seen_day >= \(keptFrom)
    ORDER BY id DESC LIMIT -1 OFFSET \(most))
    WHERE build <> '' OR seen_day >= (SELECT at / 86400000000 FROM (\(sql: newestDeployQuery(of: service)))))
  + MAX(0, (SELECT COUNT(*) FROM releases INDEXED BY releases_unregistered_by_day WHERE \(sql: isUnregistered)
    AND service_id = \(service.rawValue) AND seen_day >= \(keptFrom)) - \(most))
  """
}

/// The read of `ReadTx.productionReleases`, of the releases whose ids `asked` selects: of the missing files one more than
/// `limit`, so a release's ids are read no further than to know that there are more.
func productionReleasesQuery(
  _ asked: SQL, of service: ServiceID, project: ProjectID, missing limit: Int, seenFrom day: Int64
) -> SQL {
  """
  WITH asked AS MATERIALIZED (\(sql: asked)),
  newest AS MATERIALIZED (\(sql: newestDeployQuery(of: service)))
  SELECT releases.id, services.name AS service, releases.version, releases.build,
  releases.registered_at IS NOT NULL AS is_registered,
  deploys.id IS NOT NULL OR releases.live_at IS NOT NULL AS is_live,
  COALESCE(releases.live_at < (SELECT at FROM newest), 0) AS is_replaced,
  (SELECT json_group_array(json_object('kind', kind, 'id', debug_id, 'binary', binary)) FROM
    (SELECT ids.kind, ids.debug_id, ids.binary FROM release_debug_ids AS ids WHERE ids.release_id = releases.id
    AND \(sql: isMissingFile(of: project, kind: "ids.kind", id: "ids.debug_id", binary: "ids.binary"))
    ORDER BY ids.kind, ids.debug_id LIMIT \(limit + 1))
  ) AS first_missing,
  releases.debug_ids >= \(maxDebugIDsPerRelease) AND releases.seen_day >= \(day) AS is_full
  FROM asked CROSS JOIN releases ON releases.id = asked.id JOIN services ON services.id = releases.service_id
  LEFT JOIN deploys ON deploys.release_id = releases.id
  WHERE deploys.id IS NOT NULL OR releases.debug_ids > 0
    OR EXISTS (SELECT 1 FROM release_installs WHERE release_id = releases.id) ORDER BY releases.id
  """
}
