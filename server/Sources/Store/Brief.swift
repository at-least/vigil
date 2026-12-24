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
  /// Whether a release that met it before `firstRelease` is no longer kept.
  public var isFirstReleaseSwept: Bool
  public var madeAt: Timestamp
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
  /// Whether an app's launch in the sample sent it, whose lines come by themselves.
  public var isSampled: Bool
  /// Of the iOS app that sent it, as its grouping read them; empty of any other.
  public var appBinaries: [String]
  public var resolved: Resolved
}

public struct BriefLogEntry: Equatable, Sendable {
  public var at: Timestamp
  public var author: String
  public var entry: FindingLogEntry
}

/// A look a finding's log holds, with what it found risen.
public struct LoggedLook: Equatable, Sendable {
  public var deploy: DeployID
  public var evidence: Evidence
  public var found: Regression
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

  /// The `newest` last entries of the finding's log, oldest first, of all it has.
  public func findingLog(_ id: FindingID, newest: Int) throws -> Listed<BriefLogEntry> {
    let rows = try db.rows(findingLogQuery(id, newest: newest))
    return Listed(
      try rows.reversed().map {
        BriefLogEntry(
          at: try $0.raw("at"), author: try $0["author"], entry: try $0.json("entry"))
      }, of: try among(rows))
  }

  /// The newest look in the finding's log, of `deploy` alone where one is given, that found a subject risen that
  /// `isSought` answers true for. The looks are read one at a time, as the newest mostly is the one.
  public func newestLook(
    inLogOf id: FindingID, of deploy: DeployID?, finding isSought: (FindingSubject) -> Bool
  ) throws -> LoggedLook? {
    var before = Int64.max
    while let row = try db.row(newestLookQuery(inLogOf: id, of: deploy, before: before)) {
      before = try row["id"]
      switch try row.json("entry") as FindingLogEntry {
      case .opened(let evidence, let found, let deploy),
        .recurred(let evidence, let found?, let deploy):
        if isSought(found.subject) {
          return LoggedLook(deploy: deploy, evidence: evidence, found: found)
        }
      case .recurred(_, nil, _), .openedUntracked, .note, .moved: continue
      }
    }
    return nil
  }

  /// The newest look in the finding's log that saw its subject again, whether or not it found it risen, and how many
  /// other deploys' looks did.
  public func newestRecurrence(inLogOf id: FindingID) throws -> (
    deploy: DeployID, lookedAt: Timestamp, otherDeploys: Int
  )? {
    try db.row(newestRecurrenceQuery(inLogOf: id)).map {
      (try $0.raw("deploy"), try $0.raw("looked_at"), try $0["others"])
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
        SELECT groups.title, groups.first_release_id, groups.first_release_is_swept, groups.made_at, releases.version, releases.build FROM groups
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
      isFirstReleaseSwept: try row["first_release_is_swept"], madeAt: try row.raw("made_at"),
      firstVersion: try row["version"],
      firstBuild: try row["build"], byRelease: byRelease)
  }

  /// Of its service's releases before `release`, the newest `limit` whose unsymbolicated errors of the minutes before a group
  /// was made, those still counted, may be of the group, whose frames the files `named` are of (`mayHaveHidden`), by
  /// release, each with those errors and the first `maxMissingListed` of the files that may have hidden it, of each error
  /// those that its row names.
  public func unsymbolicatedBefore(
    _ release: ReleaseID, madeAt: Timestamp, thatMayHaveHiddenAGroupNamedBy named: [DebugID],
    limit: Int
  ) throws -> Listed<(version: String, build: String, lacked: LackedFiles, errors: Int)> {
    let hid = try mayHaveHidden(groupNamedBy: named)
    let releases = try db.rows(
      unsymbolicatedBeforeQuery(release, madeAt: madeAt, lacking: hid, limit: limit))
    return Listed(
      try releases.reversed().map { row in
        let release: ReleaseID = try row.raw("id")
        let files = try db.rows(
          lackedFilesQuery(
            by: "release_id = \(release.rawValue) AND minute < \(madeAt.minute)", that: hid,
            limit: maxMissingListed))
        return (
          version: try row["version"], build: try row["build"],
          lacked: LackedFiles(
            try files.map { try $0.json("file") }, of: try among(files),
            isAtLeast: try row["is_cut"]),
          errors: try row["errors"]
        )
      }, of: try among(releases))
  }

  /// Of its service's releases before `release`, the newest `limit` that have errors, still counted and of the minutes before a
  /// group was made, whose day had no room for their group (`maxNewGroupsPerDay`), by release, each with those errors.
  public func errorsPastTheDaysGroups(before release: ReleaseID, madeAt: Timestamp, limit: Int)
    throws -> Listed<(version: String, build: String, errors: Int)>
  {
    let releases = try db.rows(
      errorsPastTheDaysGroupsQuery(before: release, madeAt: madeAt, limit: limit))
    return Listed(
      try releases.reversed().map {
        (version: try $0["version"], build: try $0["build"], errors: try $0["errors"])
      }, of: try among(releases))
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
      let launch = try row["is_an_apps"] ? reportLaunch(row) : nil
      reports.append(
        BriefReport(
          id: id, receivedAt: try row.raw("received_at"), loggedAt: try row.rawIfAny("logged_at"),
          version: try row["version"],
          build: try row["build"],
          instance: try row["instance"], traceID: try row["trace_id"],
          isBodyKept: try row["body_kept"], isSampled: launch?.sampledAt != nil,
          appBinaries: launch?.appBinaries ?? [],
          resolved: resolved))
    }
    return reports
  }
}

/// The read of `ReadTx.findingLog`.
func findingLogQuery(_ id: FindingID, newest: Int) -> SQL {
  """
  SELECT at, author, entry,
  (SELECT COUNT(*) FROM finding_log WHERE finding_id = \(id.rawValue)) AS among
  FROM finding_log WHERE finding_id = \(id.rawValue) ORDER BY id DESC LIMIT \(newest)
  """
}

/// The read of `ReadTx.newestRecurrence`.
func newestRecurrenceQuery(inLogOf id: FindingID) -> SQL {
  """
  SELECT json_extract(entry, '$.recurred.deploy') AS deploy,
  json_extract(entry, '$.recurred._0.lookedAt') AS looked_at,
  (SELECT COUNT(DISTINCT json_extract(entry, '$.recurred.deploy')) FROM finding_log
    WHERE finding_id = \(id.rawValue)) - 1 AS others
  FROM finding_log WHERE finding_id = \(id.rawValue) AND json_extract(entry, '$.recurred') IS NOT NULL
  ORDER BY id DESC LIMIT 1
  """
}

/// The read of `ReadTx.newestLook`.
func newestLookQuery(inLogOf id: FindingID, of deploy: DeployID?, before entry: Int64) -> SQL {
  let ofDeploy: SQL =
    deploy.map {
      """
      AND \($0.rawValue) IN (json_extract(entry, '$.opened.deploy'), json_extract(entry, '$.recurred.deploy'))
      """
    } ?? ""
  return """
    SELECT id, entry FROM finding_log WHERE finding_id = \(id.rawValue) AND id < \(entry)
    AND COALESCE(json_extract(entry, '$.opened.found'), json_extract(entry, '$.recurred.found')) IS NOT NULL
    \(sql: ofDeploy) ORDER BY id DESC LIMIT 1
    """
}

/// The read of `ReadTx.unsymbolicatedBefore`.
func unsymbolicatedBeforeQuery(
  _ release: ReleaseID, madeAt: Timestamp, lacking hid: SQL, limit: Int
) -> SQL {
  """
  SELECT releases.id, releases.version, releases.build, SUM(unsymbolicated_minutes.count) AS errors,
  MAX(\(sql: isCut)) AS is_cut, COUNT(*) OVER () AS among
  \(sql: unsymbolicatedErrors(before: release, madeAt: madeAt))
  AND EXISTS (SELECT 1 FROM json_each(unsymbolicated_minutes.missing, '$.rows') AS file WHERE \(sql: hid))
  GROUP BY releases.id ORDER BY releases.id DESC LIMIT \(limit)
  """
}

/// The read of `ReadTx.errorsPastTheDaysGroups`.
func errorsPastTheDaysGroupsQuery(before release: ReleaseID, madeAt: Timestamp, limit: Int) -> SQL {
  """
  SELECT releases.version, releases.build, SUM(unsymbolicated_minutes.count) AS errors,
  COUNT(*) OVER () AS among
  \(sql: unsymbolicatedErrors(before: release, madeAt: madeAt)) AND NOT \(sql: lackedAFile)
  GROUP BY releases.id ORDER BY releases.id DESC LIMIT \(limit)
  """
}

/// The rows of `unsymbolicated_minutes` of the releases of its service before `release` and of the minutes before `madeAt`,
/// with those releases.
private func unsymbolicatedErrors(before release: ReleaseID, madeAt: Timestamp) -> SQL {
  """
  FROM unsymbolicated_minutes JOIN releases ON releases.id = unsymbolicated_minutes.release_id
  WHERE releases.service_id = (SELECT service_id FROM releases WHERE id = \(release.rawValue))
  AND releases.id < \(release.rawValue) AND unsymbolicated_minutes.minute < \(madeAt.minute)
  """
}

/// Whether `file`, a symbol file that an earlier error lacked, may have kept an error of a group from being read: a file of
/// a frame of the group (`named`: one that names it now, or one its declared symbol-less binary never gets), by its id; and
/// any R8 mapping when a mapping names one, since each build has a mapping of its own id, so the same crash lacked another.
private func mayHaveHidden(groupNamedBy named: [DebugID]) throws -> SQL {
  let isOfAFrame: SQL =
    "\(sql: fileAlone("file.value")) IN (SELECT value FROM json_each(\(try storedJSON(named))))"
  return named.contains { $0.kind == .r8Mapping }
    ? """
    (\(sql: isOfAFrame) OR json_extract(file.value, '$.kind') = \(SymbolFileKind.r8Mapping.rawValue))
    """ : isOfAFrame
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
