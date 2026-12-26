public import Domain
import OneSQLite

/// The read of `ReadTx.groups`: the window's events of each release, by the table's index of releases and hours.
func groupsQuery(service: ServiceID, window: Window, skip: Int, limit: Int) -> SQL {
  """
  SELECT groups.id, groups.title, groups.outcome, SUM(group_hours.events) AS events, COUNT(*) OVER () AS among
  FROM releases CROSS JOIN group_hours ON group_hours.release_id = releases.id
  JOIN groups ON groups.id = group_hours.group_id
  WHERE releases.service_id = \(service.rawValue)
  AND group_hours.hour BETWEEN \(window.hours.lowerBound) AND \(window.hours.upperBound)
  GROUP BY groups.id ORDER BY events DESC, groups.id LIMIT \(limit) OFFSET \(skip)
  """
}

/// The read of `ReadTx.groupReports`.
func groupReportsQuery(_ group: GroupID, window: Window, skip: Int, limit: Int) -> SQL {
  """
  SELECT id, received_at, at, release_id, instance, \(sql: isBodyKept) AS body_kept, trace_id FROM reports
  WHERE group_id = \(group.rawValue) AND at BETWEEN \(window.first.rawValue) AND \(window.last.rawValue)
  ORDER BY at DESC, id DESC LIMIT \(limit) OFFSET \(skip)
  """
}

/// The read of `ReadTx.group`.
func groupQuery(_ id: GroupID, service: ServiceID, window: Window) -> SQL {
  """
  SELECT title, outcome, (SELECT COALESCE(SUM(events), 0) FROM group_hours WHERE group_id = groups.id
  AND hour BETWEEN \(window.hours.lowerBound) AND \(window.hours.upperBound)) AS events
  FROM groups WHERE id = \(id.rawValue) AND service_id = \(service.rawValue)
  """
}

/// A group's events in the window by `part` of a row's key, the newest first.
private func eventsQuery(of group: GroupID, by part: SQL, window: Window, limit: Int) -> SQL {
  """
  SELECT \(sql: part) AS part, SUM(events) AS events FROM group_hours WHERE group_id = \(group.rawValue)
  AND hour BETWEEN \(window.hours.lowerBound) AND \(window.hours.upperBound)
  GROUP BY part ORDER BY part DESC LIMIT \(limit)
  """
}

func eventsByReleaseQuery(of group: GroupID, window: Window, limit: Int) -> SQL {
  eventsQuery(of: group, by: "release_id", window: window, limit: limit)
}

/// The read of `ReadTx.groupHours`.
func groupHoursQuery(_ group: GroupID, window: Window, limit: Int) -> SQL {
  eventsQuery(of: group, by: "hour", window: window, limit: limit)
}

/// The read of `ReadTx.installs`, of the hours' reports that are kept.
func installsQuery(_ group: GroupID, hours: ClosedRange<Int64>, release: ReleaseID?) -> SQL {
  """
  SELECT COUNT(DISTINCT instance) FROM reports
  WHERE group_id = \(group.rawValue) AND \(sql: happened(in: hours, release: release))
  """
}

/// The read of `ReadTx.callers`: of each of the hours' reports that are kept, who called for the runs of its process that are of its
/// trace.
func callersQuery(_ group: GroupID, hours: ClosedRange<Int64>, release: ReleaseID?) -> SQL {
  """
  SELECT COUNT(DISTINCT runs.caller) FROM reports CROSS JOIN runs ON runs.trace_id = unhex(reports.trace_id)
  AND runs.instance = reports.instance
  WHERE reports.group_id = \(group.rawValue) AND \(sql: happened(in: hours, release: release))
  """
}

private func happened(in hours: ClosedRange<Int64>, release: ReleaseID?) -> SQL {
  """
  reports.at >= \(Timestamp(clampingHours: hours.lowerBound).rawValue)
  AND reports.at < \(Timestamp(clampingHours: hours.upperBound + 1).rawValue)
  AND (\(release?.rawValue) IS NULL OR reports.release_id = \(release?.rawValue))
  """
}

extension ReadTx {
  /// The service's groups with events in the window, most events first, past the first `skip`, at most `limit`, each
  /// with its newest `releases` releases there.
  public func groups(
    of service: StoredService, window: Window, releases: Int, skip: Int, limit: Int
  )
    throws -> Listed<QueriedGroup>
  {
    let rows = try db.rows(
      groupsQuery(service: service.id, window: window, skip: skip, limit: limit))
    return Listed(
      try rows.map {
        try queriedGroup(
          try $0.raw("id"), row: $0, of: service.kind, window: window, releases: releases)
      }, of: try among(rows))
  }

  /// The service's group with its events in the window, none of them too; nil where the service has no such group.
  public func group(_ id: GroupID, of service: StoredService, window: Window, releases: Int) throws
    -> QueriedGroup?
  {
    try db.row(groupQuery(id, service: service.id, window: window)).map {
      try queriedGroup(id, row: $0, of: service.kind, window: window, releases: releases)
    }
  }

  private func queriedGroup(
    _ id: GroupID, row: SQLiteRow, of kind: ServiceKind, window: Window, releases: Int
  ) throws -> QueriedGroup {
    QueriedGroup(
      id: id, title: try row["title"], outcome: try row.raw("outcome"), events: try row["events"],
      seenBy: try seenBy(id, of: kind, hours: window.hours, release: nil),
      byRelease: try db.rows(eventsByReleaseQuery(of: id, window: window, limit: releases)).map {
        let release: ReleaseID = try $0.raw("part")
        return QueriedGroup.Of(
          release: release, events: try $0["events"],
          seenBy: try seenBy(id, of: kind, hours: window.hours, release: release))
      })
  }

  /// How many different installs, or of a server callers, the hours' reports of the group that are kept are of, in one release where
  /// one is named.
  private func seenBy(
    _ group: GroupID, of kind: ServiceKind, hours: ClosedRange<Int64>, release: ReleaseID?
  ) throws -> Int {
    let query =
      switch kind {
      case .app: installsQuery(group, hours: hours, release: release)
      case .server: callersQuery(group, hours: hours, release: release)
      }
    return try db.value(query) ?? 0
  }

  /// The group's events in the window by hour, the newest first, at most `limit` hours.
  public func groupHours(_ group: GroupID, window: Window, limit: Int) throws -> [GroupHour] {
    try db.rows(groupHoursQuery(group, window: window, limit: limit))
      .map { GroupHour(hour: try $0["part"], events: try $0["events"]) }
  }

  /// The group's reports that happened in the window, the newest first, past the first `skip`, at most `limit`.
  public func groupReports(_ group: GroupID, window: Window, skip: Int, limit: Int) throws
    -> [GroupReport]
  {
    try db.rows(groupReportsQuery(group, window: window, skip: skip, limit: limit)).map { row in
      GroupReport(
        id: try row.raw("id"), receivedAt: try row.raw("received_at"), at: try row.raw("at"),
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
