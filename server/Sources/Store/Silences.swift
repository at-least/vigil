public import Domain
import OneSQLite

/// A process that lives as far as is known, or that fell silent.
private struct Living: Equatable, Sendable {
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

/// A process that a look judged, beside the writer, to live no more, as it was read: that is written only where it still stands.
public struct LostProcess: Equatable, Sendable {
  fileprivate var process: Living
  /// The first start on its host that may be of the one in its place.
  fileprivate var nextStart: Timestamp?
  /// What is told of it: nothing where it may have said that it stopped while vigil did not hear.
  fileprivate var facts: ProblemFacts?
  /// Until when the service had no process that sent, nil where that goes on.
  fileprivate var noneSentUntil: Timestamp?
}

extension ReadTx {
  /// The minute's look at a page of the processes of a service: the killed ones, each told by the one that started in its place.
  /// `last` is after which the next page goes on, nil once there is none.
  public func killedProcesses(
    of service: StoredService, after passed: String?, limit: Int, at now: Timestamp
  ) throws -> (last: String?, lost: [LostProcess]) {
    try lostProcesses(of: service, unheardFor: killedAfter, after: passed, limit: limit, at: now) {
      process, start, heard in
      guard let start else { return nil }
      // one that stopped while vigil did not hear could not say so, and it did by when it would have sent again
      let couldSayThatItStopped = heard.isWhole(
        from: min(start, process.lastAt), to: process.lastAt.adding(killedAfter))
      return .some(
        couldSayThatItStopped
          ? .restarted(ProblemFacts.Restart(lastSign: process.lastAt, startedAt: start)) : nil)
    }
  }

  /// The hour's look at a page of them: those that sent nothing for `silentAfter`, and that none came after in that time.
  public func silentProcesses(
    of service: StoredService, after passed: String?, limit: Int, at now: Timestamp
  ) throws -> (last: String?, lost: [LostProcess]) {
    try lostProcesses(of: service, unheardFor: silentAfter, after: passed, limit: limit, at: now) {
      process, start, _ in
      // one that another came after is the minute's look's
      guard start == nil else { return nil }
      return .silentProcess(ProblemFacts.SilentProcess(lastSign: process.lastAt))
    }
  }

  /// Those of the page of which `judge` says what is told, or that nothing is. It is given when the process started that came in
  /// the place of the one that fell silent, nil where none did in `silentAfter`. The absences are read once for the page.
  private func lostProcesses(
    of service: StoredService, unheardFor silence: Int64, after passed: String?, limit: Int,
    at now: Timestamp, judge: (Living, Timestamp?, Heard) -> ProblemFacts??
  ) throws -> (last: String?, lost: [LostProcess]) {
    let page = try unheard(
      of: service.id, since: now.adding(-silence), after: passed, limit: limit)
    guard let earliest = page.map(\.lastAt).min() else { return (nil, []) }
    let heard = Heard(
      but: try absences(since: earliest.adding(-startsBefore - longestBackoff), of: service.project)
    )
    var lost: [LostProcess] = []
    for process in page where heard.length(from: process.lastAt, to: now) >= silence {
      let next = try nextStart(after: process, of: service.id)
      let start = next.flatMap {
        heard.length(from: process.lastAt, to: $0) <= silentAfter ? $0 : nil
      }
      guard let facts = judge(process, start, heard) else { continue }
      lost.append(
        LostProcess(
          process: process, nextStart: next, facts: facts,
          noneSentUntil: facts == nil
            ? nil : try firstLife(of: service.id, after: process.lastAt)))
    }
    return (page.count == limit ? page.last?.instance : nil, lost)
  }

  /// The first start on the host of the process that may be of the one in its place.
  fileprivate func nextStart(after process: Living, of service: ServiceID) throws -> Timestamp? {
    try start(
      of: service, on: process.host, but: process.instance,
      from: process.lastAt.adding(-startsBefore))
  }

  /// From when on a process of the service lived after `time`: `time` itself where one that lived already gave a sign after it.
  private func firstLife(of service: ServiceID, after time: Timestamp) throws -> Timestamp? {
    try db.row(
      """
      SELECT MIN(MAX(started_at, \(time.rawValue))) AS from_at FROM instances INDEXED BY instances_by_life
      WHERE service_id = \(service.rawValue) AND \(sql: livedUntil) > \(time.rawValue) AND counts
      """)?.rawIfAny("from_at")
  }

  /// Whether what was judged of the process is so still: it gave no sign since, none started that would be the one in its place,
  /// and where none sent after it none did since.
  fileprivate func stillStands(_ lost: LostProcess, of service: ServiceID) throws -> Bool {
    let process = lost.process
    let isUnheard =
      try db.row(
        """
        SELECT 1 FROM instances WHERE service_id = \(service.rawValue) AND instance = \(process.instance)
        AND \(sql: isLiving) AND last_at = \(process.lastAt.rawValue)
        """) != nil
    guard isUnheard, try nextStart(after: process, of: service) == lost.nextStart else {
      return false
    }
    guard lost.facts != nil, lost.noneSentUntil == nil else { return true }
    return try db.row(
      """
      SELECT 1 FROM instances INDEXED BY instances_by_life WHERE service_id = \(service.rawValue)
      AND \(sql: livedUntil) > \(process.lastAt.rawValue) AND counts LIMIT 1
      """) == nil
  }
}

extension WriteTx {
  /// Writes that a process lives no more, and tells of it, where that still stands: else the next look judges it again. The silence of the
  /// service from its last sign on is written down beside it, which goes on until the first other one started after it, or a batch
  /// comes (`sawInstance`). Where one that lived already gave a sign after it there is none: that one served on.
  public func carryOut(_ lost: LostProcess, of service: StoredService, at now: Timestamp) throws
    -> ProblemNews?
  {
    guard try read.stillStands(lost, of: service.id) else { return nil }
    let process = lost.process
    try db.execute(
      """
      UPDATE instances SET is_judged = 1 WHERE service_id = \(service.id.rawValue) AND instance = \(process.instance)
      """)
    guard let facts = lost.facts else { return nil }
    if lost.noneSentUntil != process.lastAt {
      try db.execute(
        """
        INSERT INTO silences (service_id, from_at, to_at)
        VALUES (\(service.id.rawValue), \(process.lastAt.rawValue), \(lost.noneSentUntil?.rawValue))
        """)
    }
    let host = SentText(process.host)
    return try found(
      facts.rule == .restarted
        ? .restarted(service.id, host: host) : .silent(service.id, host: host),
      by: facts.rule, title: host, of: service, in: process.release, at: now
    ) { facts }
  }
}

/// A flow that was read to be silent for longer than its rule says: that it is so is told only where it is still as it was.
public struct SilentFlow: Equatable, Sendable {
  fileprivate var flow: BoundFlow
  /// The newest that was live, which it is told of.
  fileprivate var release: ReleaseID
}

/// A flow whose rule says how long it may be without an `ok`.
private struct BoundFlow: Equatable, Sendable {
  var name: RunNameID
  var title: String
  var longestSeconds: Int64
  var lastOK: Timestamp?
  /// From when on its rule bounds a silence.
  var boundFrom: Timestamp
  /// The problem that its silence has.
  var problem: StoredProblem?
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
    guard let flow = try boundFlow(flow, of: service),
      let newest = try liveReleases(of: service.id, namedSince: 0).last
    else { return nil }
    let fixLiveAt = try flow.problem.flatMap { try firstRelease(holdingTheFixOf: $0.id)?.liveAt }
    let since = [flow.lastOK, flow.boundFrom, fixLiveAt].compactMap(\.self).max() ?? flow.boundFrom
    // each silence is found once, but one that goes on though its fix is live is so again, whenever it was found
    if let held = flow.problem, held.state == .open || held.state == .dismissed,
      held.foundAt >= since
    {
      return nil
    }
    guard
      try timeHeard(of: service, from: since, to: now)
        >= Timestamp(rawValue: 0).adding(seconds: flow.longestSeconds).rawValue
    else { return nil }
    return SilentFlow(flow: flow, release: newest.id)
  }

  /// The flow as it is now, nil where no rule says how long it may be silent.
  fileprivate func boundFlow(_ name: RunNameID, of service: StoredService) throws
    -> BoundFlow?
  {
    guard
      let row = try db.row(
        """
        SELECT name, rule, last_ok_at, silent_from FROM run_names WHERE id = \(name.rawValue)
        AND silent_from IS NOT NULL AND counts
        """)
    else { return nil }
    let rule: FlowRule? = try row.jsonIfAny("rule")
    guard let longest = rule?.longestSilenceSeconds else { return nil }
    return BoundFlow(
      name: name, title: try row["name"], longestSeconds: longest,
      lastOK: try row.rawIfAny("last_ok_at"), boundFrom: try row.raw("silent_from"),
      problem: try problem(of: .silentFlow(name), in: service.project))
  }
}

extension WriteTx {
  /// Tells of a flow that was read to be silent, where it is still as it was: not where an `ok` came since, or somebody marked its problem.
  public func tell(of silent: SilentFlow, of service: StoredService, at now: Timestamp) throws
    -> ProblemNews?
  {
    let flow = silent.flow
    guard try read.boundFlow(flow.name, of: service) == flow else { return nil }
    return try found(
      .silentFlow(flow.name), by: .silent, title: SentText(flow.title), of: service,
      in: silent.release, at: now
    ) {
      .silentFlow(
        ProblemFacts.SilentFlow(lastOK: flow.lastOK, longestSeconds: flow.longestSeconds))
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
