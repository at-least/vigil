public import Domain
import OneSQLite

extension WriteTx {
  /// Registers the release's commits, newest first, adding the release; answers its id.
  public func register(
    service: ServiceID, version: String, build: String, commits: [CommitSHA], at now: Timestamp
  ) throws -> ReleaseID {
    let release = try ensureRelease(
      service: service, version: version, build: build, at: now)
    try db.execute(
      """
      UPDATE releases SET registered_at = \(now.rawValue), commits = \(try storedJSON(commits))
      WHERE id = \(release.rawValue)
      """)
    return release
  }
}
