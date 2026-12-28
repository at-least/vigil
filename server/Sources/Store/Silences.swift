public import Domain
import OneSQLite

/// A process that lives as far as is known, or that fell silent.
private struct Living {
  var instance: String
  var host: String
  var release: ReleaseID
  var lastAt: Timestamp

  init(row: SQLiteRow) throws {
    instance = try row["instance"]
    host = try row["host"]
    release = try row.raw("release_id")
    lastAt = try row.raw("last_at")
  }
}

extension ReadTx {
  /// The servers' services.
  public func servers() throws -> [StoredService] {
    try db.rows(
      """
      SELECT id, project_id, name, kind, last_batch_at FROM services WHERE kind = \(ServiceKind.server.rawValue) ORDER BY id
      """
    ).map(StoredService.init(row:))
  }

  /// The next of production's processes of the service, past the instance `passed`, that never said that they stopped, sent nothing since
  /// `time`, and were not told of.
  fileprivate func unheard(
    of service: ServiceID, since time: Timestamp, after passed: String?, limit: Int
  ) throws -> [Living] {
    try db.rows(
      """
      SELECT instance, host, release_id, last_at FROM instances INDEXED BY instances_living
      WHERE service_id = \(service.rawValue) AND \(sql: isLiving) AND last_at < \(time.rawValue)
      AND instance > \(passed ?? "") ORDER BY instance LIMIT \(limit)
      """
    ).map(Living.init(row:))
  }

  /// Whether a process of the service sent nothing for so long that another one may have come in its place.
  public func hasUnheard(of service: ServiceID, at now: Timestamp) throws -> Bool {
    try !unheard(of: service, since: now.adding(-killedAfter), after: nil, limit: 1).isEmpty
  }

  /// The first start of another process on the host at `time` or later.
  fileprivate func start(
    of service: ServiceID, on host: String, but instance: String, from time: Timestamp
  )
    throws -> Timestamp?
  {
    try db.row(
      """
      SELECT started_at FROM instances INDEXED BY instances_by_start WHERE service_id = \(service.rawValue)
      AND host = \(host) AND started_at >= \(time.rawValue) AND instance <> \(instance) AND counts
      ORDER BY started_at LIMIT 1
      """)?.raw("started_at")
  }

  /// When processes of the service lived from `time` on, as far as they said it.
  public func lives(of service: ServiceID, since time: Timestamp) throws -> [Absence] {
    try db.rows(
      """
      SELECT started_at, COALESCE(MIN(stopped_at, last_at), last_at) AS ended_at FROM instances
      WHERE service_id = \(service.rawValue) AND last_at > \(time.rawValue) AND counts
      """
    ).map {
      Absence(from: max(time, try $0.raw("started_at")), to: try $0.raw("ended_at"))
    }
  }
}

extension WriteTx {
  /// The minute's look at a page of the processes of a service: one that was killed is told by the one that started in its place.
  /// `last` is after which the next page goes on, nil once there is none.
  public func lookForRestarts(
    of service: StoredService, after passed: String?, limit: Int, at now: Timestamp
  ) throws -> (last: String?, problems: [ProblemNews]) {
    var news: [ProblemNews] = []
    let page = try read.unheard(
      of: service.id, since: now.adding(-killedAfter), after: passed, limit: limit)
    for process in page {
      let heard = Heard(
        but: try read.absences(
          since: process.lastAt.adding(-startsBefore - longestBackoff), of: service.project))
      guard heard.length(from: process.lastAt, to: now) >= killedAfter,
        let start = try next(process, of: service, heard)
      else { continue }
      try judge(process, of: service)
      // one that stopped while vigil did not hear could not say so, and it did by when it would have sent again
      guard
        heard.isWhole(
          from: min(start, process.lastAt), to: process.lastAt.adding(killedAfter))
      else { continue }
      try sawNoneSend(of: service.id, from: process.lastAt)
      news += try [
        found(
          .restarted(service.id, host: SentText(process.host)), by: .restarted,
          title: SentText(process.host), of: service, in: process.release, at: now
        ) {
          .restarted(ProblemFacts.Restart(lastSign: process.lastAt, startedAt: start))
        }
      ].compactMap(\.self)
    }
    return (page.count == limit ? page.last?.instance : nil, news)
  }

  /// The hour's look at a page of them: one that sent nothing for `silentAfter`, and that none came after in that time.
  public func lookForSilentProcesses(
    of service: StoredService, after passed: String?, limit: Int, at now: Timestamp
  ) throws -> (last: String?, problems: [ProblemNews]) {
    var news: [ProblemNews] = []
    let page = try read.unheard(
      of: service.id, since: now.adding(-silentAfter), after: passed, limit: limit)
    for process in page {
      let heard = Heard(
        but: try read.absences(since: process.lastAt.adding(-longestBackoff), of: service.project))
      // one that another came after is the minute's look's
      guard heard.length(from: process.lastAt, to: now) >= silentAfter,
        try next(process, of: service, heard) == nil
      else { continue }
      try judge(process, of: service)
      try sawNoneSend(of: service.id, from: process.lastAt)
      news += try [
        found(
          .silent(service.id, host: SentText(process.host)), by: .silent,
          title: SentText(process.host), of: service, in: process.release, at: now
        ) {
          .silentProcess(ProblemFacts.SilentProcess(lastSign: process.lastAt))
        }
      ].compactMap(\.self)
    }
    return (page.count == limit ? page.last?.instance : nil, news)
  }

  /// When the process started that came in the place of one that fell silent, nil where none did in `silentAfter`.
  private func next(_ process: Living, of service: StoredService, _ heard: Heard) throws
    -> Timestamp?
  {
    guard
      let start = try read.start(
        of: service.id, on: process.host, but: process.instance,
        from: process.lastAt.adding(-startsBefore)),
      heard.length(from: process.lastAt, to: start) <= silentAfter
    else { return nil }
    return start
  }

  /// Writes down the silence of a service whose process gave its last sign at `time`, which goes on until the first other one started
  /// after it, or a batch comes (`sawInstance`). Where one that lived already gave a sign after it there is none: that one served on.
  private func sawNoneSend(of service: ServiceID, from time: Timestamp) throws {
    let end: Timestamp? = try db.row(
      """
      SELECT MIN(MAX(started_at, \(time.rawValue))) AS to_at FROM instances INDEXED BY instances_by_life
      WHERE service_id = \(service.rawValue) AND last_at > \(time.rawValue) AND counts
      """)?.rawIfAny("to_at")
    guard end != time else { return }
    try db.execute(
      """
      INSERT INTO silences (service_id, from_at, to_at) VALUES (\(service.rawValue), \(time.rawValue), \(end?.rawValue))
      """)
  }

  private func judge(_ process: Living, of service: StoredService) throws {
    try db.execute(
      """
      UPDATE instances SET is_judged = 1 WHERE service_id = \(service.id.rawValue) AND instance = \(process.instance)
      """)
  }

  /// The hour's look at the flows of a service whose rule says how long they may be without an `ok`. The time counts alone in which
  /// a process of the service lived and vigil heard it: a server that is down, or vigil that was, is told once, and not by each flow.
  public func lookForSilentFlows(of service: StoredService, at now: Timestamp) throws
    -> [ProblemNews]
  {
    guard let newest = try read.liveReleases(of: service.id, namedSince: 0).last else { return [] }
    var news: [ProblemNews] = []
    for row in try db.rows(
      """
      SELECT id, name, rule, last_ok_at, silent_from FROM run_names WHERE service_id = \(service.id.rawValue)
      AND silent_from IS NOT NULL AND counts ORDER BY id
      """)
    {
      let name: RunNameID = try row.raw("id")
      let rule: FlowRule? = try row.jsonIfAny("rule")
      guard let longest = rule?.longestSilenceSeconds else { continue }
      let lastOK: Timestamp? = try row.rawIfAny("last_ok_at")
      let from: Timestamp = try row.raw("silent_from")
      let cause = Cause.silentFlow(name)
      let held = try read.problem(of: cause, in: service.project)
      let fixLiveAt = try held.flatMap { try read.firstRelease(holdingTheFixOf: $0.id)?.liveAt }
      let since = [lastOK, from, fixLiveAt].compactMap(\.self).max() ?? from
      // each silence is found once, but one that goes on though its fix is live is so again, whenever it was found
      if let held, held.state == .open || held.state == .dismissed, held.foundAt >= since {
        continue
      }
      let lived = try read.lives(of: service.id, since: since)
      let heard = Heard(
        but: try read.absences(since: since.adding(-longestBackoff), of: service.project))
      guard Timestamp(rawValue: 0).adding(seconds: longest).rawValue <= heard.length(of: lived)
      else {
        continue
      }
      news += try [
        found(
          cause, by: .silent, title: SentText(try row["name"]), of: service, in: newest.id, at: now
        ) {
          .silentFlow(ProblemFacts.SilentFlow(lastOK: lastOK, longestSeconds: longest))
        }
      ].compactMap(\.self)
    }
    return news
  }

  /// The hour's look at a page of the runs that another flow was to follow by now. Answers how many it was through with, 0 once
  /// none is due.
  public func lookForWhatDidNotFollow(at now: Timestamp, limit: Int) throws -> (
    judged: Int, problems: [ProblemNews]
  ) {
    var news: [ProblemNews] = []
    let due = try db.rows(
      """
      SELECT awaited.id, awaited.name_id, awaited.release_id, awaited.flow, awaited.subject, awaited.at,
      awaited.within_seconds, run_names.name, run_names.service_id FROM awaited
      CROSS JOIN run_names ON run_names.id = awaited.name_id WHERE awaited.due_at <= \(now.rawValue)
      ORDER BY awaited.due_at LIMIT \(limit)
      """)
    for row in due {
      let id: Int64 = try row["id"]
      let service = try read.service(try row.raw("service_id"))
      let (flow, subject): (String, String) = (try row["flow"], try row["subject"])
      let at: Timestamp = try row.raw("at")
      let within: Int64 = try row["within_seconds"]
      func isThroughWith() throws {
        try db.execute("DELETE FROM awaited WHERE id = \(id)")
      }
      let follower = try db.row(
        "SELECT id FROM run_names WHERE service_id = \(service.id.rawValue) AND name = \(flow) AND counts"
      )
      let isFollowed = try follower.map { name in
        try db.row(
          """
          SELECT 1 FROM runs WHERE subject = \(subject) AND at >= \(at.rawValue) AND counts AND end_id IN
          (SELECT id FROM run_ends WHERE name_id = \(try name["id"] as Int64) AND outcome = \(RunOutcome.ok.rawValue)) LIMIT 1
          """) != nil
      }
      // past the kept days no run says any more what followed, as of a service that never came back
      if try isFollowed ?? false || at < Keeping(at: now).runsBefore
        || !read.saysWhatDidNotFollow(of: service, from: at, to: now, hasFollower: follower != nil)
      {
        try isThroughWith()
        continue
      }
      let heard = Heard(
        but: try read.absences(since: at.adding(-longestBackoff), of: service.project))
      let lived = heard.length(of: try read.lives(of: service.id, since: at))
      let missing = Timestamp(rawValue: 0).adding(seconds: within).rawValue - lived
      guard missing <= 0 else {
        try db.execute(
          "UPDATE awaited SET due_at = \(now.adding(missing).adding(waitForAFollower).rawValue) WHERE id = \(id)"
        )
        continue
      }
      try isThroughWith()
      news += try [
        found(
          .notFollowed(try row.raw("name_id"), by: SentText(flow)), by: .silent,
          title: SentText(try row["name"]), of: service, in: try row.raw("release_id"), at: now
        ) {
          .notFollowed(
            ProblemFacts.NotFollowed(subject: SentText(subject), at: at, withinSeconds: within))
        }
      ].compactMap(\.self)
    }
    return (due.count, news)
  }
}

extension ReadTx {
  /// Whether that no run of a flow is there says that none ran: not on a day that did not store every `ok` run, and not where the
  /// flow's name may have been one too many, so that its runs are `otherRuns`.
  fileprivate func saysWhatDidNotFollow(
    of service: StoredService, from: Timestamp, to: Timestamp, hasFollower: Bool
  ) throws -> Bool {
    let isADayFull =
      try db.row(
        """
        SELECT 1 FROM sender_days WHERE project_id = \(service.project.rawValue) AND day BETWEEN \(from.day) AND \(to.day)
        AND sender = \(service.kind.rawValue) AND (problems_alone_since IS NOT NULL OR counts_full_since IS NOT NULL) LIMIT 1
        """) != nil
    guard !isADayFull else { return false }
    let names: Int =
      try db.value(
        "SELECT COUNT(*) FROM run_names WHERE service_id = \(service.id.rawValue) AND counts") ?? 0
    return hasFollower || names < maxRunNames
  }

  /// The first of the live releases that hold the commit of the problem's fix.
  func firstRelease(holdingTheFixOf problem: ProblemID) throws -> LiveRelease? {
    try db.row(
      """
      SELECT releases.id, releases.live_at FROM problem_fix_releases CROSS JOIN releases
      ON releases.id = problem_fix_releases.release_id WHERE problem_fix_releases.problem_id = \(problem.rawValue)
      AND releases.live_at IS NOT NULL ORDER BY releases.live_at LIMIT 1
      """
    ).map { LiveRelease(id: try $0.raw("id"), liveAt: try $0.raw("live_at")) }
  }
}
