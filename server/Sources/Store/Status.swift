public import Domain
import Foundation
import OneSQLite

/// A fixed finding with the deploys whose releases registered its commit.
public struct FixedFinding: Sendable {
  public var id: FindingID
  public var projectID: ProjectID
  public var evidence: FindingEvidence
  /// Its group's outcome, nil when its subject is no group.
  public var groupOutcome: Outcome?
  public var commit: CommitSHA
  public var declaredAt: Timestamp
  /// By id.
  public var deploys: [FixDeploy]
}

/// A service's newest deploy.
public struct NewestDeploy: Equatable, Sendable {
  public var id: DeployID
  public var release: ReleaseID
  public var version: String
  public var build: String
  public var watched: WatchedDeploy
  /// When the service's deploy before it was, nil of its first.
  public var previousAt: Timestamp?
  public var verification: Verification
}

/// An open finding's row, as the partial index over them says it: SQLite uses the index for a query of the same words.
let isOpen: SQL = "json_extract(state, '$.open') IS NOT NULL"

/// A fixed finding's row, as the partial index over them says it.
let isFixed: SQL = "json_extract(state, '$.fixed') IS NOT NULL"

extension ReadTx {
  /// The service's newest deploy, nil of a service with none.
  public func newestDeploy(of service: ServiceID) throws -> NewestDeploy? {
    try db.row(
      """
      SELECT deploys.id, deploys.release_id, releases.version, releases.build, deploys.verification,
      (SELECT previous.at FROM deploys AS previous WHERE previous.id = deploys.previous_id) AS previous_at,
      \(sql: watchedColumns) FROM deploys JOIN releases ON releases.id = deploys.release_id
      JOIN services ON services.id = releases.service_id WHERE deploys.id = (SELECT MAX(made.id)
      FROM releases AS of JOIN deploys AS made ON made.release_id = of.id WHERE of.service_id = \(service.rawValue))
      """
    ).map { row in
      NewestDeploy(
        id: try row.raw("id"), release: try row.raw("release_id"), version: try row["version"],
        build: try row["build"], watched: try WatchedDeploy(row: row),
        previousAt: (try row["previous_at"] as Int64?).map(Timestamp.init(rawValue:)),
        verification: try row.json("verification"))
    }
  }

  /// The events of every group of the service: its other releases' in the minutes `before`, `release`'s in the minutes
  /// `after`.
  public func errorEvents(
    service: ServiceID, release: ReleaseID, before: ClosedRange<Int64>, after: ClosedRange<Int64>
  ) throws -> (before: WholeCount, after: WholeCount) {
    func events(_ releases: SQL, _ minutes: ClosedRange<Int64>) throws -> WholeCount {
      WholeCount(problems: try db.value(errorEventsQuery(of: releases, in: minutes)) ?? 0)
    }
    return (
      try events(
        otherReleases(of: service, than: release), before), try events("\(release.rawValue)", after)
    )
  }

  /// The project's open findings by service and rule, the rules by their name.
  public func openFindings(project: ProjectID) throws -> [(
    service: ServiceID, rule: String, count: Int
  )] {
    try db.rows(openFindingsQuery(project: project)).map {
      (service: try $0.raw("service_id"), rule: try $0["rule"], count: try $0["count"])
    }
  }

  /// How many names the service's operations are counted under.
  public func operationNameCount(of service: ServiceID) throws -> Int {
    try db.value("SELECT COUNT(*) FROM operation_names WHERE service_id = \(service.rawValue)") ?? 0
  }

  /// The rows the service's batches wrote on each day from `firstDay` on, newest day first, by the service whose rate
  /// sampled them, the most sampled ones first.
  public func rowsByDay(of service: ServiceID, from firstDay: Int64) throws -> [DayOfRows] {
    var days: [DayOfRows] = []
    for row in try db.rows(
      """
      SELECT day, services.name, services.settings, rows, sampled, whole FROM service_days
      JOIN services ON services.id = service_days.origin_service_id
      WHERE service_days.service_id = \(service.rawValue) AND service_days.day >= \(firstDay)
      ORDER BY day DESC, sampled DESC, services.name
      """)
    {
      let day: Int64 = try row["day"]
      if days.last?.day != day {
        days.append(DayOfRows(day: day, origins: []))
      }
      let settings: ServiceSettings = try row.json("settings")
      days[days.count - 1].origins.append(
        DayOfRows.Origin(
          service: try row["name"], rate: settings.rate,
          rows: RowsWritten(
            all: try row["rows"], sampled: try row["sampled"], whole: try row["whole"])))
    }
    return days
  }

  /// When the oldest report the worker has not read arrived.
  public func oldestWaitingReport() throws -> Timestamp? {
    try db.row(oldestWaitingReportQuery)?.rawIfAny("oldest")
  }

  /// Every fixed finding, by id.
  public func fixedFindings() throws -> [FixedFinding] {
    try db.rows(everyFixedFindingQuery).map { row in
      let (finding, fix) = try fixedFinding(row)
      return FixedFinding(
        id: finding.id, projectID: finding.projectID, evidence: finding.evidence,
        groupOutcome: finding.groupOutcome, commit: fix.commit, declaredAt: fix.declaredAt,
        deploys: try deploys(holding: fix.commit, service: finding.serviceID))
    }
  }
}

/// The read of `ReadTx.oldestWaitingReport`. It names its index, which holds the waiting ones alone: SQLite would go
/// through all the reports by their arrival until one waits, and mostly none does.
let oldestWaitingReportQuery: SQL = """
  SELECT MIN(received_at) AS oldest FROM reports INDEXED BY reports_waiting
  WHERE symbolication = \(sql: waitingLiteral)
  """

/// The events of every group of the releases `releases` selects, in the minutes.
func errorEventsQuery(of releases: SQL, in minutes: ClosedRange<Int64>) -> SQL {
  """
  SELECT COALESCE(SUM(count), 0) FROM error_minutes WHERE release_id IN (\(sql: releases))
  AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)
  """
}

/// A finding read as one whose state is fixed, with the fix it holds.
func fixedFinding(_ row: SQLiteRow) throws -> (finding: StoredFinding, fix: DeclaredFix) {
  let finding = try StoredFinding(row: row)
  guard let fix = DeclaredFix(finding.state) else {
    fatalError(
      "the finding \(finding.id.rawValue) is not fixed, and was read as one whose state is fixed")
  }
  return (finding, fix)
}

/// The read of `ReadTx.fixedFindings` of every service.
let everyFixedFindingQuery: SQL = fixedFindingsQuery(which: "")

/// The read of `ReadTx.fixedFindings` of one service's subjects, whose commit the release registered.
func fixedFindingsQuery(service: ServiceID, heldBy release: ReleaseID) -> SQL {
  fixedFindingsQuery(
    which: """
      AND \(sql: subjectService) = \(service.rawValue)
      AND json_extract(findings.state, '$.fixed.commit') IN (\(sql: registeredCommits(of: release)))
      """)
}

private func fixedFindingsQuery(which: SQL) -> SQL {
  """
  SELECT \(sql: findingColumns) FROM findings INDEXED BY findings_fixed WHERE \(sql: isFixed) \(sql: which)
  ORDER BY id
  """
}

/// The read of `ReadTx.openFindings`.
func openFindingsQuery(project: ProjectID) -> SQL {
  """
  SELECT \(sql: subjectService) AS service_id, COALESCE(json_extract(subject, '$.group.rule'),
  json_extract(subject, '$.operation.rule'), 'crashRate') AS rule, COUNT(*) AS count FROM findings
  WHERE project_id = \(project.rawValue) AND \(sql: isOpen) GROUP BY 1, 2 ORDER BY 1, 2
  """
}
