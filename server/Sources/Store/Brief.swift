public import Domain
import Foundation
import OneSQLite

/// A deploy as a brief names it.
public struct BriefDeploy: Equatable, Sendable {
  public var id: DeployID
  public var version: String
  public var build: String
  public var at: Timestamp
  public var range: CommitRange
}

/// A group's line in a brief: its id, title and events.
public struct BriefGroup: Equatable, Sendable {
  public var id: GroupID
  public var title: String
  public var events: Int
}

public struct BriefGroupFacts: Sendable {
  public var title: String
  public var firstRelease: ReleaseID
  public var firstVersion: String
  public var firstBuild: String
  /// Its events by release, by release id.
  public var byRelease: [(version: String, build: String, events: Int)]
}

/// A report a brief samples.
public struct BriefReport: Equatable, Sendable {
  public var id: ReportID
  public var receivedAt: Timestamp
  /// A logged error's own time, the client's; nil for a platform's report.
  public var loggedAt: Timestamp?
  public var version: String
  public var build: String
  public var instance: String
  /// Nil of one made in no trace, as a platform's is.
  public var traceID: String?
  public var isBodyKept: Bool
  /// Of the iOS app that sent it, as its grouping read them; empty of any other.
  public var appBinaries: [String]
  public var resolved: Resolved
}

public struct BriefLogEntry: Equatable, Sendable {
  public var at: Timestamp
  public var author: String
  public var entry: FindingLogEntry
}

extension ReadTx {
  /// The finding with its project's slug.
  public func findingOfProject(_ id: FindingID) throws -> (StoredFinding, project: String)? {
    try db.row(
      """
      SELECT \(sql: findingColumns), projects.slug FROM findings
      JOIN projects ON projects.id = findings.project_id WHERE findings.id = \(id.rawValue)
      """
    ).map { (try StoredFinding(row: $0), try $0["slug"]) }
  }

  /// The finding's log, oldest first.
  public func findingLog(_ id: FindingID) throws -> [BriefLogEntry] {
    try db.rows(
      """
      SELECT at, author, entry FROM finding_log WHERE finding_id = \(id.rawValue) ORDER BY id
      """
    ).map {
      BriefLogEntry(
        at: try $0.raw("at"), author: try $0["author"], entry: try $0.json("entry"))
    }
  }

  public func briefDeploy(_ id: DeployID) throws -> BriefDeploy? {
    try db.row(
      """
      SELECT deploys.id, releases.version, releases.build, deploys.at, deploys.range FROM deploys JOIN releases ON releases.id = deploys.release_id WHERE deploys.id = \(id.rawValue)
      """
    ).map {
      BriefDeploy(
        id: try $0.raw("id"), version: try $0["version"], build: try $0["build"],
        at: try $0.raw("at"), range: try $0.json("range"))
    }
  }

  public func briefGroup(_ group: GroupID) throws -> BriefGroupFacts? {
    guard
      let row = try db.row(
        """
        SELECT groups.title, groups.first_release_id, releases.version, releases.build FROM groups
        JOIN releases ON releases.id = groups.first_release_id WHERE groups.id = \(group.rawValue)
        """)
    else { return nil }
    let byRelease = try db.rows(
      """
      SELECT releases.version, releases.build, group_releases.events FROM group_releases
      JOIN releases ON releases.id = group_releases.release_id WHERE group_releases.group_id = \(group.rawValue)
      ORDER BY releases.id
      """
    ).map {
      (
        version: try $0["version"] as String, build: try $0["build"] as String,
        events: try $0["events"] as Int
      )
    }
    return BriefGroupFacts(
      title: try row["title"], firstRelease: try row.raw("first_release_id"),
      firstVersion: try row["version"],
      firstBuild: try row["build"], byRelease: byRelease)
  }

  /// The unsymbolicated errors still counted of its service's releases before `release`, by release and the files
  /// they lacked.
  public func unsymbolicatedBefore(_ release: ReleaseID) throws
    -> [(version: String, build: String, lacked: [DebugID], errors: Int)]
  {
    try db.rows(unsymbolicatedBeforeQuery(release)).map {
      (
        version: try $0["version"], build: try $0["build"],
        lacked: try $0.json("missing"), errors: try $0["errors"]
      )
    }
  }

  /// The crash and hang groups with events in `release`, most first, at most `limit` of them: a crash rate's brief lists
  /// them, and a logged error ends no session.
  public func crashGroups(ofReleaseOf deploy: DeployID, limit: Int) throws -> Listed<BriefGroup> {
    let rows = try db.rows(
      """
      SELECT groups.id, groups.title, group_releases.events, COUNT(*) OVER () AS among FROM group_releases
      JOIN groups ON groups.id = group_releases.group_id 
      WHERE group_releases.release_id = (SELECT release_id FROM deploys WHERE id = \(deploy.rawValue))
      AND groups.outcome IN ('crash', 'hang')
      ORDER BY group_releases.events DESC, groups.id LIMIT \(limit)
      """)
    return Listed(
      try rows.map {
        BriefGroup(id: try $0.raw("id"), title: try $0["title"], events: try $0["events"])
      }, of: try among(rows))
  }

  /// The project's findings of the subject before `finding`, newest first, at most `limit` of them.
  public func earlierFindings(
    project: ProjectID, subject: FindingSubject, before finding: FindingID, limit: Int
  ) throws -> Listed<StoredFinding> {
    let rows = try db.rows(
      """
      SELECT \(sql: findingColumns), COUNT(*) OVER () AS among FROM findings
      WHERE project_id = \(project.rawValue) AND id < \(finding.rawValue) AND \(sql: try isOf(subject))
      ORDER BY id DESC LIMIT \(limit)
      """)
    return Listed(try rows.map(StoredFinding.init(row:)), of: try among(rows))
  }

  /// The group's events by OS version and by device model, most first, at most `limit` of them.
  public func shares(of group: GroupID, limit: Int) throws -> Listed<
    (dimension: String, value: String, count: Int)
  > {
    let rows = try db.rows(
      """
      SELECT dimension, value, count, COUNT(*) OVER () AS among FROM group_shares
      WHERE group_id = \(group.rawValue) ORDER BY count DESC, dimension, value LIMIT \(limit)
      """)
    return Listed(
      try rows.map {
        (dimension: try $0["dimension"], value: try $0["value"], count: try $0["count"])
      }, of: try among(rows))
  }

  /// The group's first read report and its newest `newest`, oldest first.
  public func sampleReports(of group: GroupID, newest: Int) throws -> [BriefReport] {
    let read = sampleReportsQueries(of: group, newest: newest)
    let rows = try db.rows(read.first) + db.rows(read.newest)
    var seen: [ReportID] = []
    var reports: [BriefReport] = []
    // the first, then the newest as they were read, the last first
    for row in rows.prefix(1) + rows.dropFirst().reversed() {
      let id: ReportID = try row.raw("id")
      guard !seen.contains(id),
        case .done(let resolved) = try row.json("symbolication") as Symbolication
      else { continue }
      seen.append(id)
      reports.append(
        BriefReport(
          id: id, receivedAt: try row.raw("received_at"), loggedAt: try row.rawIfAny("logged_at"),
          version: try row["version"],
          build: try row["build"],
          instance: try row["instance"], traceID: try row["trace_id"],
          isBodyKept: try row["body_kept"],
          appBinaries: try row["is_an_apps"] ? reportLaunch(row).appBinaries : [],
          resolved: resolved))
    }
    return reports
  }
}

/// The read of `ReadTx.unsymbolicatedBefore`.
func unsymbolicatedBeforeQuery(_ release: ReleaseID) -> SQL {
  """
  SELECT releases.version, releases.build, unsymbolicated_minutes.missing,
  SUM(unsymbolicated_minutes.count) AS errors FROM unsymbolicated_minutes
  JOIN releases ON releases.id = unsymbolicated_minutes.release_id
  WHERE releases.service_id = (SELECT service_id FROM releases WHERE id = \(release.rawValue))
  AND releases.id < \(release.rawValue)
  GROUP BY releases.id, unsymbolicated_minutes.missing
  ORDER BY releases.id, unsymbolicated_minutes.missing
  """
}

/// The reads of `ReadTx.sampleReports`, each in the order of the index by group and arrival, so that of a group's reports,
/// each with its JSON, those answered are read and no other.
func sampleReportsQueries(of group: GroupID, newest: Int) -> (first: SQL, newest: SQL) {
  let read: SQL = """
    SELECT reports.id, reports.received_at, reports.logged_at, releases.version, releases.build,
    reports.instance, reports.trace_id, reports.symbolication, \(sql: reportLaunchColumns),
    reports.launch_id IS NOT NULL AS is_an_apps,
    reports.blob_key IS NOT NULL AS body_kept FROM reports JOIN releases ON releases.id = reports.release_id
    WHERE reports.group_id = \(group.rawValue) AND json_extract(reports.symbolication, '$.done') IS NOT NULL
    """
  return (
    first: "\(sql: read) ORDER BY reports.received_at, reports.id LIMIT 1",
    newest: "\(sql: read) ORDER BY reports.received_at DESC, reports.id DESC LIMIT \(newest)"
  )
}
