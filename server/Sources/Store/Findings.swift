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
  /// Its service's name.
  public var service: String
  public var version: String
  public var build: String
  /// `liveInstalls` production installs ran it, or it is a server's deploy.
  public var isLive: Bool
  public var isRegistered: Bool
  /// An app's, live before its service's newest deploy was made.
  public var isReplaced: Bool
  public var debugIDs: [NamedDebugID]
  /// Those of `debugIDs` the project has a symbol file of.
  public var uploaded: [DebugID]
}

extension ReadTx {
  /// The project's releases a production install sent or that were deployed (a server's, which has no install), or a production report named (as an exit record does the
  /// release before an update, whose installs may never reach the server), by id.
  public func productionReleases(project: ProjectID) throws -> [ProductionRelease] {
    // lookup: a release's ids, sorted, each with whether a file answers it
    var named: [Int64: [(id: NamedDebugID, isUploaded: Bool)]] = [:]
    for row in try db.rows(
      """
      SELECT release_id, ids.kind, ids.debug_id, ids.binary, EXISTS (SELECT 1 FROM symbol_files
      WHERE project_id = \(project.rawValue) AND kind = ids.kind AND debug_id = ids.debug_id) AS is_uploaded
      FROM release_debug_ids AS ids JOIN releases ON releases.id = release_id
      JOIN services ON services.id = releases.service_id WHERE services.project_id = \(project.rawValue)
      ORDER BY release_id, ids.kind, ids.debug_id
      """)
    {
      named[try row["release_id"], default: []].append(
        (
          NamedDebugID(
            DebugID(kind: try row.raw("kind"), id: try row["debug_id"]), binary: try row["binary"]),
          try row["is_uploaded"]
        ))
    }
    return try db.rows(
      """
      SELECT releases.id, services.name AS service, releases.version, releases.build,
      releases.registered_at IS NOT NULL AS is_registered, deploys.id IS NOT NULL AS is_deployed,
      releases.live_at IS NOT NULL AS is_live,
      COALESCE(releases.live_at < MAX(deploys.at) OVER (PARTITION BY releases.service_id), 0) AS is_replaced,
      EXISTS (SELECT 1 FROM release_installs WHERE release_id = releases.id) AS has_installs
      FROM releases JOIN services ON services.id = releases.service_id
      LEFT JOIN deploys ON deploys.release_id = releases.id
      WHERE services.project_id = \(project.rawValue) ORDER BY releases.id
      """
    ).compactMap { row in
      let ids = named[try row["id"]] ?? []
      let isDeployed: Bool = try row["is_deployed"]
      guard try !ids.isEmpty || row["has_installs"] || isDeployed else { return nil }
      return ProductionRelease(
        service: try row["service"], version: try row["version"], build: try row["build"],
        isLive: try isDeployed || row["is_live"], isRegistered: try row["is_registered"],
        isReplaced: try row["is_replaced"], debugIDs: ids.map(\.id),
        uploaded: ids.filter(\.isUploaded).map(\.id.debugID))
    }
  }
}
