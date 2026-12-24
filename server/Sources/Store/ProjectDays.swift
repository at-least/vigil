public import Domain
import OneSQLite

extension ReadTx {
  /// What the project stored on the day, by its key: nothing where no batch of it came yet.
  public func projectDay(_ day: Int64, of project: ProjectID) throws -> ProjectDay {
    try db.row(projectDayQuery(day, of: project)).map(ProjectDay.init(row:)) ?? ProjectDay(day: day)
  }

  /// How many groups were made of what came to the project on the day.
  public func newGroups(on day: Int64, of project: ProjectID) throws -> Int {
    try db.value(
      "SELECT new_groups FROM project_days WHERE project_id = \(project.rawValue) AND day = \(day)")
      ?? 0
  }

  /// The project's days from `firstDay` on that did not store everything, the newest first.
  public func fullDays(of project: ProjectID, from firstDay: Int64) throws -> [ProjectDay] {
    try db.rows(
      """
      SELECT day, rows, bytes, problems_alone_since, counts_alone_since FROM project_days
      WHERE project_id = \(project.rawValue) AND day >= \(firstDay) AND problems_alone_since IS NOT NULL
      ORDER BY day DESC
      """
    ).map(ProjectDay.init(row:))
  }

  /// What came of each service of the project on the day while it had room, by the service whose rate sampled it, by both names.
  public func serviceDays(_ day: Int64, of project: ProjectID) throws -> [ServiceDay] {
    try db.rows(
      """
      SELECT services.name AS service, origins.name AS origin, origins.settings, rows, sampled_rows, bytes, sampled_bytes
      FROM services
      CROSS JOIN service_days ON service_days.service_id = services.id AND service_days.day = \(day)
      JOIN services AS origins ON origins.id = service_days.origin_service_id
      WHERE services.project_id = \(project.rawValue) ORDER BY services.name, origins.name
      """
    ).map { row in
      let settings: ServiceSettings = try row.json("settings")
      return ServiceDay(
        service: try row["service"], origin: try row["origin"], rate: settings.rate,
        use: DayUse(
          rows: Portion(all: try row["rows"], sampled: try row["sampled_rows"]),
          bytes: Portion(all: try row["bytes"], sampled: try row["sampled_bytes"])))
    }
  }
}

extension ReadTx {
  /// The group's events of the minutes.
  public func events(of group: GroupID, minutes: ClosedRange<Int64>) throws -> Int {
    try db.value(
      """
      SELECT COALESCE(SUM(count), 0) FROM error_minutes WHERE group_id = \(group.rawValue)
      AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)
      """) ?? 0
  }

  /// The errors of the service's releases in the minutes that are in no group for want of a symbol file.
  public func errorsLackingAFile(of service: ServiceID, minutes: ClosedRange<Int64>) throws -> Int {
    try db.value(errorsLackingAFileQuery(of: service, minutes: minutes)) ?? 0
  }

  /// The operation's problems of the minutes, or with `areProblems` false its sampled runs that were none.
  public func runs(
    service: ServiceID, name: String, areProblems: Bool, minutes: ClosedRange<Int64>
  ) throws -> Int {
    try db.value(
      """
      SELECT COALESCE(SUM(\(sql: areProblems ? "problems" : "count - failed - over_budget")), 0)
      FROM operation_minutes WHERE service_id = \(service.rawValue) AND name = \(name)
      AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound)
      """) ?? 0
  }
}

/// The read of `ReadTx.errorsLackingAFile`.
func errorsLackingAFileQuery(of service: ServiceID, minutes: ClosedRange<Int64>) -> SQL {
  """
  SELECT COALESCE(SUM(count), 0) FROM unsymbolicated_minutes
  WHERE release_id IN (SELECT id FROM releases WHERE service_id = \(service.rawValue))
  AND minute BETWEEN \(minutes.lowerBound) AND \(minutes.upperBound) AND json_extract(missing, '$.count') > 0
  """
}

/// The read of `ReadTx.projectDay`.
func projectDayQuery(_ day: Int64, of project: ProjectID) -> SQL {
  """
  SELECT day, rows, bytes, problems_alone_since, counts_alone_since FROM project_days
  WHERE project_id = \(project.rawValue) AND day = \(day)
  """
}

extension ProjectDay {
  fileprivate init(row: SQLiteRow) throws {
    self.init(
      day: try row["day"], rows: try row["rows"], bytes: try row["bytes"],
      problemsAloneSince: try row.rawIfAny("problems_alone_since"),
      countsAloneSince: try row.rawIfAny("counts_alone_since"))
  }
}

extension WriteTx {
  /// Counts what a batch of the service stored at `now`, by the service whose rate sampled it, on the project's day, whose
  /// row before it is `day`: answers what the day stores from then on for each bound that the batch reached.
  public func addToDay(
    _ uses: [(origin: ServiceID, use: DayUse)], of service: ServiceID, project: ProjectID,
    _ day: ProjectDay,
    at now: Timestamp
  ) throws -> [DayRoom] {
    let stored = uses.filter { $0.use.rows.all > 0 }
    guard !stored.isEmpty else { return [] }
    for (origin, use) in stored {
      try db.execute(
        """
        INSERT INTO service_days (service_id, day, origin_service_id, rows, sampled_rows, bytes, sampled_bytes)
        VALUES (\(service.rawValue), \(day.day), \(origin.rawValue), \(use.rows.all), \(use.rows.sampled),
        \(use.bytes.all), \(use.bytes.sampled))
        ON CONFLICT DO UPDATE SET rows = rows + excluded.rows, sampled_rows = sampled_rows + excluded.sampled_rows,
        bytes = bytes + excluded.bytes, sampled_bytes = sampled_bytes + excluded.sampled_bytes
        """)
    }
    var day = day
    let reached = day.add(stored.reduce(.none) { $0 + $1.use }, at: now)
    try db.execute(
      """
      INSERT INTO project_days (project_id, day, rows, bytes, problems_alone_since, counts_alone_since, new_groups)
      VALUES (\(project.rawValue), \(day.day), \(day.rows), \(day.bytes), \(day.problemsAloneSince?.rawValue),
      \(day.countsAloneSince?.rawValue), 0) ON CONFLICT DO UPDATE SET rows = excluded.rows, bytes = excluded.bytes,
      problems_alone_since = excluded.problems_alone_since, counts_alone_since = excluded.counts_alone_since
      """)
    return reached
  }

  /// Adds to the day that an app's report arrived on the bytes of what was read of it, and takes those of a body that is not
  /// kept off the project's day alone: its service sent them. The next batch finds a bound that this passes: it reaches it.
  public func addToDay(read: Int, bodyDropped: Int, of report: WaitingReport) throws {
    let day = report.receivedAt.day
    try db.execute(
      """
      UPDATE project_days SET bytes = bytes + \(read - bodyDropped) WHERE project_id = \(report.projectID.rawValue) AND day = \(day)
      """)
    try db.execute(
      """
      UPDATE service_days SET bytes = bytes + \(read) WHERE service_id = \(report.serviceID.rawValue)
      AND day = \(day) AND origin_service_id = \(report.serviceID.rawValue)
      """)
  }
}
