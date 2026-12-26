public import Domain
import Foundation
import OneSQLite
import VigilWire

/// The JSON that a column holds, of a type of Domain's: a text that a caller sent is a value in it, and never a key.
func storedJSON<T: Encodable>(_ value: T) throws -> String {
  String(decoding: try OneRPCWire.json(of: value, nameOfTheWhole: "the \(T.self)"), as: UTF8.self)
}

extension WriteTx {
  /// Stores the id of a batch of `service`, whose newest it then is, or answers false when the project's batch is stored
  /// already.
  public func insertBatch(
    project: ProjectID, service: ServiceID, batchID: String, at now: Timestamp
  ) throws -> Bool {
    let inserted = try db.execute(
      """
      INSERT INTO batches (project_id, batch_id, received_at)
      VALUES (\(project.rawValue), \(batchID), \(now.rawValue))
      ON CONFLICT DO NOTHING
      """)
    guard inserted > 0 else { return false }
    try db.execute(
      "UPDATE services SET last_batch_at = \(now.rawValue) WHERE id = \(service.rawValue)")
    return true
  }

  /// The project's service of the name, adding it where there is none: a service is made by the first batch or registration that names
  /// it, its kind told by its name (`ServiceKind(named:)`).
  public func ensureService(project: ProjectID, name: String) throws -> StoredService {
    try db.execute(
      """
      INSERT INTO services (project_id, name, kind)
      VALUES (\(project.rawValue), \(name), \(ServiceKind(named: name).rawValue))
      ON CONFLICT DO NOTHING
      """)
    guard let held = try read.service(project: project, name: name) else {
      fatalError(
        "the project \(project.rawValue) has no service \(name), which this transaction inserted or "
          + "found held")
    }
    return held
  }

  /// The release's id, made where the service has none of the name, and said to be named on the day of `now`: written once
  /// a day, as every batch names its own. A server's, which has no build, is live as it is named.
  public func ensureRelease(
    service: ServiceID, version: String, build: String, at now: Timestamp
  ) throws -> ReleaseID {
    let held = try db.row(
      """
      SELECT id, seen_day FROM releases
      WHERE service_id = \(service.rawValue) AND version = \(version) AND build = \(build)
      """)
    guard let held else {
      let isAServers = build.isEmpty
      let release = ReleaseID(
        rawValue: try db.insert(
          """
          INSERT INTO releases (service_id, version, build, made_day, seen_day, live_at)
          VALUES (\(service.rawValue), \(version), \(build), \(now.day), \(now.day),
          \(isAServers ? now.rawValue : nil as Int64?))
          """))
      // a server that nobody registered is named by its commit
      if isAServers, let commit = CommitSHA(sha: version) {
        try holdFixes(release, of: service, commits: [commit])
      }
      return release
    }
    let id: ReleaseID = try held.raw("id")
    let seen: Int64 = try held["seen_day"]
    if seen < now.day {
      try db.execute("UPDATE releases SET seen_day = \(now.day) WHERE id = \(id.rawValue)")
    }
    return id
  }

  /// Records the binaries a launch of the release listed as the app's own, once: every launch of a build lists the
  /// same.
  public func setAppBinaries(_ binaries: [String], of release: ReleaseID) throws {
    try db.execute(
      """
      UPDATE releases SET app_binaries = \(try storedJSON(binaries)) WHERE id = \(release.rawValue)
      AND app_binaries IS NULL
      """)
  }

  /// Stores the launch of a batch of the release that sends reports, which each of them names, and answers its id with its
  /// row's bytes.
  public func insertLaunch(
    _ launch: ReportLaunch, service: ServiceID, release: ReleaseID, at now: Timestamp
  ) throws -> (id: BatchLaunchID, bytes: Int) {
    let launch = try storedJSON(launch)
    let id = try db.insert(
      """
      INSERT INTO batch_launches (service_id, release_id, received_at, launch)
      VALUES (\(service.rawValue), \(release.rawValue), \(now.rawValue), \(launch))
      """)
    return (BatchLaunchID(rawValue: id), launch.utf8.count)
  }
}

extension ReadTx {
  /// The reports the worker has not read.
  public func waitingReports() throws -> Int {
    try db.value(
      """
      SELECT COUNT(*) FROM reports WHERE symbolication = \(sql: waitingLiteral)
      """) ?? 0
  }

  /// The reports whose read failed, each read again when due.
  public func failedReports() throws -> Int {
    try db.value("SELECT COUNT(*) FROM reports WHERE next_try_at IS NOT NULL") ?? 0
  }
}
