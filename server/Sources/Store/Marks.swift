public import Domain
import OneSQLite

extension ReadTx {
  /// What a fix of the problem is judged by at `now`, and since when a live release holds it: nil where none does yet, or the
  /// problem is not marked with one. The shares are of the live releases of the kept days that hold it, and of those that do not and were
  /// named with the one in which it was opened or after it.
  public func fixMeasure(of problem: StoredProblem, at now: Timestamp) throws -> (
    measure: FixMeasure, liveAt: Timestamp
  )? {
    guard case .fixed(let fix) = problem.mark,
      let first = try firstRelease(holdingTheFixOf: problem.id)
    else { return nil }
    guard !(problem.rules.first ?? problem.facts.rule).countsWhatItFinds else {
      let measure = FixMeasure(
        since: Share(0, of: hours(from: first.liveAt, to: now)),
        during: Share(
          problem.found, of: hours(from: problem.foundFrom, to: max(fix.at, problem.foundFrom))),
        before: Share(0, of: 0))
      return (measure, first.liveAt)
    }
    let shares = try sharesOfAProblem(problem, days: keptDays, at: now)
    // lookup: whether a release is one of them
    let holding = Set(try releasesHoldingTheFix(of: problem.id))
    func sum(_ isAmong: (ReleaseID) -> Bool) -> Share {
      shares.filter { isAmong($0.release) }.reduce(Share(0, of: 0)) { $0 + $1.share }
    }
    let opened = problem.release?.rawValue ?? 0
    return (
      FixMeasure(
        since: sum(holding.contains),
        during: sum { !holding.contains($0) && $0.rawValue >= opened },
        before: problem.facts.before), first.liveAt
    )
  }

  private func hours(from: Timestamp, to: Timestamp) -> Int { Int(max(0, to.hour - from.hour)) }

  private func releasesHoldingTheFix(of problem: ProblemID) throws -> [ReleaseID] {
    let ids: [Int64] = try db.values(
      "SELECT release_id FROM problem_fix_releases WHERE problem_id = \(problem.rawValue)")
    return ids.map { ReleaseID(rawValue: $0) }
  }

  /// The share of the problem's cause in each live release of so many days up to `now`.
  func sharesOfAProblem(
    _ problem: StoredProblem, days: Int, from hour: Int64? = nil, at now: Timestamp
  ) throws
    -> [(release: ReleaseID, share: Share)]
  {
    let service = try service(problem.service)
    let from = max(now.hour - Int64(days) * 24, hour ?? 0)
    let releases = try liveReleases(of: service.id, namedSince: from / 24).map(\.id)
    var place: Int?
    if case .slower(let slowdown) = problem.facts { place = slowdown.p95Before }
    return try shares(
      of: problem.cause, longerThan: place,
      in: CountedIn(
        releases: releases, from: from,
        leftOut: try hoursNotWhole(of: service.project, sender: service.kind, from: from)))
  }

  /// How often the problem comes now: its share of the days that a rise is asked of, or how often it was found in how many hours.
  func rate(of problem: StoredProblem, at now: Timestamp) throws -> Share {
    if (problem.rules.first ?? problem.facts.rule).countsWhatItFinds {
      return Share(problem.found, of: hours(from: problem.foundFrom, to: now))
    }
    return try sharesOfAProblem(problem, days: daysOfARise, at: now)
      .reduce(Share(0, of: 0)) { $0 + $1.share }
  }

  /// The next problems of the service that somebody marked.
  public func markedProblems(of service: ServiceID, after passed: ProblemID?, limit: Int) throws
    -> [ProblemID]
  {
    let ids: [Int64] = try db.values(
      """
      SELECT id FROM problems INDEXED BY problems_marked WHERE service_id = \(service.rawValue) AND mark IS NOT NULL
      AND id > \(passed?.rawValue ?? 0) ORDER BY id LIMIT \(limit)
      """)
    return ids.map { ProblemID(rawValue: $0) }
  }

  /// The commits that the newest registered releases of the service hold which begin with `prefix`, each once: two at the most.
  public func commits(beginningWith prefix: String, of service: ServiceID) throws -> [CommitSHA] {
    // the first text after all that begin so, as hex digits come before it
    let shas: [String] = try db.values(
      """
      SELECT DISTINCT held.value FROM (SELECT commits FROM releases INDEXED BY releases_registered
      WHERE service_id = \(service.rawValue) AND \(sql: isRegisteredOrAServers) AND commits IS NOT NULL
      ORDER BY seen_day DESC LIMIT \(maxReleasesRead)) AS made, json_each(made.commits) AS held
      WHERE held.value >= \(prefix) AND held.value < \(prefix + "g") LIMIT 2
      """)
    return shas.map { CommitSHA(rawValue: $0) }
  }
}

extension WriteTx {
  private func set(
    _ mark: ProblemMark, _ state: ProblemState, on problem: ProblemID, at now: Timestamp
  ) throws {
    try db.execute(
      """
      UPDATE problems SET mark = \(try storedJSON(mark)), state = \(state.rawValue), state_since = \(now.rawValue)
      WHERE id = \(problem.rawValue)
      """)
    try db.execute("DELETE FROM problem_fix_releases WHERE problem_id = \(problem.rawValue)")
  }

  /// Marks the problem fixed by the commit, which a release may hold already or come to hold.
  public func markFixed(
    _ problem: StoredProblem, by commit: CommitSHA, who: String, at now: Timestamp
  ) throws {
    try set(.fixed(.init(commit: commit, at: now)), .fixed, on: problem.id, at: now)
    try log(.fixed(commit: commit), of: problem.id, who: who, at: now)
    try db.execute(
      """
      INSERT INTO problem_fix_releases (problem_id, release_id) SELECT \(problem.id.rawValue), made.id
      FROM (SELECT id, version, build, commits FROM releases INDEXED BY releases_registered
      WHERE service_id = \(problem.service.rawValue) AND \(sql: isRegisteredOrAServers)
      ORDER BY seen_day DESC LIMIT \(maxReleasesRead)) AS made WHERE (made.build = '' AND made.version = \(commit.rawValue))
      OR EXISTS (SELECT 1 FROM json_each(made.commits) WHERE value = \(commit.rawValue))
      """)
  }

  public func dismiss(_ problem: StoredProblem, reason: String, who: String, at now: Timestamp)
    throws
  {
    let rate = try read.rate(of: problem, at: now)
    try set(
      .dismissed(.init(reason: reason, at: now, rate: rate)), .dismissed, on: problem.id, at: now)
    try db.execute(
      "UPDATE problems SET found = 0, found_from = \(now.rawValue) WHERE id = \(problem.id.rawValue)"
    )
    try log(.dismissed(reason: reason), of: problem.id, who: who, at: now)
  }

  public func reopen(_ problem: StoredProblem, who: String, at now: Timestamp) throws {
    try reopen(
      problem, .reopened, facts: problem.facts, in: problem.release, found: problem.found, who: who,
      at: now)
  }

  public func note(_ text: String, on problem: ProblemID, who: String, at now: Timestamp) throws {
    try log(.noted(text), of: problem, who: who, at: now)
  }

  /// Says of each problem of the service that is marked with a commit whether the release holds it, which `commits` lists, the newest first:
  /// itself, or the newest commit of a release that does, as a list ends and a fix may be older than that.
  func holdFixes(_ release: ReleaseID, of service: ServiceID, commits: [CommitSHA]) throws {
    let held = try storedJSON(commits.map(\.rawValue))
    try db.execute(
      """
      INSERT INTO problem_fix_releases (problem_id, release_id) SELECT problems.id, \(release.rawValue)
      FROM problems INDEXED BY problems_marked WHERE problems.service_id = \(service.rawValue) AND problems.mark IS NOT NULL
      AND (json_extract(problems.mark, '$.fixed._0.commit') IN (\(sql: idsListed(held)))
      OR (SELECT json_extract(releases.commits, '$[0]') FROM problem_fix_releases AS holds CROSS JOIN releases
      ON releases.id = holds.release_id WHERE holds.problem_id = problems.id ORDER BY holds.release_id DESC LIMIT 1)
      IN (\(sql: idsListed(held)))) ON CONFLICT DO NOTHING
      """)
  }

  /// Judges a problem that somebody marked: whether its fix holds, whether its share rose again, and whether one that was
  /// dismissed comes more often. `asking` is of how many a look asks.
  public func judge(_ id: ProblemID, asking: Int, at now: Timestamp) throws -> ProblemNews? {
    guard let problem = try read.problem(id), let mark = problem.mark else { return nil }
    let rule = problem.rules.first ?? problem.facts.rule
    func news(_ what: ProblemNews.What) -> ProblemNews {
      ProblemNews(what, problem: id, project: problem.project, service: problem.service, rule: rule)
    }
    func set(_ state: ProblemState, _ change: ProblemChange, _ what: ProblemNews.What) throws
      -> ProblemNews
    {
      try self.set(state, of: id, at: now)
      try log(change, of: id, who: nil, at: now)
      return news(what)
    }
    if case .dismissed(let dismissal) = mark {
      let since: Share
      if rule.countsWhatItFinds {
        since = try read.rate(of: problem, at: now)
      } else {
        // the hour in which it was dismissed is of both
        since = try read.sharesOfAProblem(
          problem, days: daysOfARise, from: dismissal.at.hour + 1, at: now
        ).reduce(Share(0, of: 0)) { $0 + $1.share }
      }
      guard since.hasRisen(over: dismissal.rate, least: returnsAt, asking: asking) else {
        return nil
      }
      try reopen(
        problem, .moreOften(since), facts: problem.facts, in: problem.release, found: problem.found,
        who: nil, at: now)
      return news(.moreOften)
    }
    if rule.isOfARise, let back = try roseAgain(problem, asking: asking, at: now) {
      try reopen(
        problem, .back(back.facts), facts: back.facts, in: back.release, found: 0, who: nil, at: now
      )
      return news(.back)
    }
    guard problem.state == .fixed, let (measure, liveAt) = try read.fixMeasure(of: problem, at: now)
    else { return nil }
    if measure.told == .holds { return try set(.gone, .gone(measure), .gone) }
    // of one that is met still the runs will tell, and it stays marked until they do
    guard measure.since.count == 0, liveAt.adding(quietAfter) <= now else { return nil }
    return try set(.quiet, .quiet(measure), .quiet)
  }

  /// Whether the share of a fixed problem is again over the one before it, in the releases that hold the fix: asked as what opened it
  /// was, so by the runs of so many callers a day, and of a slow name by its p95 too.
  private func roseAgain(_ problem: StoredProblem, asking: Int, at now: Timestamp) throws -> (
    facts: ProblemFacts, release: ReleaseID
  )? {
    let holding = try read.sharesOfAProblem(problem, days: daysOfARise, at: now).filter {
      try read.holdsTheFix($0.release, of: problem.id)
    }
    let all = holding.reduce(Share(0, of: 0)) { $0 + $1.share }
    let before = problem.facts.before
    // the callers are read of what rose alone: with each of them once it is no more
    guard let release = holding.last(where: { $0.share.count > 0 })?.release,
      all.hasRisen(over: before, asking: asking)
    else { return nil }
    var counted = try read.countedLately(of: read.service(problem.service), at: now).in
    counted.releases = holding.map(\.release)
    switch problem.facts {
    case .slower(var slowdown):
      let p95Before = slowdown.p95Before
      let since = try read.shareByCaller(
        all, of: problem.cause, longerThan: p95Before, in: counted)
      guard since.hasRisen(over: before, asking: asking),
        let p95 = try read.p95(of: problem, in: counted), isSlower(p95, than: p95Before)
      else { return nil }
      (slowdown.longer, slowdown.p95) = (since, p95)
      return (.slower(slowdown), release)
    default:
      let since = try read.shareByCaller(all, of: problem.cause, longerThan: nil, in: counted)
      guard since.hasRisen(over: before, asking: asking) else { return nil }
      return (.more(.init(since: since, before: before)), release)
    }
  }
}

extension ReadTx {
  /// The place of the p95 of the slow name's runs in the releases of `counted` together.
  fileprivate func p95(of problem: StoredProblem, in counted: CountedIn) throws -> Int? {
    guard let name = problem.cause.name else { return nil }
    return try durations(of: name, in: counted).values.reduce(into: RunDurations()) { $0 += $1 }.p95
  }
}

/// How many times the rate at which it was dismissed a problem comes at when it is opened again.
public let returnsAt = 2.0

/// How long after its fix went live a problem of which nothing was met since, in too few runs to tell, is quiet, in microseconds.
public let quietAfter = Int64(keptDays) * 86_400_000_000
