public import Domain
import OneSQLite

extension WriteTx {
  /// Registers the release's commits, newest first, adding the release; answers its id. An app's is live from then on where
  /// installs enough launched it before. The problems whose fix it holds know it from
  /// then on.
  public func register(
    service: ServiceID, version: String, build: String, commits: [CommitSHA], at now: Timestamp
  ) throws -> ReleaseID {
    let release = try ensureRelease(
      service: service, version: version, build: build, at: now)
    // where the list has the commit that was the newest, the release holds all that it held, though the list may end before it now
    try db.execute(
      """
      DELETE FROM fix_releases WHERE release_id = \(release.rawValue) AND NOT EXISTS (SELECT 1 FROM releases
      JOIN json_each(\(try storedJSON(commits))) AS listed ON listed.value = \(sql: newestCommit) WHERE releases.id = \(release.rawValue))
      """)
    try db.execute(
      """
      UPDATE releases SET registered_at = \(now.rawValue), commits = \(try storedJSON(commits))
      WHERE id = \(release.rawValue)
      """)
    try goLive(release, at: now)
    try holdFixes(release, of: service, registeredWith: commits)
    return release
  }

  /// Takes a production launch of an app's release by an install, which is live from then on where that decides it.
  public func launched(_ release: ReleaseID, by install: String, at now: Timestamp) throws {
    let isOneMore = try db.execute(
      """
      INSERT INTO first_installs (release_id, instance)
      SELECT id, \(install) FROM releases WHERE id = \(release.rawValue) AND live_at IS NULL
      AND (SELECT COUNT(*) FROM first_installs WHERE release_id = releases.id) < \(installsOfALiveRelease)
      ON CONFLICT DO NOTHING
      """)
    if isOneMore == 1 { try goLive(release, at: now) }
  }

  /// Says that the release is live where it is registered and installs enough launched it, and forgets those.
  private func goLive(_ release: ReleaseID, at now: Timestamp) throws {
    let isLive = try db.execute(
      """
      UPDATE releases SET live_at = \(now.rawValue) WHERE id = \(release.rawValue) AND live_at IS NULL
      AND registered_at IS NOT NULL
      AND (SELECT COUNT(*) FROM first_installs WHERE release_id = releases.id) >= \(installsOfALiveRelease)
      """)
    guard isLive == 1 else { return }
    try db.execute("DELETE FROM first_installs WHERE release_id = \(release.rawValue)")
  }
}

extension ReadTx {
  /// Since when the release is live: nil of an app's that is not yet.
  public func liveSince(_ release: ReleaseID) throws -> Timestamp? {
    try db.row("SELECT live_at FROM releases WHERE id = \(release.rawValue)")?.rawIfAny("live_at")
  }
}
