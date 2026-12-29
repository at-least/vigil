public import Domain
import Foundation
import OneSQLite

/// A release that is live, as the rules ask of it.
public struct LiveRelease: Equatable, Sendable {
  public var id: ReleaseID
  public var liveAt: Timestamp
}

/// Which counts a share is asked of: those of so many releases, from an hour on, without the hours whose counts are not whole.
public struct CountedIn: Equatable, Sendable {
  public var releases: [ReleaseID]
  public var from: Int64
  /// The first hour after them, nil where they go on until now.
  public var to: Int64?
  /// Hours of days on which the rows of counts were all made (`maxNewRunCountsPerDay`): what would have wanted a new row then is
  /// counted under another name, so a share of such an hour would say what is not so.
  public var leftOut: [Int64]

  public init(releases: [ReleaseID], from: Int64, to: Int64? = nil, leftOut: [Int64]) {
    self.releases = releases
    self.from = from
    self.to = to
    self.leftOut = leftOut
  }

  /// Its hours as times, those without a break together: from each first one until the second, which is not of it.
  var wholeTimes: [[Int64]] {
    var times: [[Int64]] = []
    var next = from
    let end = to ?? .max
    for hour in leftOut.sorted() where hour >= next && hour < end {
      if hour > next { times.append([next, hour]) }
      next = hour + 1
    }
    if next < end { times.append([next, end]) }
    return times.map { $0.map { Timestamp(clampingHours: $0).rawValue } }
  }

  /// The condition on a table with a release and an hour.
  func holds() throws -> SQL {
    let ids = try storedJSON(releases.map(\.rawValue))
    let hours: SQL = to.map { "hour >= \(from) AND hour < \($0)" } ?? "hour >= \(from)"
    guard !leftOut.isEmpty else {
      return "release_id IN (\(sql: idsListed(ids))) AND \(sql: hours)"
    }
    return """
      release_id IN (\(sql: idsListed(ids))) AND \(sql: hours)
      AND hour NOT IN (\(sql: idsListed(try storedJSON(leftOut))))
      """
  }
}

/// What the events of a service's groups are shares of.
enum CountedAs {
  case launches, requests, allRuns
}

extension ServiceKind {
  /// In the order in which they are asked for: the first of which there is any is the one.
  var countedAs: [CountedAs] {
    switch self {
    case .app: [.launches]
    case .server: [.requests, .allRuns]
    }
  }
}

/// How many runs of a name ended so in a release, whatever their part.
public struct RunsOfAnEnd: Equatable, Sendable {
  public var outcome: RunOutcome
  public var word: String
  public var release: ReleaseID
  public var runs: Int
}

extension ReadTx {
  /// The live releases of the service that a call named on the day or later, in the order in which they were first named: the
  /// `maxReleasesRead` that were named last, where there are more.
  public func liveReleases(of service: ServiceID, namedSince day: Int64) throws -> [LiveRelease] {
    try db.rows(
      """
      SELECT id, live_at FROM releases INDEXED BY releases_live WHERE service_id = \(service.rawValue)
      AND \(sql: isRegisteredOrAServers) AND live_at IS NOT NULL AND seen_day >= \(day)
      ORDER BY seen_day DESC, id DESC LIMIT \(maxReleasesRead)
      """
    ).map { LiveRelease(id: try $0.raw("id"), liveAt: try $0.raw("live_at")) }
      .sorted { $0.id.rawValue < $1.id.rawValue }
  }

  /// The hours from `hour` on whose counts of the project's apps, or its servers, are not whole.
  public func hoursNotWhole(of project: ProjectID, sender: IngestKeyKind, from hour: Int64) throws
    -> [Int64]
  {
    let since: [Int64] = try db.values(
      """
      SELECT counts_full_since FROM sender_days WHERE project_id = \(project.rawValue) AND sender = \(sender.rawValue)
      AND day >= \(hour / 24) AND counts_full_since IS NOT NULL
      """)
    return since.map { Timestamp(rawValue: $0) }.flatMap { full in
      (full.hour..<(full.day + 1) * 24).filter { $0 >= hour }
    }
  }

  /// What the events of a service's groups are shares of, by release: an app's launches, and a server's requests, or all its runs
  /// where it answers none.
  // lookup: a release's whole, found by the release
  public func wholes(of service: StoredService, in counted: CountedIn) throws
    -> [ReleaseID: Int]
  {
    try firstCounted(of: service.kind.countedAs, of: service, in: counted).wholes
  }

  /// The counts by release of the first of the kinds of which there is any, or of the last.
  // lookup: a release's whole, found by the release
  func firstCounted(of kinds: [CountedAs], of service: StoredService, in counted: CountedIn) throws
    -> (as: CountedAs, wholes: [ReleaseID: Int])
  {
    for kind in kinds.dropLast() {
      let wholes = try wholes(as: kind, of: service, in: counted)
      if !wholes.isEmpty { return (kind, wholes) }
    }
    let last = kinds[kinds.count - 1]
    return (last, try wholes(as: last, of: service, in: counted))
  }

  // lookup: a release's whole, found by the release
  private func wholes(as kind: CountedAs, of service: StoredService, in counted: CountedIn) throws
    -> [ReleaseID: Int]
  {
    func runs(_ kinds: SQL) throws -> [SQLiteRow] {
      try db.rows(
        """
        SELECT release_id, SUM(runs) AS runs FROM run_hours WHERE end_id IN (SELECT run_ends.id FROM run_names
        CROSS JOIN run_ends ON run_ends.name_id = run_names.id WHERE run_names.service_id = \(service.id.rawValue)
        AND run_names.counts\(sql: kinds)) AND \(sql: try counted.holds()) GROUP BY release_id
        """)
    }
    let rows =
      switch kind {
      case .launches:
        try db.rows(
          """
          SELECT release_id, SUM(launches) AS runs FROM launch_hours WHERE \(sql: try counted.holds()) GROUP BY release_id
          """)
      case .requests: try runs(" AND run_names.kind = \(RunKind.request.rawValue)")
      case .allRuns: try runs("")
      }
    // lookup: as of the answer
    return Dictionary(
      uniqueKeysWithValues: try rows.map { (try $0.raw("release_id"), try $0["runs"]) })
  }

  /// The events of the group by release.
  // lookup: a release's events, found by the release
  public func events(of group: GroupID, in counted: CountedIn) throws
    -> [ReleaseID: Int]
  {
    Dictionary(
      uniqueKeysWithValues: try db.rows(
        """
        SELECT release_id, SUM(events) AS events FROM group_hours WHERE group_id = \(group.rawValue)
        AND \(sql: try counted.holds()) GROUP BY release_id
        """
      ).map { (try $0.raw("release_id"), try $0["events"]) })
  }

  /// The runs of the name by how they ended and by release.
  public func runs(of name: RunNameID, in counted: CountedIn) throws -> [RunsOfAnEnd] {
    try db.rows(
      """
      SELECT outcome, word, release_id, SUM(runs) AS runs FROM run_ends CROSS JOIN run_hours ON end_id = run_ends.id
      AND \(sql: try counted.holds()) WHERE name_id = \(name.rawValue) GROUP BY outcome, word, release_id
      ORDER BY outcome, word, release_id
      """
    ).map {
      RunsOfAnEnd(
        outcome: try $0.raw("outcome"), word: try $0["word"], release: try $0.raw("release_id"),
        runs: try $0["runs"])
    }
  }

  /// How long the `ok` runs of the name took, by release.
  // lookup: a release's durations, found by the release
  public func durations(of name: RunNameID, in counted: CountedIn) throws
    -> [ReleaseID: RunDurations]
  {
    // lookup: as of the answer
    var byRelease: [ReleaseID: RunDurations] = [:]
    try db.forEachRow(
      """
      SELECT release_id, durations FROM run_ends CROSS JOIN run_hours ON end_id = run_ends.id
      AND \(sql: try counted.holds()) WHERE name_id = \(name.rawValue) AND outcome = \(RunOutcome.ok.rawValue)
      """
    ) { row in
      let durations: RunDurations = try row.json("durations")
      byRelease[try row.raw("release_id"), default: RunDurations()] += durations
    }
    return byRelease
  }
}
