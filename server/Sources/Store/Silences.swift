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

  /// How long of the time a process of the service lived and vigil heard it, in microseconds: one of a release that holds the fix of
  /// `problem`, where one is named, else any. Any number of processes may have lived in it, and none is held.
  func timeHeard(
    of service: StoredService, from: Timestamp, to: Timestamp,
    holdingTheFixOf problem: ProblemID? = nil
  ) throws -> Int64 {
    var time = TimeHeard(
      Heard(but: try absences(since: from.adding(-longestBackoff), of: service.project)))
    let isAsked: SQL =
      problem.map {
        "release_id IN (SELECT release_id FROM problem_fix_releases WHERE problem_id = \($0.rawValue))"
      } ?? "TRUE"
    try db.forEachRow(
      """
      SELECT started_at, \(sql: livedUntil) AS ended_at FROM instances INDEXED BY instances_by_life
      WHERE service_id = \(service.id.rawValue) AND \(sql: livedUntil) > \(from.rawValue)
      AND started_at < \(to.rawValue) AND counts AND \(sql: isAsked) ORDER BY \(sql: livedUntil) DESC
      """
    ) { row in
      time.add(from: max(from, try row.raw("started_at")), to: min(to, try row.raw("ended_at")))
    }
    return time.length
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
      WHERE service_id = \(service.rawValue) AND \(sql: livedUntil) > \(time.rawValue) AND counts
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
}

/// A flow whose rule says how long it may be without an `ok`, as it was read: that it is silent is told only where it is still so.
public struct SilentFlow: Equatable, Sendable {
  var name: RunNameID
  var title: String
  var longestSeconds: Int64
  var lastOK: Timestamp?
  /// From when on its silence counts: its last `ok`, the rule, or the fix of its problem.
  var since: Timestamp
}

extension ReadTx {
  /// The flows of a service whose rule says how long they may be without an `ok`.
  public func flowsWithALongestSilence(of service: ServiceID) throws -> [RunNameID] {
    let ids: [Int64] = try db.values(
      """
      SELECT id FROM run_names WHERE service_id = \(service.rawValue) AND silent_from IS NOT NULL AND counts ORDER BY id
      """)
    return ids.map { RunNameID(rawValue: $0) }
  }

  /// The hour's look at one of them: nil where it is not silent for as long as its rule says, or was told of. The time counts alone in
  /// which a process of the service lived and vigil heard it: a server that is down, or vigil that was, is told once, and not by each flow.
  public func silence(of flow: RunNameID, of service: StoredService, at now: Timestamp) throws
    -> SilentFlow?
  {
    guard let flow = try flowToTell(flow, of: service),
      try timeHeard(of: service, from: flow.since, to: now)
        >= Timestamp(rawValue: 0).adding(seconds: flow.longestSeconds).rawValue
    else { return nil }
    return flow
  }

  /// The flow, where its rule says how long it may be silent and the silence that it may be in now was not told of.
  fileprivate func flowToTell(_ name: RunNameID, of service: StoredService) throws -> SilentFlow? {
    guard
      let row = try db.row(
        """
        SELECT name, rule, last_ok_at, silent_from FROM run_names WHERE id = \(name.rawValue)
        AND silent_from IS NOT NULL AND counts
        """)
    else { return nil }
    let rule: FlowRule? = try row.jsonIfAny("rule")
    guard let longest = rule?.longestSilenceSeconds else { return nil }
    let lastOK: Timestamp? = try row.rawIfAny("last_ok_at")
    let from: Timestamp = try row.raw("silent_from")
    let held = try problem(of: .silentFlow(name), in: service.project)
    let fixLiveAt = try held.flatMap { try firstRelease(holdingTheFixOf: $0.id)?.liveAt }
    let since = [lastOK, from, fixLiveAt].compactMap(\.self).max() ?? from
    // each silence is found once, but one that goes on though its fix is live is so again, whenever it was found
    if let held, held.state == .open || held.state == .dismissed, held.foundAt >= since {
      return nil
    }
    return SilentFlow(
      name: name, title: try row["name"], longestSeconds: longest, lastOK: lastOK, since: since)
  }
}

extension WriteTx {
  /// Tells of a flow that was read to be silent, where it is so still: not where an `ok` came since, or somebody marked its problem.
  public func tell(of silent: SilentFlow, of service: StoredService, at now: Timestamp) throws
    -> ProblemNews?
  {
    guard try read.flowToTell(silent.name, of: service) == silent,
      let newest = try read.liveReleases(of: service.id, namedSince: 0).last
    else { return nil }
    return try found(
      .silentFlow(silent.name), by: .silent, title: SentText(silent.title), of: service,
      in: newest.id, at: now
    ) {
      .silentFlow(
        ProblemFacts.SilentFlow(lastOK: silent.lastOK, longestSeconds: silent.longestSeconds))
    }
  }
}

/// A run that another flow was to follow, as it was read.
public struct AwaitedRun: Equatable, Sendable {
  var id: Int64
  var name: RunNameID
  var title: String
  var service: ServiceID
  var release: ReleaseID
  /// The flow that was to follow it with an `ok`, of the same subject.
  var flow: String
  var subject: String
  var at: Timestamp
  var withinSeconds: Int64

  init(row: SQLiteRow) throws {
    id = try row["id"]
    name = try row.raw("name_id")
    title = try row["name"]
    service = try row.raw("service_id")
    release = try row.raw("release_id")
    flow = try row["flow"]
    subject = try row["subject"]
    at = try row.raw("at")
    withinSeconds = try row["within_seconds"]
  }
}

/// What a look judged of an awaited run.
public enum AwaitedRunIs: Equatable, Sendable {
  /// It was followed, or nothing says any more whether it was.
  case throughWith
  /// The server did not live, or was not heard, for all of the time that the other flow has: it is asked again then.
  case toAskAgain(at: Timestamp)
  case notFollowed
}

private let everyAwaitedRun: SQL = """
  SELECT awaited.id, awaited.name_id, awaited.release_id, awaited.flow, awaited.subject, awaited.at,
  awaited.within_seconds, run_names.name, run_names.service_id FROM awaited
  CROSS JOIN run_names ON run_names.id = awaited.name_id
  """

extension ReadTx {
  /// A page of the runs that another flow was to follow by now, none once none is due.
  public func awaitedRuns(dueAt now: Timestamp, limit: Int) throws -> [AwaitedRun] {
    try db.rows(
      """
      \(sql: everyAwaitedRun) WHERE awaited.due_at <= \(now.rawValue) ORDER BY awaited.due_at LIMIT \(limit)
      """
    ).map(AwaitedRun.init(row:))
  }

  /// The hour's look at one of them.
  public func judge(_ run: AwaitedRun, at now: Timestamp) throws -> AwaitedRunIs {
    let service = try service(run.service)
    let follower = try follower(of: run)
    // past the kept days no run says any more what followed, as of a service that never came back
    if try isFollowed(run, by: follower) || run.at < Keeping(at: now).runsBefore
      || !saysWhatDidNotFollow(of: service, from: run.at, to: now, hasFollower: follower != nil)
    {
      return .throughWith
    }
    let missing =
      Timestamp(rawValue: 0).adding(seconds: run.withinSeconds).rawValue
      - (try timeHeard(of: service, from: run.at, to: now))
    return missing <= 0
      ? .notFollowed : .toAskAgain(at: now.adding(missing).adding(waitForAFollower))
  }

  /// The flow that was to follow the run, nil where the service has none of that name.
  fileprivate func follower(of run: AwaitedRun) throws -> RunNameID? {
    try db.row(
      "SELECT id FROM run_names WHERE service_id = \(run.service.rawValue) AND name = \(run.flow) AND counts"
    )?.raw("id")
  }

  fileprivate func isFollowed(_ run: AwaitedRun, by follower: RunNameID?) throws -> Bool {
    guard let follower else { return false }
    return try db.row(
      """
      SELECT 1 FROM runs WHERE subject = \(run.subject) AND at >= \(run.at.rawValue) AND counts AND end_id IN
      (SELECT id FROM run_ends WHERE name_id = \(follower.rawValue) AND outcome = \(RunOutcome.ok.rawValue)) LIMIT 1
      """) != nil
  }

  fileprivate func isStillAwaited(_ run: AwaitedRun) throws -> Bool {
    try db.row("\(sql: everyAwaitedRun) WHERE awaited.id = \(run.id)").map(AwaitedRun.init(row:))
      == run
  }
}

extension WriteTx {
  /// Writes what a look judged of an awaited run, and tells of one that was not followed, where the other flow did not come since it was
  /// read.
  public func carryOut(_ judged: AwaitedRunIs, of run: AwaitedRun, at now: Timestamp) throws
    -> ProblemNews?
  {
    guard try read.isStillAwaited(run) else { return nil }
    if case .toAskAgain(let then) = judged {
      try db.execute("UPDATE awaited SET due_at = \(then.rawValue) WHERE id = \(run.id)")
      return nil
    }
    try db.execute("DELETE FROM awaited WHERE id = \(run.id)")
    guard judged == .notFollowed, try !read.isFollowed(run, by: read.follower(of: run)) else {
      return nil
    }
    return try found(
      .notFollowed(run.name, by: SentText(run.flow)), by: .silent, title: SentText(run.title),
      of: read.service(run.service), in: run.release, at: now
    ) {
      .notFollowed(
        ProblemFacts.NotFollowed(
          subject: SentText(run.subject), at: run.at, withinSeconds: run.withinSeconds))
    }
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
