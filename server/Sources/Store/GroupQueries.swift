public import Domain
import OneSQLite

/// The sums `Exposure(sums:)` reads, of `exposure_minutes` rows.
let exposureSums: SQL = """
  COALESCE(SUM(units_sampled), 0) AS units_sampled,
  COALESCE(SUM(units_estimated), 0.0) AS units_estimated,
  COALESCE(SUM(crashed_sampled), 0) AS crashed_sampled,
  COALESCE(SUM(crashed_estimated), 0.0) AS crashed_estimated
  """

extension Exposure {
  init(sums row: SQLiteRow) throws {
    self.init(
      units: Counted(
        sampled: Sampled(records: try row["units_sampled"]),
        estimated: Estimated(weight: try row["units_estimated"])),
      crashed: Counted(
        sampled: Sampled(records: try row["crashed_sampled"]),
        estimated: Estimated(weight: try row["crashed_estimated"])))
  }
}

/// The read of `ReadTx.groups`: the window's errors of each release, by the table's index of releases and minutes.
func groupsQuery(service: ServiceID, window: Window, skip: Int, limit: Int) -> SQL {
  """
  SELECT groups.id, groups.title, groups.outcome, SUM(error_minutes.count) AS events, COUNT(*) OVER () AS among
  FROM releases CROSS JOIN error_minutes ON error_minutes.release_id = releases.id
  JOIN groups ON groups.id = error_minutes.group_id
  WHERE releases.service_id = \(service.rawValue)
  AND error_minutes.minute BETWEEN \(window.minutes.lowerBound) AND \(window.minutes.upperBound)
  GROUP BY groups.id ORDER BY events DESC, groups.id LIMIT \(limit) OFFSET \(skip)
  """
}

/// The read of `ReadTx.groupEvents`.
func groupEventsQuery(_ group: GroupID, window: Window, skip: Int, limit: Int) -> SQL {
  """
  SELECT id, received_at, release_id, instance, blob_key IS NOT NULL AS body_kept, trace_id FROM reports
  WHERE group_id = \(group.rawValue)
  AND received_at BETWEEN \(window.first.rawValue) AND \(window.last.rawValue)
  ORDER BY received_at DESC, id DESC LIMIT \(limit) OFFSET \(skip)
  """
}

/// The read of `ReadTx.group`: the releases are named, here and in the reads after it, so that each one's minutes are
/// sought and not all the group ever had.
func groupQuery(_ id: GroupID, service: ServiceID, window: Window) -> SQL {
  """
  SELECT title, outcome, (SELECT COALESCE(SUM(count), 0) FROM error_minutes WHERE group_id = groups.id
  AND release_id IN (SELECT id FROM releases WHERE service_id = groups.service_id)
  AND minute BETWEEN \(window.minutes.lowerBound) AND \(window.minutes.upperBound)) AS events
  FROM groups WHERE id = \(id.rawValue) AND service_id = \(service.rawValue)
  """
}

/// A group's events in the window by `part` of a row, the newest first.
private func eventsQuery(of group: GroupID, by part: SQL, window: Window, limit: Int) -> SQL {
  """
  SELECT \(sql: part) AS part, SUM(count) AS events FROM error_minutes WHERE group_id = \(group.rawValue)
  AND release_id IN (SELECT release_id FROM group_releases WHERE group_id = \(group.rawValue))
  AND minute BETWEEN \(window.minutes.lowerBound) AND \(window.minutes.upperBound)
  GROUP BY part ORDER BY part DESC LIMIT \(limit)
  """
}

func eventsByReleaseQuery(of group: GroupID, window: Window, limit: Int) -> SQL {
  eventsQuery(of: group, by: "release_id", window: window, limit: limit)
}

/// The read of `ReadTx.groupHours`.
func groupHoursQuery(_ group: GroupID, window: Window, limit: Int) -> SQL {
  eventsQuery(of: group, by: "minute / 60", window: window, limit: limit)
}

/// The two reads of `ReadTx.groupInstalls`: how many each hour of a release holds, and how many distinct ones.
func groupInstallsQueries(_ group: GroupID, hours: ClosedRange<Int64>, release: ReleaseID?) -> (
  perHour: SQL, distinct: SQL
) {
  let of: SQL = """
    group_id = \(group.rawValue) AND hour BETWEEN \(hours.lowerBound) AND \(hours.upperBound)
    AND (\(release?.rawValue) IS NULL OR release_id = \(release?.rawValue))
    """
  return (
    "SELECT COUNT(*) FROM group_installs WHERE \(sql: of) GROUP BY hour, release_id",
    "SELECT COUNT(DISTINCT instance) FROM group_installs WHERE \(sql: of)"
  )
}

extension ReadTx {
  /// The service's groups with events in the window, most events first, past the first `skip`, at most `limit`, each
  /// with its newest `releases` releases there; and how many groups there are in all.
  public func groups(service: ServiceID, window: Window, releases: Int, skip: Int, limit: Int)
    throws -> (groups: [QueriedGroup], among: Int)
  {
    let rows = try db.rows(groupsQuery(service: service, window: window, skip: skip, limit: limit))
    return (
      try rows.map { row in
        let id: GroupID = try row.raw("id")
        return QueriedGroup(
          id: id, title: try row["title"], outcome: try row.raw("outcome"),
          events: try row["events"], installs: try groupInstalls(id, hours: window.hours),
          byRelease: try eventsByRelease(of: id, window: window, limit: releases))
      }, try rows.first.map { try $0["among"] } ?? 0
    )
  }

  /// The service's group with its events in the window, none of them too; nil where the service has no such group.
  public func group(_ id: GroupID, service: ServiceID, window: Window, releases: Int) throws
    -> QueriedGroup?
  {
    guard let row = try db.row(groupQuery(id, service: service, window: window)) else {
      return nil
    }
    return QueriedGroup(
      id: id, title: try row["title"], outcome: try row.raw("outcome"), events: try row["events"],
      installs: try groupInstalls(id, hours: window.hours),
      byRelease: try eventsByRelease(of: id, window: window, limit: releases))
  }

  private func eventsByRelease(of group: GroupID, window: Window, limit: Int) throws
    -> [QueriedGroup.Of]
  {
    try db.rows(eventsByReleaseQuery(of: group, window: window, limit: limit)).map { row in
      let release: ReleaseID = try row.raw("part")
      return QueriedGroup.Of(
        release: release, events: try row["events"],
        installs: try groupInstalls(group, hours: window.hours, release: release))
    }
  }

  /// The group's distinct installs in the hours, of one release where one is named.
  public func groupInstalls(
    _ group: GroupID, hours: ClosedRange<Int64>, release: ReleaseID? = nil
  ) throws -> GroupInstalls {
    let queries = groupInstallsQueries(group, hours: hours, release: release)
    let perHour: [Int] = try db.values(queries.perHour)
    let distinct = try db.value(queries.distinct) ?? 0
    return GroupInstalls(installs: distinct, isAtLeast: perHour.contains(installsPerHour))
  }

  public func groupTitle(_ group: GroupID) throws -> String? {
    try db.value("SELECT title FROM groups WHERE id = \(group.rawValue)")
  }

  /// The group's events in the window by hour, the newest first, at most `limit` hours.
  public func groupHours(_ group: GroupID, window: Window, limit: Int) throws -> [GroupHour] {
    try db.rows(groupHoursQuery(group, window: window, limit: limit))
      .map { GroupHour(hour: try $0["part"], events: try $0["events"]) }
  }

  /// The group's reports that arrived in the window, the newest first, past the first `skip`, at most `limit`.
  public func groupEvents(_ group: GroupID, window: Window, skip: Int, limit: Int) throws
    -> [GroupEvent]
  {
    try db.rows(groupEventsQuery(group, window: window, skip: skip, limit: limit)).map { row in
      GroupEvent(
        id: try row.raw("id"), receivedAt: try row.raw("received_at"),
        release: try row.raw("release_id"), instance: try row["instance"],
        isBodyKept: try row["body_kept"], traceID: try row["trace_id"])
    }
  }

  /// The releases of the ids, the newest first.
  public func releases(_ ids: [ReleaseID]) throws -> [QueriedRelease] {
    try db.rows(
      """
      SELECT id, version, build FROM releases
      WHERE id IN (SELECT value FROM json_each(\(try storedJSON(ids.map(\.rawValue))))) ORDER BY id DESC
      """
    ).map {
      QueriedRelease(id: try $0.raw("id"), version: try $0["version"], build: try $0["build"])
    }
  }
}
