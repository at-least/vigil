public import Domain
import OneSQLite

extension StoredProblem {
  init(row: SQLiteRow) throws {
    self.init(
      id: try row.raw("id"), project: try row.raw("project_id"), cause: try row.json("cause"),
      service: try row.raw("service_id"), release: try row.rawIfAny("release_id"),
      title: SentText(try row["title"]), rules: try row.json("rules"), facts: try row.json("facts"),
      openedAt: try row.raw("opened_at"), state: try row.raw("state"),
      stateSince: try row.raw("state_since"), mark: try row.jsonIfAny("mark"),
      found: try row["found"], foundFrom: try row.raw("found_from"),
      foundAt: try row.raw("found_at"))
  }
}

let problemColumns: SQL = """
  id, project_id, cause, service_id, release_id, title, rules, facts, opened_at, state, state_since, mark, found,
  found_from, found_at
  """

extension ReadTx {
  public func problem(_ id: ProblemID) throws -> StoredProblem? {
    try db.row("SELECT \(sql: problemColumns) FROM problems WHERE id = \(id.rawValue)")
      .map(StoredProblem.init(row:))
  }

  public func problem(of cause: Cause, in project: ProjectID) throws -> StoredProblem? {
    try db.row(
      """
      SELECT \(sql: problemColumns) FROM problems WHERE project_id = \(project.rawValue)
      AND cause = \(try storedJSON(cause))
      """
    ).map(StoredProblem.init(row:))
  }

  /// The project's problems past `passed`, in the order in which they were first opened.
  public func problems(of project: ProjectID, after passed: ProblemID?, limit: Int) throws
    -> [StoredProblem]
  {
    try db.rows(
      """
      SELECT \(sql: problemColumns) FROM problems WHERE project_id = \(project.rawValue)
      AND id > \(passed?.rawValue ?? 0) ORDER BY id LIMIT \(limit)
      """
    ).map(StoredProblem.init(row:))
  }

  /// The newest changes of the problem, the newest first.
  public func changes(of problem: ProblemID, limit: Int) throws -> [LoggedChange] {
    try db.rows(
      """
      SELECT at, who, change FROM problem_log WHERE problem_id = \(problem.rawValue) ORDER BY id DESC LIMIT \(limit)
      """
    ).map { LoggedChange(at: try $0.raw("at"), who: try $0["who"], change: try $0.json("change")) }
  }

  public func service(_ id: ServiceID) throws -> StoredService {
    guard
      let row = try db.row(
        "SELECT id, project_id, name, kind, last_batch_at FROM services WHERE id = \(id.rawValue)")
    else { throw StoreError.unknownValue(column: "service_id", type: "ServiceID") }
    return try StoredService(row: row)
  }

  /// Whether the release holds the commit by which the problem is marked fixed.
  func holdsTheFix(_ release: ReleaseID, of problem: ProblemID) throws -> Bool {
    try db.row(
      """
      SELECT 1 FROM problem_fix_releases WHERE problem_id = \(problem.rawValue) AND release_id = \(release.rawValue)
      """) != nil
  }

  /// The one answer to which of the releases a problem is asked of, in their order: those that hold its fix, where it is marked with one,
  /// whatever it came to; those from its own on, where it is open and has no share; and all where neither is so, or there is no problem.
  func releasesAsked(of problem: StoredProblem?, among releases: [ReleaseID]) throws -> [ReleaseID]
  {
    guard let problem else { return releases }
    if case .fixed = problem.mark {
      let holding: [Int64] = try db.values(
        """
        SELECT release_id FROM problem_fix_releases WHERE problem_id = \(problem.id.rawValue)
        AND release_id IN (\(sql: idsListed(try storedJSON(releases.map(\.rawValue)))))
        """)
      // lookup: whether a release holds the fix
      let isHolding = Set(holding)
      return releases.filter { isHolding.contains($0.rawValue) }
    }
    guard problem.state == .open, problem.facts.rule.countsWhatItFinds, let own = problem.release
    else { return releases }
    return releases.filter { $0.rawValue >= own.rawValue }
  }

  /// What a cause's share is asked of: the live releases of the service in the last `daysOfARise`, without the hours that are not
  /// whole.
  public func countedLately(of service: StoredService, at now: Timestamp) throws -> (
    releases: [LiveRelease], in: CountedIn
  ) {
    let day = now.day - Int64(daysOfARise)
    let releases = try liveReleases(of: service.id, namedSince: day)
    let from = now.hour - Int64(daysOfARise) * 24
    return (
      releases,
      CountedIn(
        releases: releases.map(\.id), from: from,
        leftOut: try hoursNotWhole(of: service.project, sender: service.kind, from: from))
    )
  }
}

/// The requests, runs or launches of the last days that the facts of a transaction's new problems are shares of. A service's are read once, of
/// all its names, as a transaction may open many problems, and those of a release that is not among what was read (more than
/// `maxReleasesRead` were named after it, or no call named it in these days) are read alone, and added. Whoever holds it counts
/// none of them between two questions.
public struct WholesReadOnce {
  let now: Timestamp
  // lookup: a release's whole, found by the release
  fileprivate typealias OfAService = (in: CountedIn, as: CountedAs, wholes: [ReleaseID: Int])
  // lookup: what was read, found by the service that it is of
  private var held: [ServiceID: OfAService] = [:]

  public init(at now: Timestamp) {
    self.now = now
  }

  fileprivate mutating func of(_ service: StoredService, with release: ReleaseID, by read: ReadTx)
    throws -> OfAService
  {
    var answer: OfAService
    if let known = held[service.id] {
      answer = known
    } else {
      let counted = try read.countedLately(of: service, at: now).in
      let (kind, wholes) = try read.firstCounted(
        of: service.kind.countedAs, of: service, in: counted)
      answer = (counted, kind, wholes)
    }
    if !answer.in.releases.contains(release) {
      var alone = answer.in
      alone.releases = [release]
      // where the others answered requests, this one's are asked for alone, as they are what all are held against
      let kinds = service.kind.countedAs
      let upToTheirs = Array(kinds.prefix { $0 != answer.as }) + [answer.as]
      let own = try read.firstCounted(of: upToTheirs, of: service, in: alone)
      // it answers requests, and the others none
      if own.as != answer.as { answer.wholes = [:] }
      answer.as = own.as
      answer.wholes.merge(own.wholes) { _, own in own }
      answer.in.releases.append(release)
    }
    held[service.id] = answer
    return answer
  }
}

extension ReadTx {
  public func whatIsNotTold(of project: ProjectID, at now: Timestamp) throws -> NotTold {
    let from = now.day - Int64(daysOfARise)
    let days = try db.rows(
      """
      SELECT day, sender, problems_alone_since, counts_alone_since, counts_full_since, problems_full_since FROM sender_days
      WHERE project_id = \(project.rawValue) AND day >= \(from) AND COALESCE(problems_alone_since, counts_alone_since,
      counts_full_since, problems_full_since) IS NOT NULL ORDER BY day, sender
      """
    ).map {
      NotTold.Day(
        day: try $0["day"], sender: try $0.raw("sender"),
        problemsAloneSince: try $0.rawIfAny("problems_alone_since"),
        countsAloneSince: try $0.rawIfAny("counts_alone_since"),
        countsFullSince: try $0.rawIfAny("counts_full_since"),
        problemsFullSince: try $0.rawIfAny("problems_full_since"))
    }
    let groups: Int =
      try db.value(
        """
        SELECT COUNT(*) FROM (SELECT 1 FROM groups INDEXED BY groups_by_day WHERE has_hours = 1 AND seen_day >= \(from)
        AND NOT is_warning AND service_id IN (\(sql: servicesOf(project)))
        AND NOT EXISTS (SELECT 1 FROM problems WHERE group_id = groups.id) LIMIT \(NotTold.most))
        """) ?? 0
    return NotTold(days: days, groupsWithNone: groups)
  }
}

/// The part of each release's count in its whole, for the releases that `isAmong`.
// lookup: a release's, found by the release
func share(
  _ counts: [ReleaseID: Int], of wholes: [ReleaseID: Int], among releases: [ReleaseID]
) -> Share {
  releases.reduce(Share(0, of: 0)) { $0 + Share(counts[$1] ?? 0, of: wholes[$1] ?? 0) }
}

extension WriteTx {
  /// The one place that opens a problem, joins a rule to it and opens it again. A rule says what it found in a release, and `facts`
  /// are asked only where a change is written. Answers what changed: nil where the release is not live, or the problem stands and
  /// this rule found it before, or is dismissed, or is fixed and the release does not hold the fix, or is a fixed rise that rose:
  /// `judge` holds that one against the share before the problem.
  func found(
    _ cause: Cause, by rule: Rule, title: SentText, of service: StoredService,
    in release: ReleaseID,
    at now: Timestamp, facts: () throws -> ProblemFacts
  ) throws -> ProblemNews? {
    guard try read.liveSince(release) != nil else { return nil }
    func news(_ what: ProblemNews.What, _ problem: ProblemID?) -> ProblemNews {
      ProblemNews(
        what, problem: problem, project: service.project, service: service.id, rule: rule)
    }
    let times = rule.countsWhatItFinds ? 1 : 0
    guard let held = try read.problem(of: cause, in: service.project) else {
      if service.kind == .app, try !takesAProblemsPlace(of: service.project, at: now) {
        return try findsTheProblemsFull(of: service.project, at: now) ? news(.dayFull, nil) : nil
      }
      let facts = try facts()
      let id = ProblemID(
        rawValue: try db.insert(
          """
          INSERT INTO problems (project_id, cause, service_id, release_id, group_id, name_id, title, rules, facts, opened_at,
          state, state_since, found, found_from, found_at)
          VALUES (\(service.project.rawValue), \(try storedJSON(cause)), \(service.id.rawValue), \(release.rawValue),
          \(cause.group?.rawValue), \(cause.name?.rawValue), \(title.rawValue), \(try storedJSON([rule])),
          \(try storedJSON(facts)), \(now.rawValue), \(ProblemState.open.rawValue), \(now.rawValue), \(times),
          \(foundBeforeItOpened(now).rawValue), \(now.rawValue))
          """))
      try log(.opened(facts), of: id, who: nil, at: now)
      return news(.opened, id)
    }
    switch held.state {
    case .open:
      let isNew = !held.rules.contains(rule)
      guard isNew || times > 0 else { return nil }
      try db.execute(
        """
        UPDATE problems SET rules = \(try storedJSON(isNew ? held.rules + [rule] : held.rules)),
        found = MIN(found + \(times), \(maxStoredCount)), found_at = \(now.rawValue) WHERE id = \(held.id.rawValue)
        """)
      guard isNew else { return nil }
      let facts = try facts()
      // from then on it has a share, which its fix is judged by, in the releases from this one on
      if held.facts.rule.countsWhatItFinds, !rule.countsWhatItFinds {
        try db.execute(
          """
          UPDATE problems SET facts = \(try storedJSON(facts)), release_id = \(release.rawValue)
          WHERE id = \(held.id.rawValue)
          """)
      }
      try log(.joined(facts), of: held.id, who: nil, at: now)
      return news(.joined, held.id)
    case .dismissed:
      guard times > 0 else { return nil }
      try db.execute(
        """
        UPDATE problems SET found = MIN(found + 1, \(maxStoredCount)), found_at = \(now.rawValue)
        WHERE id = \(held.id.rawValue)
        """)
      return nil
    case .fixed, .gone, .quiet:
      // one that nobody marked is gone as another told of it
      if held.mark != nil {
        // a rise is met in every release: whether it is back over the share before the problem is `judge`'s to say
        guard !(rule.isOfARise && held.facts.rule.isOfARise),
          try read.holdsTheFix(release, of: held.id)
        else { return nil }
      }
      let facts = try facts().over(held.facts)
      try reopen(held, .back(facts), facts: facts, in: release, found: times, who: nil, at: now)
      return news(.back, held.id)
    }
  }

  /// Opens a problem that stands no more, with its mark and what was measured by it forgotten: its log has both.
  func reopen(
    _ held: StoredProblem, _ change: ProblemChange, facts: ProblemFacts, in release: ReleaseID?,
    found: Int, who: String?, at now: Timestamp
  ) throws {
    try db.execute(
      """
      UPDATE problems SET rules = \(try storedJSON([facts.rule])), facts = \(try storedJSON(facts)),
      release_id = \(release?.rawValue), opened_at = \(now.rawValue), state = \(ProblemState.open.rawValue),
      state_since = \(now.rawValue), mark = NULL, found = \(found), found_from = \(foundBeforeItOpened(now).rawValue),
      found_at = \(now.rawValue) WHERE id = \(held.id.rawValue)
      """)
    try db.execute("DELETE FROM problem_fix_releases WHERE problem_id = \(held.id.rawValue)")
    try log(change, of: held.id, who: who, at: now)
  }

  /// Says what the problem came to, from now on; its change is logged beside it.
  func set(_ state: ProblemState, of problem: ProblemID, at now: Timestamp) throws {
    try db.execute(
      """
      UPDATE problems SET state = \(state.rawValue), state_since = \(now.rawValue) WHERE id = \(problem.rawValue)
      """)
  }

  func log(_ change: ProblemChange, of problem: ProblemID, who: String?, at now: Timestamp) throws {
    try db.execute(
      """
      INSERT INTO problem_log (problem_id, at, who, change)
      VALUES (\(problem.rawValue), \(now.rawValue), \(who), \(try storedJSON(change)))
      """)
  }

  /// Takes one of the places that a day has for the problems of a project's apps, and answers whether one was left.
  private func takesAProblemsPlace(of project: ProjectID, at now: Timestamp) throws -> Bool {
    try db.execute(
      """
      INSERT INTO sender_days (project_id, day, sender, rows, bytes, new_problems)
      VALUES (\(project.rawValue), \(now.day), \(IngestKeyKind.app.rawValue), 0, 0, 1)
      ON CONFLICT DO UPDATE SET new_problems = new_problems + 1 WHERE new_problems < \(maxNewAppProblemsPerDay)
      """) == 1
  }

  /// Whether no problem was left out on the day before: said once.
  private func findsTheProblemsFull(of project: ProjectID, at now: Timestamp) throws -> Bool {
    try db.execute(
      """
      UPDATE sender_days SET problems_full_since = \(now.rawValue) WHERE project_id = \(project.rawValue)
      AND day = \(now.day) AND sender = \(IngestKeyKind.app.rawValue) AND problems_full_since IS NULL
      """) == 1
  }

  /// Takes that an error of the group was counted in the release, in `trace` where it was in one: opens the group's problem, but of
  /// a `warn`, and has it take over the problem of an end that this trace opened. `wholes` is what the facts of the transaction's problems
  /// are shares of.
  public func met(
    _ group: GroupID, in release: ReleaseID, trace: String?, reading wholes: inout WholesReadOnce
  ) throws -> [ProblemNews] {
    let now = wholes.now
    guard
      let row = try db.row(
        "SELECT service_id, title, outcome, is_warning FROM groups WHERE id = \(group.rawValue)"),
      try !row["is_warning"]
    else { return [] }
    let service = try read.service(try row.raw("service_id"))
    let outcome: Outcome = try row.raw("outcome")
    let title = SentText(try row["title"])
    let cause = Cause.group(group)
    let rule: Rule = outcome.crashesItsLaunch ? .crash : .error
    func facts() throws -> ProblemFacts {
      let (counted, _, wholes) = try wholes.of(service, with: release, by: read)
      let events = try read.events(of: group, in: counted)
      let met = ProblemFacts.FirstMet(
        share: share(events, of: wholes, among: [release]),
        before: share(
          events, of: wholes, among: counted.releases.filter { $0.rawValue < release.rawValue }),
        trace: trace)
      return rule == .crash ? .crash(met) : .error(met)
    }
    if let trace, try read.liveSince(release) != nil,
      let told = try takeOver(
        in: trace, by: cause, rule, title: title, of: service, in: release, at: now, facts: facts)
    {
      return told
    }
    return try [
      found(cause, by: rule, title: title, of: service, in: release, at: now, facts: facts)
    ].compactMap(\.self)
  }

  /// Where the ends of flows in the trace opened a problem each before their error came, the error's group has the first of those from
  /// then on, or, having one, tells of it, and tells of the others: nil where there is none. An error of an app tells of an app's ends
  /// alone.
  private func takeOver(
    in trace: String, by cause: Cause, _ rule: Rule, title: SentText, of service: StoredService,
    in release: ReleaseID, at now: Timestamp, facts: () throws -> ProblemFacts
  ) throws -> [ProblemNews]? {
    let ends = try read.runs(ofTrace: trace, in: service.project, of: service.kind.tellsOf).filter {
      $0.kind == .flow && $0.outcome != .ok
    }
    var all: [ProblemNews] = []
    for end in ends {
      guard let ofEnd = try read.problem(of: end.cause, in: service.project),
        ofEnd.state == .open, ofEnd.rules == [.failed], ofEnd.facts.trace == trace
      else { continue }
      func news(_ what: ProblemNews.What) -> ProblemNews {
        ProblemNews(
          what, problem: ofEnd.id, project: service.project, service: service.id, rule: rule)
      }
      guard let ofGroup = try read.problem(of: cause, in: service.project) else {
        let facts = try facts()
        try db.execute(
          """
          UPDATE problems SET cause = \(try storedJSON(cause)), group_id = \(cause.group?.rawValue), name_id = NULL,
          title = \(title.rawValue), service_id = \(service.id.rawValue), release_id = \(release.rawValue),
          rules = \(try storedJSON([rule])), facts = \(try storedJSON(facts)) WHERE id = \(ofEnd.id.rawValue)
          """)
        try log(.takenOver(from: ofEnd.cause), of: ofEnd.id, who: nil, at: now)
        all.append(news(.takenOver))
        continue
      }
      try set(.gone, of: ofEnd.id, at: now)
      try log(.toldBy(ofGroup.id), of: ofEnd.id, who: nil, at: now)
      all.append(news(.toldByAnother))
    }
    guard let first = all.first else { return nil }
    // the group's own problem was there before this error: it is one more of it
    if first.what == .toldByAnother,
      let ofItsGroup = try found(
        cause, by: rule, title: title, of: service, in: release, at: now, facts: facts)
    {
      all.append(ofItsGroup)
    }
    return all
  }
}

/// From when on the findings of a problem that opens now are counted: the days that a share is asked of, as one finding in the
/// hour in which it was opened would say that it comes every hour.
func foundBeforeItOpened(_ now: Timestamp) -> Timestamp {
  now.adding(-Int64(daysOfARise) * 86_400_000_000)
}
