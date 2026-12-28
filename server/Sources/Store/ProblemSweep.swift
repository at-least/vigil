import Domain
import OneSQLite

extension WriteTx {
  /// Deletes, of the next `rows` problems of the apps by their ids, those that nobody marked and of which nothing was met since the
  /// runs that are kept, with their logs: whoever has a copy of an app makes up any number. Answers the last that it is through with, or nil where there is no
  /// next one. Every other problem is kept for good, one that somebody marked among them.
  func sweepProblems(_ keeping: Keeping, after passed: ProblemID, rows: Int) throws -> (
    swept: Swept, through: ProblemID
  )? {
    let page = try db.rows(problemsOfApps(after: passed, limit: rows)).map(StoredProblem.init(row:))
    guard let last = page.last else { return nil }
    let going = try page.filter {
      try !read.isMarkedByHand($0.id) && !read.isMet($0, since: keeping.runsBefore)
    }
    var swept = Swept()
    if !going.isEmpty {
      let ids = idsListed(try storedJSON(going.map(\.id.rawValue)))
      let logged = try db.execute(
        ReferringTable(name: "problem_log", column: "problem_id").deletion(of: ids, limit: rows))
      // the same page again, whose problems may have more
      guard logged < rows else { return (swept, passed) }
      swept.problems = try db.execute("DELETE FROM problems WHERE id IN (\(sql: ids))")
    }
    return (swept, last.id)
  }
}

func problemsOfApps(after passed: ProblemID, limit: Int) -> SQL {
  """
  SELECT \(sql: problemColumns) FROM problems WHERE id > \(passed.rawValue)
  AND service_id IN (SELECT id FROM services WHERE kind = \(ServiceKind.app.rawValue)) ORDER BY id LIMIT \(limit)
  """
}

extension ReadTx {
  /// Whether somebody ever wrote to the problem's log: vigil's own changes have no `who`.
  fileprivate func isMarkedByHand(_ problem: ProblemID) throws -> Bool {
    try db.row(
      "SELECT 1 FROM problem_log WHERE problem_id = \(problem.rawValue) AND who IS NOT NULL LIMIT 1"
    ) != nil
  }

  /// Whether an event of the problem's group, or a run that ended as it is of, was counted since `time`, the start of a day. One whose
  /// group or name is gone is met no more.
  fileprivate func isMet(_ problem: StoredProblem, since time: Timestamp) throws -> Bool {
    switch problem.cause {
    case .group(let group):
      return try db.row(
        "SELECT 1 FROM groups WHERE id = \(group.rawValue) AND seen_day >= \(time.day)") != nil
    case .end(let name, let outcome, let word):
      return try hasRuns(
        of: name, " AND outcome = \(outcome.rawValue) AND word = \(word.rawValue)",
        in: problem.service, since: time)
    case .slow(let name), .silentFlow(let name), .notFollowed(let name, _):
      return try hasRuns(of: name, "", in: problem.service, since: time)
    case .restarted, .silent:
      // a server's alone
      return true
    }
  }

  /// Release by release, as the key of the counts has the release before the hour.
  private func hasRuns(
    of name: RunNameID, _ ends: SQL, in service: ServiceID, since time: Timestamp
  ) throws -> Bool {
    let releases = try storedJSON(
      liveReleases(of: service, namedSince: time.day).map(\.id.rawValue))
    return try db.row(
      """
      SELECT 1 FROM run_ends CROSS JOIN json_each(\(releases)) AS made
      CROSS JOIN run_hours ON end_id = run_ends.id AND release_id = made.value AND hour >= \(time.hour)
      WHERE name_id = \(name.rawValue)\(sql: ends) LIMIT 1
      """) != nil
  }
}
