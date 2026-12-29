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
    var time = TimeHeard(try heard(of: service.project, from: from, to: to))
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

/// A process that a look judged, beside the writer, to live no more.
public struct LostProcess: Equatable, Sendable {
  fileprivate var service: StoredService
  fileprivate var process: Living
  public fileprivate(set) var basis: AsItWasLost
  /// What is told of it: nothing where it may have said that it stopped while vigil did not hear.
  fileprivate var facts: ProblemFacts?
}

/// What says that a process is lost, and until when nothing was heard of its service after it.
public struct AsItWasLost: Equatable, Sendable {
  /// Its last sign, nil where it stopped, or was judged already.
  fileprivate var lastAt: Timestamp?
  /// The first start on its host that may be of the one in its place.
  fileprivate var nextStart: Timestamp?
  /// From when on a process of the service lived after its last sign (`firstLife`): that sign itself where one that lived already gave another
  /// after it, nil where none lived since. It moves where that answer does alone, so that a service that sends all the time holds no write up.
  fileprivate var nextLife: Timestamp?
}

extension LostProcess: Judged {
  public struct Subject {
    fileprivate var service: ServiceID
    fileprivate var process: Living
  }
  public var subject: Subject { Subject(service: service.id, process: process) }

  public static func basis(of asked: Subject, readBy tx: ReadTx) throws -> AsItWasLost {
    let (service, process) = (asked.service.rawValue, asked.process)
    let living = try tx.db.row(
      """
      SELECT last_at FROM instances WHERE service_id = \(service) AND instance = \(process.instance) AND \(sql: isLiving)
      """)
    return AsItWasLost(
      lastAt: try living?.raw("last_at"),
      nextStart: try tx.nextStart(after: process, of: asked.service),
      nextLife: try tx.firstLife(of: asked.service, after: process.lastAt))
  }

  /// Writes that a process lives no more, and tells of it. The silence of the service from its last sign on is written down beside it,
  /// which goes on until the first other one started after it, or a batch comes (`sawInstance`). Where one that lived already gave a
  /// sign after it there is none: that one served on.
  public func write(by writer: inout WriterOfWhatStands) throws -> [ProblemNews] {
    let tx = writer.tx
    try tx.db.execute(
      """
      UPDATE instances SET is_judged = 1 WHERE service_id = \(service.id.rawValue) AND instance = \(process.instance)
      """)
    guard let facts else { return [] }
    if basis.nextLife != process.lastAt {
      try tx.db.execute(
        """
        INSERT INTO silences (service_id, from_at, to_at)
        VALUES (\(service.id.rawValue), \(process.lastAt.rawValue), \(basis.nextLife?.rawValue))
        """)
    }
    let host = SentText(process.host)
    return try [
      tx.found(
        facts.rule == .restarted
          ? .restarted(service.id, host: host) : .silent(service.id, host: host),
        by: facts.rule, title: host, of: service, in: process.release, at: writer.now
      ) { facts }
    ].compactMap(\.self)
  }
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
    let heard = try heard(of: service.project, from: earliest.adding(-startsBefore), to: now)
    var lost: [LostProcess] = []
    for process in page where heard.length(from: process.lastAt, to: now) >= silence {
      let basis = try LostProcess.basis(
        of: LostProcess.Subject(service: service.id, process: process), readBy: self)
      let start = basis.nextStart.flatMap {
        heard.length(from: process.lastAt, to: $0) <= silentAfter ? $0 : nil
      }
      guard let facts = judge(process, start, heard) else { continue }
      lost.append(LostProcess(service: service, process: process, basis: basis, facts: facts))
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
  ///
  /// The one of them that was gone first says it alone where it lived already, as one mostly did beside others that lived on, and where there is none.
  /// Else it is the first start of all that lived after it, which is read of those of each length apart: one that lived for less than so long and
  /// after `time` started no earlier than so long before it, so what comes before that is not read, nor what comes after the first. Those alone are
  /// passed over that started in that time and were gone by `time`.
  func firstLife(of service: ServiceID, after time: Timestamp) throws -> Timestamp? {
    let goneFirst: Timestamp? = try db.row(
      """
      SELECT started_at FROM instances INDEXED BY instances_by_life WHERE service_id = \(service.rawValue)
      AND \(sql: livedUntil) > \(time.rawValue) AND counts ORDER BY \(sql: livedUntil) LIMIT 1
      """)?.raw("started_at")
    guard let goneFirst else { return nil }
    if goneFirst <= time { return time }
    var longest: Int64 = 1
    let startedAfter = (1...mostDigitsOfALife).map { _ in
      let (tenTimes, isPastAll) = longest.multipliedReportingOverflow(by: 10)
      longest = isPastAll ? .max : tenTimes
      let (start, isBeforeAll) = time.rawValue.subtractingReportingOverflow(longest)
      return isBeforeAll ? .min : start
    }
    return try db.row(
      """
      SELECT MIN(first_start) AS started_at FROM (SELECT (SELECT started_at FROM instances INDEXED BY instances_by_length
      WHERE service_id = \(service.rawValue) AND \(sql: digitsOfALife) = lengths.key + 1 AND started_at > lengths.value
      AND \(sql: livedUntil) > \(time.rawValue) AND counts ORDER BY started_at LIMIT 1) AS first_start
      FROM json_each(\(try storedJSON(startedAfter))) AS lengths)
      """)?.rawIfAny("started_at").map { max($0, time) }
  }
}

/// The digits of the greatest number that the database holds, and one for the sign: a clock that was set back has a process stop before it
/// started.
private let mostDigitsOfALife = 20

/// A flow that was read to be silent for longer than its rule says.
public struct SilentFlow: Equatable, Sendable {
  fileprivate var service: StoredService
  fileprivate var flow: BoundFlow
  /// The newest live one that its problem is asked of, which it is told of.
  fileprivate var release: ReleaseID
}

/// A flow whose rule says how long it may be without an `ok`.
public struct BoundFlow: Equatable, Sendable {
  fileprivate var name: RunNameID
  fileprivate var title: String
  fileprivate var longestSeconds: Int64
  fileprivate var lastOK: Timestamp?
  /// From when on its rule bounds a silence.
  fileprivate var boundFrom: Timestamp
  /// The problem that its silence has.
  fileprivate var problem: StoredProblem?
}

extension SilentFlow: Judged {
  public var subject: (flow: RunNameID, service: StoredService) { (flow.name, service) }
  public var basis: BoundFlow? { flow }

  /// The flow as it is now, nil where no rule says how long it may be silent.
  public static func basis(of asked: (flow: RunNameID, service: StoredService), readBy tx: ReadTx)
    throws -> BoundFlow?
  {
    guard
      let row = try tx.db.row(
        """
        SELECT name, rule, last_ok_at, silent_from FROM run_names WHERE id = \(asked.flow.rawValue)
        AND silent_from IS NOT NULL AND counts
        """)
    else { return nil }
    let rule: FlowRule? = try row.jsonIfAny("rule")
    guard let longest = rule?.longestSilenceSeconds else { return nil }
    return BoundFlow(
      name: asked.flow, title: try row["name"], longestSeconds: longest,
      lastOK: try row.rawIfAny("last_ok_at"), boundFrom: try row.raw("silent_from"),
      problem: try tx.problem(of: .silentFlow(asked.flow), in: asked.service.project))
  }

  public func write(by writer: inout WriterOfWhatStands) throws -> [ProblemNews] {
    try [
      writer.tx.found(
        .silentFlow(flow.name), by: .silent, title: SentText(flow.title), of: service,
        in: release, at: writer.now
      ) {
        .silentFlow(
          ProblemFacts.SilentFlow(lastOK: flow.lastOK, longestSeconds: flow.longestSeconds))
      }
    ].compactMap(\.self)
  }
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
  /// which a process of the service lived and vigil heard it: a server that is down, or vigil that was, is told once, and not by each flow. Of one
  /// whose problem is marked fixed it is the time of the releases that hold the fix, and nothing is silent before one of them is live.
  public func silence(of flow: RunNameID, of service: StoredService, at now: Timestamp) throws
    -> SilentFlow?
  {
    guard let flow = try SilentFlow.basis(of: (flow, service), readBy: self),
      let newest = try releasesAsked(
        of: flow.problem, among: liveReleases(of: service.id, namedSince: 0).map(\.id)
      ).last
    else { return nil }
    var marked: ProblemID?
    if case .fixed = flow.problem?.mark { marked = flow.problem?.id }
    let fixLiveAt = try marked.flatMap { try firstRelease(holdingTheFixOf: $0)?.liveAt }
    let since = [flow.lastOK, flow.boundFrom, fixLiveAt].compactMap(\.self).max() ?? flow.boundFrom
    // each silence is found once, but one that goes on though its fix is live is so again, whenever it was found
    if let held = flow.problem, held.state == .open || held.state == .dismissed,
      held.foundAt >= since
    {
      return nil
    }
    guard
      try timeHeard(of: service, from: since, to: now, holdingTheFixOf: marked)
        >= Timestamp(rawValue: 0).adding(seconds: flow.longestSeconds).rawValue
    else { return nil }
    return SilentFlow(service: service, flow: flow, release: newest)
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
  var dueAt: Timestamp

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
    dueAt = try row.raw("due_at")
  }
}

/// An awaited run as a look judged it.
public struct JudgedRun: Equatable, Sendable {
  var run: AwaitedRun
  /// Until when it was asked what followed.
  var until: Timestamp
  public fileprivate(set) var basis: AsItWasAwaited
  public fileprivate(set) var cameTo: AwaitedRunIs
}

/// What says that a run is awaited still, and that nothing followed it. Its problem is none of it: a page may hold more runs of the one
/// cause, and each is counted.
public struct AsItWasAwaited: Equatable, Sendable {
  /// Nil once a look is through with it.
  fileprivate var row: AwaitedRun?
  fileprivate var isFollowed: Bool
  /// Nil where it is followed, as no answer rests on it then: most are, and what the day and the names say is not read for them.
  fileprivate var saysWhatDidNotFollow: Bool?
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
  awaited.within_seconds, awaited.due_at, run_names.name, run_names.service_id FROM awaited
  CROSS JOIN run_names ON run_names.id = awaited.name_id
  """

extension ReadTx {
  /// The next runs after `passed` that another flow was to follow by now, those first that were due first.
  public func awaitedRuns(dueAt now: Timestamp, after passed: AwaitedRun?, limit: Int) throws
    -> [AwaitedRun]
  {
    let afterIt: SQL =
      passed.map { " AND (awaited.due_at, awaited.id) > (\($0.dueAt.rawValue), \($0.id))" } ?? ""
    return try db.rows(
      """
      \(sql: everyAwaitedRun) WHERE awaited.due_at <= \(now.rawValue)\(sql: afterIt)
      ORDER BY awaited.due_at, awaited.id LIMIT \(limit)
      """
    ).map(AwaitedRun.init(row:))
  }

  /// The hour's look at one of them.
  public func judge(_ run: AwaitedRun, at now: Timestamp) throws -> JudgedRun {
    let basis = try JudgedRun.basis(of: (run, now), readBy: self)
    func judged(_ cameTo: AwaitedRunIs) -> JudgedRun {
      JudgedRun(run: run, until: now, basis: basis, cameTo: cameTo)
    }
    // past the kept days no run says any more what followed, as of a service that never came back
    guard !basis.isFollowed, run.at >= Keeping(at: now).runsBefore,
      basis.saysWhatDidNotFollow == true
    else { return judged(.throughWith) }
    let missing =
      Timestamp(rawValue: 0).adding(seconds: run.withinSeconds).rawValue
      - (try timeHeard(of: service(run.service), from: run.at, to: now))
    return judged(
      missing <= 0
        ? .notFollowed : .toAskAgain(at: now.adding(missing).adding(waitForAFollower)))
  }

  /// The flow that was to follow the run, nil where the service has none of that name.
  fileprivate func follower(of run: AwaitedRun) throws -> RunNameID? {
    try db.row(
      "SELECT id FROM run_names WHERE service_id = \(run.service.rawValue) AND name = \(run.flow) AND counts"
    )?.raw("id")
  }

  /// Whether the follower came to an `ok` of the run's subject since: of each such end of its name the first run at that time or later is asked for alone.
  fileprivate func isFollowed(_ run: AwaitedRun, by follower: RunNameID?) throws -> Bool {
    guard let follower else { return false }
    return try db.row(
      """
      SELECT 1 FROM runs INDEXED BY runs_by_subject WHERE subject = \(run.subject) AND end_id IN
      (SELECT id FROM run_ends WHERE name_id = \(follower.rawValue) AND outcome = \(RunOutcome.ok.rawValue))
      AND at >= \(run.at.rawValue) AND counts LIMIT 1
      """) != nil
  }
}

extension JudgedRun: Judged {
  public var subject: (run: AwaitedRun, until: Timestamp) { (run, until) }

  public static func basis(of asked: (run: AwaitedRun, until: Timestamp), readBy tx: ReadTx) throws
    -> AsItWasAwaited
  {
    let run = asked.run
    let follower = try tx.follower(of: run)
    let isFollowed = try tx.isFollowed(run, by: follower)
    return AsItWasAwaited(
      row: try tx.db.row("\(sql: everyAwaitedRun) WHERE awaited.id = \(run.id)")
        .map(AwaitedRun.init(row:)),
      isFollowed: isFollowed,
      saysWhatDidNotFollow: isFollowed
        ? nil
        : try tx.saysWhatDidNotFollow(
          of: tx.service(run.service), from: run.at, to: asked.until, hasFollower: follower != nil))
  }

  public func write(by writer: inout WriterOfWhatStands) throws -> [ProblemNews] {
    let tx = writer.tx
    if case .toAskAgain(let then) = cameTo {
      try tx.db.execute("UPDATE awaited SET due_at = \(then.rawValue) WHERE id = \(run.id)")
      return []
    }
    try tx.db.execute("DELETE FROM awaited WHERE id = \(run.id)")
    guard cameTo == .notFollowed else { return [] }
    return try [
      tx.found(
        .notFollowed(run.name, by: SentText(run.flow)), by: .silent, title: SentText(run.title),
        of: tx.read.service(run.service), in: run.release, at: writer.now
      ) {
        .notFollowed(
          ProblemFacts.NotFollowed(
            subject: SentText(run.subject), at: run.at, withinSeconds: run.withinSeconds))
      }
    ].compactMap(\.self)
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
    guard !hasFollower else { return true }
    let names: Int =
      try db.value(
        "SELECT COUNT(*) FROM run_names WHERE service_id = \(service.id.rawValue) AND counts") ?? 0
    return names < maxRunNames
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
