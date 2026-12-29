public import Domain
import Foundation
import OneSQLite

/// What the looks have done, as their one row holds it.
public struct Looks: Equatable, Sendable {
  public var minuteAt: Timestamp
  /// The id of the last run that the minute's look is through with.
  public var runsThrough: Int64
  /// Up to which it goes next, and since when that one is known.
  public var runsNext: Int64
  public var runsNextAt: Timestamp
  public var hourAt: Timestamp?
}

/// How many ids of runs a page of the minute's look passes, which is one transaction: a run asks of its trace and of its caller, so a
/// page of the dearest ones holds the writer for as long as a batch of some thousand runs.
public let runsAPage = 250

/// What a page of the minute's look came to.
public struct RunsLookedAt: Equatable, Sendable {
  /// The flows' runs among them.
  public var flows = 0
  public var problems: [ProblemNews] = []
  public var isLast = true
}

extension ReadTx {
  public func looks() throws -> Looks? {
    try db.row(
      "SELECT minute_at, runs_through, runs_next, runs_next_at, hour_at FROM looks WHERE id = 1"
    ).map {
      Looks(
        minuteAt: try $0.raw("minute_at"), runsThrough: try $0["runs_through"],
        runsNext: try $0["runs_next"], runsNextAt: try $0.raw("runs_next_at"),
        hourAt: try $0.rawIfAny("hour_at"))
    }
  }

  /// What vigil heard of the servers of the project from `from` to `to`: all but its absences then, its own and those of every one. They
  /// are read one by one in the order in which they ended, and those that touch are held as one.
  func heard(of project: ProjectID, from: Timestamp, to: Timestamp) throws -> Heard {
    var heard = Heard()
    // a process may still have waited after one that ended before
    let ended = from.adding(-longestBackoff).rawValue
    try db.forEachRow(
      """
      SELECT from_at, to_at FROM absences WHERE project_id IS NULL AND to_at > \(ended) AND from_at < \(to.rawValue)
      UNION ALL
      SELECT from_at, to_at FROM absences WHERE project_id = \(project.rawValue) AND to_at > \(ended) AND from_at < \(to.rawValue)
      ORDER BY to_at
      """
    ) { row in
      heard.leaveOut(Absence(from: try row.raw("from_at"), to: try row.raw("to_at")))
    }
    return heard
  }

  fileprivate func newestRun() throws -> Int64 {
    try db.value("SELECT COALESCE(MAX(id), 0) FROM runs") ?? 0
  }
}

extension WriteTx {
  /// Begins a minute's look at `now`: writes down when vigil could not hear a server since the last one, which is all the time since then
  /// at a start or where that is too long ago, and `refused`, when its door refused one. Answers those that are new.
  public func beginMinute(at now: Timestamp, isTheFirst: Bool, refused: [ServersNotHeard]) throws
    -> [ServersNotHeard]
  {
    guard let looks = try read.looks() else {
      try db.execute(
        """
        INSERT INTO looks (id, minute_at, runs_through, runs_next, runs_next_at)
        VALUES (1, \(now.rawValue), 0, \(try read.newestRun()), \(now.rawValue))
        """)
      return []
    }
    var absences: [ServersNotHeard] = []
    for one in refused {
      guard let slug = one.project else {
        try insert(one.time, of: nil)
        absences.append(one)
        continue
      }
      // of a project that was deleted since, no server is asked of
      guard let project = try read.project(slug: slug) else { continue }
      try insert(one.time, of: project.id)
      absences.append(one)
    }
    if looks.minuteAt < now, isTheFirst || looks.minuteAt.adding(awayAfter) < now {
      let away = Absence(from: looks.minuteAt, to: now)
      try insert(away, of: nil)
      absences.append(ServersNotHeard(project: nil, time: away))
    }
    try db.execute("UPDATE looks SET minute_at = \(now.rawValue) WHERE id = 1")
    return absences
  }

  /// `project` is nil for every one.
  private func insert(_ absence: Absence, of project: ProjectID?) throws {
    try db.execute(
      """
      INSERT INTO absences (project_id, from_at, to_at)
      VALUES (\(project?.rawValue), \(absence.from.rawValue), \(absence.to.rawValue))
      """)
  }

  /// Says that the hour's look of `now` was made to its end.
  public func endHour(at now: Timestamp) throws {
    try db.execute("UPDATE looks SET hour_at = \(now.rawValue) WHERE id = 1")
  }

  /// Looks at the next page of the runs that came at the least `waitForAnError` ago, each once: what one opens, and that it was
  /// looked at, are one transaction.
  public func lookAtRuns(at now: Timestamp, ids: Int = runsAPage) throws -> RunsLookedAt {
    guard let looks = try read.looks() else { return RunsLookedAt() }
    guard looks.runsThrough < looks.runsNext, looks.runsNextAt.adding(waitForAnError) <= now else {
      // the next ones are known from now on
      if looks.runsThrough >= looks.runsNext {
        let next = try read.newestRun()
        if next > looks.runsNext {
          try db.execute(
            "UPDATE looks SET runs_next = \(next), runs_next_at = \(now.rawValue) WHERE id = 1")
        }
      }
      return RunsLookedAt()
    }
    let through = min(looks.runsNext, looks.runsThrough + Int64(ids))
    var answer = RunsLookedAt()
    // lookup: the services of the page, a few, found by their ids
    var services: [ServiceID: StoredService] = [:]
    var page = ReadOnceAPage()
    for run in try read.flowRuns(after: looks.runsThrough, through: through) {
      answer.flows += 1
      let service = try services[run.service] ?? read.service(run.service)
      services[run.service] = service
      answer.problems += try look(at: run, of: service, page: &page, now: now)
    }
    answer.isLast = through >= looks.runsNext
    let next = answer.isLast ? try read.newestRun() : looks.runsNext
    try db.execute(
      """
      UPDATE looks SET runs_through = \(through), runs_next = \(next),
      runs_next_at = \(answer.isLast ? now.rawValue : looks.runsNextAt.rawValue) WHERE id = 1
      """)
    return answer
  }

  private func look(
    at run: FlowRun, of service: StoredService, page: inout ReadOnceAPage, now: Timestamp
  ) throws -> [ProblemNews] {
    switch run.outcome {
    case .ok:
      try expect(whatFollows: run)
      return []
    case .refused, .failed:
      let news = try [
        failed(run, of: service, page: &page, now: now), repeated(run, of: service, now: now),
      ]
      return news.compactMap(\.self)
    }
  }

  /// A flow that failed, but where what failed it has a problem: an error of its trace, or a flow that ran inside it.
  private func failed(
    _ run: FlowRun, of service: StoredService, page: inout ReadOnceAPage, now: Timestamp
  ) throws -> ProblemNews? {
    let isAFault = run.rule?.faults.contains(run.word) ?? false
    guard run.outcome == .failed ? run.word != cancelledWord : isAFault else { return nil }
    let trace = lowercaseHex(run.trace)
    let asked = SendersTrace(
      project: service.project, trace: run.trace, sender: service.kind)
    let looked =
      try page.traces[asked]
      ?? LookedAtTrace(
        hasAnErrorWithAProblem: read.hasAnErrorWithAProblem(
          trace: trace, in: service.project, of: service.kind.toldBy),
        runs: read.runs(ofTrace: trace, in: service.project, of: service.kind.toldBy))
    page.traces[asked] = looked
    guard !looked.hasAnErrorWithAProblem,
      !ranInside(run.span, among: looked.runs).contains(where: \.hasFailed)
    else { return nil }
    return try found(
      run.cause, by: .failed, title: SentText(run.name), of: service, in: run.release, at: now
    ) {
      let (releases, counted) =
        try page.countedLately[service.id] ?? read.countedLately(of: service, at: now)
      page.countedLately[service.id] = (releases, counted)
      let runs = try page.runs[run.nameID] ?? read.runs(of: run.nameID, in: counted)
      page.runs[run.nameID] = runs
      let shares = sharesOfAnEnd(run.outcome, word: run.word, among: runs, in: counted)
      func among(_ isAmong: (ReleaseID) -> Bool) -> Share {
        shares.filter { isAmong($0.release) }.reduce(Share(0, of: 0)) { $0 + $1.share }
      }
      let earlier = releases.map(\.id).filter { $0.rawValue < run.release.rawValue }
      return .failed(
        ProblemFacts.FirstMet(
          share: among { $0 == run.release }, before: among(earlier.contains), trace: trace))
    }
  }

  /// The refusal by which one caller has had, in production, as many as the flow's rule bears.
  private func repeated(_ run: FlowRun, of service: StoredService, now: Timestamp) throws
    -> ProblemNews?
  {
    // the runs of `otherRuns` were refused with any number of words
    guard run.outcome == .refused, run.word != otherRuns, let caller = run.caller,
      let rule = run.rule
    else { return nil }
    // by the time, the nearest of either side: with as many as the rule bears on one, no farther one says more
    let nearest = try [
      ("BETWEEN \(run.at.adding(-repeatedWithin).rawValue) AND \(run.at.rawValue)", "DESC"),
      ("BETWEEN \(run.at.rawValue + 1) AND \(run.at.adding(repeatedWithin).rawValue)", "ASC"),
    ].flatMap { (times: SQL, order: SQL) -> [Int64] in
      try db.values(
        """
        SELECT made.at FROM (SELECT id, at FROM runs WHERE caller = \(caller) AND counts AND end_id IN (SELECT id FROM run_ends
        WHERE name_id = \(run.nameID.rawValue) AND outcome = \(run.outcome.rawValue) AND word = \(run.word))
        AND at \(sql: times) ORDER BY at \(sql: order) LIMIT \(maxRefusalsLookedAt)) AS made
        WHERE made.id < \(run.id) LIMIT \(rule.repeatedAfter)
        """)
    }
    guard
      let (times, from, to) = reachesACount(
        rule.repeatedAfter, within: repeatedWithin, last: run.at,
        others: nearest.map { Timestamp(rawValue: $0) })
    else { return nil }
    return try found(
      run.cause, by: .repeated, title: SentText(run.name), of: service, in: run.release, at: now
    ) {
      .repeated(
        ProblemFacts.Repetition(caller: SentText(caller), times: times, from: from, to: to))
    }
  }

  /// Keeps an `ok` that another flow is to follow, by the rule of its flow, until that is due. One with no subject is nobody's: no run
  /// says that it follows it.
  private func expect(whatFollows run: FlowRun) throws {
    guard let subject = run.subject else { return }
    for rule in run.rule?.followedBy ?? [] where (rule.word ?? run.word) == run.word {
      try db.execute(
        """
        INSERT INTO awaited (name_id, release_id, flow, subject, at, within_seconds, due_at)
        VALUES (\(run.nameID.rawValue), \(run.release.rawValue), \(rule.flow), \(subject), \(run.at.rawValue),
        \(rule.withinSeconds), \(run.at.adding(seconds: rule.withinSeconds).adding(waitForAFollower).rawValue))
        """)
    }
  }
}

/// A trace as a flow of a project's app, or of its server, asks of it: one trace may run through several projects.
private struct SendersTrace: Hashable {
  var project: ProjectID
  var trace: Data
  var sender: ServiceKind
}

/// What is read once for all the runs of a page, each of which may open a problem.
private struct ReadOnceAPage {
  // lookup: as one trace may be of all its runs, found by the trace and by who asks
  var traces: [SendersTrace: LookedAtTrace] = [:]
  // lookup: a service's releases and hours, found by the service
  var countedLately: [ServiceID: (releases: [LiveRelease], in: CountedIn)] = [:]
  // lookup: how a name's runs ended in these, found by the name: no more rows than the days of a rise make of counts
  var runs: [RunNameID: [RunsOfAnEnd]] = [:]
}

/// What the rule of a failed flow asks of its trace.
private struct LookedAtTrace {
  var hasAnErrorWithAProblem: Bool
  var runs: [RunOfATrace]
}

/// The most refusals of a caller, on either side of one, that a rule looks at: far more than it bears. A guess, measured on no app.
private let maxRefusalsLookedAt = 1_000

extension Timestamp {
  public func adding(seconds: Int64) -> Timestamp {
    let (span, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000)
    return adding(overflow ? .max : span)
  }
}

/// A run of a flow, as the minute's look takes it.
private struct FlowRun {
  var id: Int64
  var service: ServiceID
  var nameID: RunNameID
  var name: String
  var rule: FlowRule?
  var outcome: RunOutcome
  var word: String
  var release: ReleaseID
  var at: Timestamp
  var caller: String?
  var subject: String?
  var trace: Data
  var span: Data

  var cause: Cause { .end(nameID, outcome, word: SentText(word)) }
}

extension ReadTx {
  /// The runs of production's flows with an id past `passed`, up to `last`.
  fileprivate func flowRuns(after passed: Int64, through last: Int64) throws -> [FlowRun] {
    // lookup: a name's rule, read once a page, found by the name
    var rules: [RunNameID: FlowRule?] = [:]
    return try db.rows(
      """
      SELECT runs.id, runs.release_id, runs.at, runs.caller, runs.subject, runs.trace_id, runs.span_id,
      run_ends.outcome, run_ends.word, run_ends.name_id, run_names.name, run_names.service_id
      FROM runs CROSS JOIN run_ends ON run_ends.id = runs.end_id CROSS JOIN run_names ON run_names.id = run_ends.name_id
      WHERE runs.id > \(passed) AND runs.id <= \(last) AND runs.counts AND run_names.kind = \(RunKind.flow.rawValue)
      ORDER BY runs.id
      """
    ).map { row in
      let name: RunNameID = try row.raw("name_id")
      let rule = try rules[name] ?? self.rule(of: name)
      rules[name] = rule
      return FlowRun(
        id: try row["id"], service: try row.raw("service_id"), nameID: name, name: try row["name"],
        rule: rule, outcome: try row.raw("outcome"), word: try row["word"],
        release: try row.raw("release_id"), at: try row.raw("at"), caller: try row["caller"],
        subject: try row["subject"], trace: try row["trace_id"], span: try row["span_id"])
    }
  }

  func rule(of name: RunNameID) throws -> FlowRule? {
    try db.row("SELECT rule FROM run_names WHERE id = \(name.rawValue)")?.jsonIfAny("rule")
  }

  /// What a cause's share is by release: a group's events of the launches or requests, an end's runs of its name's, and of a slow
  /// name the runs longer than its p95 before (`longerThan`). None of a cause that is no share.
  public func shares(of cause: Cause, longerThan place: Int? = nil, in counted: CountedIn) throws
    -> [(release: ReleaseID, share: Share)]
  {
    switch cause {
    case .group(let group):
      guard
        let service: ServiceID = try db.row(
          "SELECT service_id FROM groups WHERE id = \(group.rawValue)")?.raw("service_id")
      else { return [] }
      let (events, wholes) = (
        try events(of: group, in: counted), try wholes(of: self.service(service), in: counted)
      )
      return counted.releases.map { ($0, Share(events[$0] ?? 0, of: wholes[$0] ?? 0)) }
    case .end(let name, let outcome, let word):
      return sharesOfAnEnd(
        outcome, word: word.rawValue, among: try runs(of: name, in: counted), in: counted)
    case .slow(let name):
      guard let place else { return [] }
      let durations = try durations(of: name, in: counted)
      return counted.releases.map {
        ($0, durations[$0]?.longer(than: place) ?? Share(0, of: 0))
      }
    case .restarted, .silent, .silentFlow, .notFollowed:
      return []
    }
  }
}

/// How many of a name's runs ended so, by release.
private func sharesOfAnEnd(
  _ outcome: RunOutcome, word: String, among runs: [RunsOfAnEnd], in counted: CountedIn
) -> [(release: ReleaseID, share: Share)] {
  counted.releases.map { release in
    let ofIt = runs.filter { $0.release == release }
    let ended = ofIt.filter { $0.outcome == outcome && $0.word == word }
    return (
      release, Share(ended.reduce(0) { $0 + $1.runs }, of: ofIt.reduce(0) { $0 + $1.runs })
    )
  }
}
