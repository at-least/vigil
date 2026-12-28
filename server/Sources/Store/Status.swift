public import Domain
import OneSQLite

/// A service's errors that arrived since a time and stand in no group, with a frame whose symbol file was missing or could not be
/// read.
public struct ErrorsLackingAFile: Equatable, Sendable {
  public var count: Int
  public var newest: ReportID

  public init(count: Int, newest: ReportID) {
    self.count = count
    self.newest = newest
  }
}

/// What the releases of a service that `status` reads say of their debug ids.
public struct ReadReleases: Equatable, Sendable {
  /// The symbol files that they lack, each once: those of the newest release first, and one more than was asked for at the most.
  public var missing: [NamedDebugID]
  /// Those that hold as many debug ids as one may (`maxDebugIDsPerRelease`), the newest first.
  public var full: [ReleaseName]

  public init(missing: [NamedDebugID], full: [ReleaseName]) {
    self.missing = missing
    self.full = full
  }
}

extension ReadTx {
  /// When the oldest report the worker has not read arrived.
  public func oldestWaitingReport() throws -> Timestamp? {
    try db.row(oldestWaitingReportQuery)?.rawIfAny("oldest")
  }

  /// The service's release that was first named last, by a batch or by its registration.
  public func newestRelease(of service: ServiceID) throws -> ReleaseName? {
    try db.row(newestReleaseQuery(of: service)).map {
      ReleaseName(version: try $0["version"], build: try $0["build"])
    }
  }

  /// The service's errors that arrived since `time` and that lack a symbol file; nil of none.
  public func errorsLackingAFile(of service: ServiceID, since time: Timestamp) throws
    -> ErrorsLackingAFile?
  {
    guard let row = try db.row(errorsLackingAFileQuery(of: service, since: time)),
      let newest: ReportID = try row.rawIfAny("newest")
    else { return nil }
    return ErrorsLackingAFile(count: try row["count"], newest: newest)
  }

  /// Of the service's releases with a debug id that a call named on the day `keptFrom` or later: what the newest
  /// `maxReleasesRead` of those that a release step registered lack, and as many that nobody did. It ends at one file more
  /// than `limit`, so where many are lacked it reads few of the ids.
  public func readReleases(of service: ServiceID, project: ProjectID, keptFrom: Int64, limit: Int)
    throws -> ReadReleases
  {
    var read = ReadReleases(missing: [], full: [])
    for row in try db.rows(releasesWithDebugIDsQuery(of: service, keptFrom: keptFrom)) {
      if try row["is_full"] {
        read.full.append(ReleaseName(version: try row["version"], build: try row["build"]))
      }
      guard read.missing.count <= limit else { continue }
      let missing = try db.rows(
        missingFilesQuery(of: try row.raw("id"), project: project, limit: limit + 1)
      ).map {
        NamedDebugID(
          DebugID(kind: try $0.raw("kind"), id: try $0["debug_id"]), binary: try $0["binary"])
      }
      for file in missing where !read.missing.contains(where: { $0.debugID == file.debugID }) {
        read.missing.append(file)
      }
    }
    read.missing = Array(read.missing.prefix(limit + 1))
    return read
  }

  /// The newer of `days` on which what the project's apps, or its servers, sent made as many new groups as a day may.
  public func dayFullOfNewGroups(
    of project: ProjectID, sender: IngestKeyKind, among days: ClosedRange<Int64>
  ) throws -> Int64? {
    try db.value(
      """
      SELECT MAX(day) FROM sender_days WHERE project_id = \(project.rawValue) AND sender = \(sender.rawValue)
      AND day BETWEEN \(days.lowerBound) AND \(days.upperBound) AND new_groups >= \(maxNewGroupsPerDay)
      """)
  }
}

/// The read of `ReadTx.oldestWaitingReport`. It names its index, which holds the waiting ones alone: SQLite would go
/// through all the reports by their arrival until one waits, and mostly none does.
let oldestWaitingReportQuery: SQL = """
  SELECT MIN(received_at) AS oldest FROM reports INDEXED BY reports_waiting
  WHERE symbolication = \(sql: waitingLiteral)
  """

/// The read of `ReadTx.newestRelease`, which leaves out one that the sweep has begun to delete.
func newestReleaseQuery(of service: ServiceID) -> SQL {
  """
  SELECT version, build FROM releases WHERE service_id = \(service.rawValue) AND version <> \(versionOfNoCaller)
  ORDER BY id DESC LIMIT 1
  """
}

/// A row of `reports` that `ReadTx.errorsLackingAFile` counts, as the partial index over them says it: `Naming.noSymbolFile` and
/// `Naming.unreadable` as `storedJSON` writes them. A key of the stored JSON is a name of Domain's alone, and what an app sent
/// is a value of it, whose quotes are escaped, so only a frame's naming has these bytes. The JSON is parsed last, of a report that
/// has them, as that of a crafted one is 5 MB.
let isAnErrorLackingAFile: SQL = """
  group_id IS NULL AND counts
  AND (instr(symbolication, '"noSymbolFile":{') > 0 OR instr(symbolication, '"unreadable":{') > 0)
  AND json_extract(symbolication, '$.done._0.outcome') IN ('crash', 'hang', 'loggedError')
  """

/// The read of `ReadTx.errorsLackingAFile`, which the index alone answers.
func errorsLackingAFileQuery(of service: ServiceID, since time: Timestamp) -> SQL {
  """
  SELECT COUNT(*) AS count, MAX(id) AS newest FROM reports INDEXED BY reports_lacking_a_file
  WHERE service_id = \(service.rawValue) AND received_at >= \(time.rawValue) AND \(sql: isAnErrorLackingAFile)
  """
}

/// The releases of `ReadTx.readReleases`, the newest first, each kind by an index of its own.
func releasesWithDebugIDsQuery(of service: ServiceID, keptFrom: Int64) -> SQL {
  func newest(_ kind: SQL, by index: SQL) -> SQL {
    """
    SELECT id, version, build, debug_ids >= \(maxDebugIDsPerRelease) AS is_full FROM (SELECT * FROM releases
    INDEXED BY \(sql: index) WHERE \(sql: kind) AND service_id = \(service.rawValue) AND seen_day >= \(keptFrom)
    AND debug_ids > 0 ORDER BY id DESC LIMIT \(maxReleasesRead))
    """
  }
  return """
    \(sql: newest(isRegisteredOrAServers, by: "releases_registered")) UNION ALL
    \(sql: newest(isUnregistered, by: "releases_unregistered_by_day")) ORDER BY id DESC
    """
}

/// The first `limit` of the debug ids that the release named and that have neither a symbol file nor a binary that was declared
/// symbol-less.
func missingFilesQuery(of release: ReleaseID, project: ProjectID, limit: Int) -> SQL {
  """
  SELECT kind, debug_id, binary FROM release_debug_ids AS ids WHERE release_id = \(release.rawValue)
  AND NOT EXISTS (SELECT 1 FROM symbol_files WHERE project_id = \(project.rawValue) AND kind = ids.kind
  AND debug_id = ids.debug_id) AND NOT EXISTS (SELECT 1 FROM symbolless_binaries
  WHERE project_id = \(project.rawValue) AND name = ids.binary)
  ORDER BY kind, debug_id LIMIT \(limit)
  """
}
