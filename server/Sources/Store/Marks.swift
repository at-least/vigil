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
    guard !problem.facts.rule.countsWhatItFinds else {
      let measure = FixMeasure(
        since: Share(
          0,
          of: try hoursHeard(
            of: problem.service, from: first.liveAt, to: now, holdingTheFixOf: problem.id)),
        during: Share(
          problem.found,
          of: max(1, try hoursHeard(of: problem.service, from: problem.foundFrom, to: fix.at))),
        before: Share(0, of: 0))
      return (measure, first.liveAt)
    }
    let shares = try sharesOfAProblem(problem, days: keptDays, at: now)
    // lookup: whether a release is one of them
    let holding = Set(try releasesAsked(of: problem, among: shares.map(\.release)))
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

  /// The whole hours of the time in which a process of the service lived and vigil heard it: in no other could anything be found that is
  /// told by a caller, a process or a silence. Of a fix those say something in which a process lived of a release that holds it.
  private func hoursHeard(
    of service: ServiceID, from: Timestamp, to: Timestamp,
    holdingTheFixOf problem: ProblemID? = nil
  ) throws -> Int {
    let heard = try timeHeard(
      of: self.service(service), from: from, to: to, holdingTheFixOf: problem)
    return Int(heard / 3_600_000_000)
  }

  /// The share of the problem's cause in each live release of so many days up to `now`.
  func sharesOfAProblem(
    _ problem: StoredProblem, days: Int, from hour: Int64? = nil, at now: Timestamp
  ) throws
    -> [(release: ReleaseID, share: Share)]
  {
    let service = try service(problem.service)
    return try sharesOfAProblem(
      problem,
      in: counted(of: service, from: max(now.hour - Int64(days) * 24, hour ?? 0)))
  }

  /// The live releases of the hours from `from` on, and those whose counts are whole.
  private func counted(of service: StoredService, from: Int64) throws -> CountedIn {
    CountedIn(
      releases: try liveReleases(of: service.id, namedSince: from / 24).map(\.id), from: from,
      leftOut: try hoursNotWhole(of: service.project, sender: service.kind, from: from))
  }

  private func sharesOfAProblem(_ problem: StoredProblem, in counted: CountedIn) throws
    -> [(release: ReleaseID, share: Share)]
  {
    var place: Int?
    if case .slower(let slowdown) = problem.facts { place = slowdown.p95Before }
    return try shares(of: problem.cause, longerThan: place, in: counted)
  }

  /// How often the problem comes now, as a share that a later one can be held against: that of the newest `daysOfARise` days of the kept
  /// ones in which anything of its cause's whole ran, and where nothing did the one that it was opened with; or how often it was found
  /// in how many hours, one at the least, as processes that are killed as they start live for none.
  public func rate(of problem: StoredProblem, at now: Timestamp) throws -> Share {
    if problem.facts.rule.countsWhatItFinds {
      let hours = try hoursHeard(of: problem.service, from: problem.foundFrom, to: now)
      return Share(problem.found, of: max(1, hours))
    }
    var rate = Share(0, of: 0)
    var daysWithRuns = 0
    // each day is read once, the newest first, whose hours go on until now
    var day = try counted(of: service(problem.service), from: now.hour - Int64(keptDays) * 24)
    for back in 1...Int64(keptDays) where daysWithRuns < daysOfARise {
      day.from = now.hour - back * 24
      let ofTheDay = try sharesOfAProblem(problem, in: day)
        .reduce(Share(0, of: 0)) { $0 + $1.share }
      if ofTheDay.of > 0 { daysWithRuns += 1 }
      rate = rate + ofTheDay
      day.to = day.from
    }
    return rate.of > 0 ? rate : problem.facts.share ?? rate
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

/// The newest commit that a row of `releases` lists, or a server's that nobody registered is named by.
let newestCommit: SQL =
  "COALESCE(json_extract(commits, '$[0]'), CASE WHEN build = '' THEN version END)"

/// The commit that a row of `problems` is marked fixed by.
let commitOfTheFix: SQL = "json_extract(mark, '$.fixed._0.commit')"

/// The id of the row of `fixes` that the problem is marked with, `NULL` where it is marked with none.
func idOfTheFix(of problem: ProblemID) -> SQL {
  """
  (SELECT fixes.id FROM problems CROSS JOIN fixes ON fixes.service_id = problems.service_id
  AND fixes.commit_sha = \(sql: commitOfTheFix) WHERE problems.id = \(problem.rawValue))
  """
}

extension ReadTx {
  /// Those of the newest `maxReleasesRead` releases of the service, registered or a server's, that hold the commit: that list it or are named by
  /// it, and then each that lists the newest commit of one of these, and so on.
  fileprivate func releases(of service: ServiceID, reaching commit: CommitSHA) throws -> [ReleaseID]
  {
    let newest: SQL = """
      (SELECT id, version, build, commits FROM releases INDEXED BY releases_registered
      WHERE service_id = \(service.rawValue) AND \(sql: isRegisteredOrAServers) ORDER BY seen_day DESC LIMIT \(maxReleasesRead)) AS made
      """
    // lookup: the newest commit of a release
    var newestOf: [ReleaseID: String] = [:]
    // lookup: the releases that hold a commit by themselves, for `commit` and each of the newest ones
    var holding: [String: [ReleaseID]] = [:]
    for row in try db.rows(
      """
      SELECT id, CASE WHEN build = '' THEN version END AS name, \(sql: newestCommit) AS newest FROM \(sql: newest)
      """)
    {
      let release: ReleaseID = try row.raw("id")
      newestOf[release] = try row["newest"]
      if let name: String = try row["name"] { holding[name, default: []].append(release) }
    }
    let asked = try storedJSON((Array(newestOf.values) + [commit.rawValue]).sorted())
    for row in try db.rows(
      """
      SELECT made.id, held.value FROM \(sql: newest), json_each(made.commits) AS held
      WHERE held.value IN (\(sql: idsListed(asked)))
      """)
    {
      holding[try row["value"], default: []].append(try row.raw("id"))
    }
    // lookup: whether a release was reached
    var isReached: Set<ReleaseID> = []
    var reached: [ReleaseID] = []
    var toAsk = [commit.rawValue]
    while let next = toAsk.popLast() {
      for release in holding[next] ?? [] where isReached.insert(release).inserted {
        reached.append(release)
        if let newest = newestOf[release] { toAsk.append(newest) }
      }
    }
    return reached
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
  }

  /// Marks the problem fixed by the commit, which a release may hold already or come to hold.
  public func markFixed(
    _ problem: StoredProblem, by commit: CommitSHA, who: String, at now: Timestamp
  ) throws {
    try set(.fixed(.init(commit: commit, at: now)), .fixed, on: problem.id, at: now)
    try log(.fixed(commit: commit), of: problem.id, who: who, at: now)
    try db.execute(
      """
      INSERT INTO fixes (service_id, commit_sha) VALUES (\(problem.service.rawValue), \(commit.rawValue)) ON CONFLICT DO NOTHING
      """)
    let holding = try storedJSON(
      read.releases(of: problem.service, reaching: commit).map(\.rawValue))
    try db.execute(
      """
      INSERT INTO fix_releases (fix_id, release_id)
      SELECT \(sql: idOfTheFix(of: problem.id)), holding.value FROM json_each(\(holding)) AS holding WHERE true ON CONFLICT DO NOTHING
      """)
  }

  /// Says that a problem is none to mend. `rate` is how often it came.
  func dismiss(
    _ problem: ProblemID, rate: Share, reason: String, who: String, at now: Timestamp
  ) throws {
    try set(
      .dismissed(.init(reason: reason, at: now, rate: rate)), .dismissed, on: problem, at: now)
    try db.execute(
      "UPDATE problems SET found = 0, found_from = \(now.rawValue) WHERE id = \(problem.rawValue)"
    )
    try log(.dismissed(reason: reason), of: problem, who: who, at: now)
  }

  public func reopen(_ problem: StoredProblem, who: String, at now: Timestamp) throws {
    try reopen(
      problem, .reopened, facts: problem.facts, in: problem.release, found: problem.found, who: who,
      at: now)
  }

  public func note(_ text: String, on problem: ProblemID, who: String, at now: Timestamp) throws {
    try log(.noted(text), of: problem, who: who, at: now)
  }

  /// Says of each commit that a problem of the service is marked with whether the release holds it, which `commits` lists, the newest first:
  /// itself, or the newest commit of any that holds it, as a list ends and a fix may be older than that. With it hold the fix the releases
  /// `reaching` it, which list its newest commit.
  private func holdFixes(
    _ release: ReleaseID, of service: ServiceID, commits: [CommitSHA], reaching: [ReleaseID]
  ) throws {
    let held = try storedJSON(commits.map(\.rawValue))
    let holding = try storedJSON(([release] + reaching).map(\.rawValue))
    try db.execute(
      """
      INSERT INTO fix_releases (fix_id, release_id) SELECT fixes.id, holding.value
      FROM (SELECT fixes.id AS fix_id FROM json_each(\(held)) AS held
      CROSS JOIN fixes ON fixes.service_id = \(service.rawValue) AND fixes.commit_sha = held.value
      UNION SELECT fix_releases.fix_id FROM json_each(\(held)) AS held
      CROSS JOIN releases INDEXED BY releases_by_newest_commit ON releases.service_id = \(service.rawValue)
      AND \(sql: isRegisteredOrAServers) AND \(sql: newestCommit) = held.value
      CROSS JOIN fix_releases ON fix_releases.release_id = releases.id) AS held_fixes
      CROSS JOIN fixes ON fixes.id = held_fixes.fix_id CROSS JOIN json_each(\(holding)) AS holding
      WHERE EXISTS (SELECT 1 FROM problems INDEXED BY problems_by_fix WHERE problems.service_id = \(service.rawValue)
      AND problems.mark IS NOT NULL AND \(sql: commitOfTheFix) = +fixes.commit_sha) ON CONFLICT DO NOTHING
      """)
  }

  /// Says which fixes a release holds that was registered with the commits, and those of the newest `maxReleasesRead` that reach it.
  func holdFixes(_ release: ReleaseID, of service: ServiceID, registeredWith commits: [CommitSHA])
    throws
  {
    guard let newest = commits.first,
      try !read.markedProblems(of: service, after: nil, limit: 1).isEmpty
    else { return }
    try holdFixes(
      release, of: service, commits: commits,
      reaching: read.releases(of: service, reaching: newest))
  }

  /// Says which fixes a server's new release holds that nobody registered, by the commit that it is named by. It brings no other
  /// to a fix: one that lists the commit held the fix already, as it is the fix, or the newest commit of a release that holds it.
  func holdFixes(_ release: ReleaseID, of service: ServiceID, namedBy commit: CommitSHA) throws {
    try holdFixes(release, of: service, commits: [commit], reaching: [])
  }
}

/// What a look judged a marked problem to have come to, and the problem as it was then.
public struct Judgement: Equatable, Sendable {
  public enum CameTo: Equatable, Sendable {
    case moreOften(Share)
    case back(ProblemFacts, in: ReleaseID)
    case gone(FixMeasure)
    case quiet(FixMeasure)
  }

  /// As it was read.
  public var problem: StoredProblem
  public var cameTo: CameTo
}

extension Judgement: Judged {
  public var subject: ProblemID { problem.id }
  public var basis: StoredProblem? { problem }

  public static func basis(of problem: ProblemID, readBy tx: ReadTx) throws -> StoredProblem? {
    try tx.problem(problem)
  }

  public func write(by writer: inout WriterOfWhatStands) throws -> [ProblemNews] {
    let (tx, now) = (writer.tx, writer.now)
    func news(_ what: ProblemNews.What) -> [ProblemNews] {
      [
        ProblemNews(
          what, problem: problem.id, project: problem.project, service: problem.service,
          rule: problem.facts.rule)
      ]
    }
    func set(_ state: ProblemState, _ change: ProblemChange, _ what: ProblemNews.What) throws
      -> [ProblemNews]
    {
      try tx.set(state, of: problem.id, at: now)
      try tx.log(change, of: problem.id, who: nil, at: now)
      return news(what)
    }
    switch cameTo {
    case .moreOften(let since):
      try tx.reopen(
        problem, .moreOften(since), facts: problem.facts, in: problem.release, found: problem.found,
        who: nil, at: now)
      return news(.moreOften)
    case .back(let facts, let release):
      try tx.reopen(problem, .back(facts), facts: facts, in: release, found: 0, who: nil, at: now)
      return news(.back)
    case .gone(let measure): return try set(.gone, .gone(measure), .gone)
    case .quiet(let measure): return try set(.quiet, .quiet(measure), .quiet)
    }
  }
}

/// That somebody dismisses a problem, with how often it came until then, which is read beside the writer, as it goes through all the time
/// since the problem was found.
public struct Dismissal: Equatable, Sendable {
  /// As it was read.
  var problem: StoredProblem
  var rate: Share
  var reason: String
  var who: String
}

extension Dismissal: Judged {
  public var subject: ProblemID { problem.id }
  public var basis: StoredProblem? { problem }

  public static func basis(of problem: ProblemID, readBy tx: ReadTx) throws -> StoredProblem? {
    try tx.problem(problem)
  }

  public func write(by writer: inout WriterOfWhatStands) throws -> [ProblemNews] {
    try writer.tx.dismiss(problem.id, rate: rate, reason: reason, who: who, at: writer.now)
    return []
  }
}

/// A rise as it joins the problem of its cause.
public struct Rise: Equatable, Sendable {
  public var suspect: Suspect
  /// The problem that its cause had, as it was read.
  var problem: StoredProblem?
}

extension Rise: Judged {
  public var subject: (cause: Cause, project: ProjectID) {
    (suspect.cause, suspect.service.project)
  }
  public var basis: StoredProblem? { problem }

  public static func basis(of asked: (cause: Cause, project: ProjectID), readBy tx: ReadTx) throws
    -> StoredProblem?
  {
    try tx.problem(of: asked.cause, in: asked.project)
  }

  public func write(by writer: inout WriterOfWhatStands) throws -> [ProblemNews] {
    try [
      writer.tx.found(
        suspect.cause, by: suspect.facts.rule, title: suspect.title, of: suspect.service,
        in: suspect.release, at: writer.now
      ) { suspect.facts }
    ].compactMap(\.self)
  }
}

extension ReadTx {
  /// What a dismissal of the problem at `now` is to write, nil where there is no such problem.
  public func dismissal(of id: ProblemID, reason: String, who: String, at now: Timestamp) throws
    -> Dismissal?
  {
    guard let problem = try Dismissal.basis(of: id, readBy: self) else { return nil }
    return Dismissal(
      problem: problem, rate: try rate(of: problem, at: now), reason: reason, who: who)
  }

  /// Judges a problem that somebody marked: whether its fix holds, whether its share rose again, and whether one that was
  /// dismissed comes more often. `asking` is of how many a look asks. Nil where it stays as it is.
  public func judge(_ id: ProblemID, asking: Int, at now: Timestamp) throws -> Judgement? {
    guard let problem = try Judgement.basis(of: id, readBy: self), let mark = problem.mark
    else { return nil }
    let rule = problem.facts.rule
    if case .dismissed(let dismissal) = mark {
      let since: Share
      if rule.countsWhatItFinds {
        since = try rate(of: problem, at: now)
      } else {
        // the hour in which it was dismissed is of both
        since = try sharesOfAProblem(
          problem, days: daysOfARise, from: dismissal.at.hour + 1, at: now
        ).reduce(Share(0, of: 0)) { $0 + $1.share }
      }
      guard since.hasRisen(over: dismissal.rate, least: returnsAt, asking: asking) else {
        return nil
      }
      return Judgement(problem: problem, cameTo: .moreOften(since))
    }
    if rule.isOfARise {
      switch try roseAgain(problem, asking: asking, at: now) {
      case .rose(let facts, let release, _):
        return Judgement(problem: problem, cameTo: .back(facts, in: release))
      case .didNotRise: break
      case .notKnown: return nil
      }
    }
    guard problem.state == .fixed, let (measure, liveAt) = try fixMeasure(of: problem, at: now)
    else { return nil }
    if measure.told == .holds { return Judgement(problem: problem, cameTo: .gone(measure)) }
    // of one that is met still the runs will tell, and it stays marked until they do
    guard measure.since.count == 0, liveAt.adding(quietAfter) <= now else { return nil }
    return Judgement(problem: problem, cameTo: .quiet(measure))
  }

  /// Whether the share of a fixed problem is again over the one before it, since any of the releases that hold the fix.
  private func roseAgain(_ problem: StoredProblem, asking: Int, at now: Timestamp) throws
    -> RiseOverWhatStands
  {
    var counted = try countedLately(of: service(problem.service), at: now).in
    counted.releases = try releasesAsked(of: problem, among: counted.releases)
    return try rise(of: problem.cause, over: problem.facts, asking: asking, in: counted)
  }

  /// The suspect as it joins the problem of its cause, which takes a rise of the releases that it is asked of alone (`releasesAsked`). So of a
  /// rise since a release that is none of them, or that one after it is none of, it is asked whether these rose over the same share, and the
  /// suspect is of these. Nil where they did not, and where that is not known, as the next look finds the suspect again.
  public func asItJoins(_ suspect: Suspect, asking: Int, at now: Timestamp) throws -> Rise? {
    let held = try Rise.basis(of: (suspect.cause, suspect.service.project), readBy: self)
    let asIs = Rise(suspect: suspect, problem: held)
    // of a rise that is marked fixed `judge` alone says that it is back, and `found` tells nothing
    if let held, case .fixed = held.mark, held.facts.rule.isOfARise { return asIs }
    var counted = try countedLately(of: suspect.service, at: now).in
    let since = counted.releases.filter { $0.rawValue >= suspect.release.rawValue }
    guard try releasesAsked(of: held, among: since) != since else { return asIs }
    counted.releases = try releasesAsked(of: held, among: counted.releases)
    guard
      case .rose(let facts, let release, let chance) = try rise(
        of: suspect.cause, over: suspect.facts, asking: asking, in: counted)
    else { return nil }
    var suspect = suspect
    (suspect.facts, suspect.release, suspect.chance) = (facts, release, chance)
    return Rise(suspect: suspect, problem: held)
  }

  /// The least likely rise of the cause's share over the one before the rise that `facts` are of, among the live releases
  /// that are asked: of each of these it is asked whether it and all after it that are asked rose, as `risen` and `slowed` ask of
  /// what is new, and over that share with those of them before it. So it is with each caller counted once a day, and of a slow name by the p95
  /// too, that of the ones before it where theirs is the longer one. The facts are those of the releases from the one that it answers on.
  /// `asking` is of how many a look asks.
  func rise(
    of cause: Cause, over facts: ProblemFacts, asking: Int, in counted: CountedIn
  ) throws -> RiseOverWhatStands {
    var slowdown: ProblemFacts.Slowdown?
    if case .slower(let facts) = facts { slowdown = facts }
    let shares = try shares(of: cause, longerThan: slowdown?.p95Before, in: counted)
    var found = rises(shares, over: facts.before).map { (rise: $0, p95: 0) }
    // the callers are read of what rose alone: with each of them once it is no more
    guard !found.isEmpty else { return .didNotRise }
    // lookup: the durations of a slow name's release, found by the release
    var durations: [ReleaseID: RunDurations] = [:]
    if let slowdown, let name = cause.name {
      durations = try self.durations(of: name, in: counted)
      found = found.compactMap { rise, _ in
        let since = durations.sum { $0.rawValue >= rise.release.rawValue }
        guard let p95 = since.p95, isSlower(p95, than: slowdown.p95Before) else { return nil }
        return (rise, p95)
      }
    }
    let ofCallers = try chancesByCaller(
      found.map(\.rise), of: cause, over: facts.before, longerThan: slowdown?.p95Before, durations,
      in: counted)
    let rises = zip(found, ofCallers).compactMap {
      found, asked -> (since: Share, release: ReleaseID, p95: Int, chance: Double)? in
      guard case .rose(let since, let chance) = asked, isARise(chance, asking: asking) else {
        return nil
      }
      return (since, found.rise.release, found.p95, chance)
    }
    guard let least = rises.min(by: { $0.chance < $1.chance }) else {
      return ofCallers.contains(.notKnown) ? .notKnown : .didNotRise
    }
    guard var slowdown else {
      return .rose(
        .more(.init(since: least.since, before: facts.before)), in: least.release,
        chance: least.chance)
    }
    (slowdown.longer, slowdown.p95) = (least.since, least.p95)
    return .rose(.slower(slowdown), in: least.release, chance: least.chance)
  }
}

/// Whether a share rose over the one before a problem, which stands.
enum RiseOverWhatStands {
  case rose(ProblemFacts, in: ReleaseID, chance: Double)
  case didNotRise
  /// It rose by its runs, and no row says how many callers these are of, so a later look tells.
  case notKnown
}

/// How many times the rate at which it was dismissed a problem comes at when it is opened again.
public let returnsAt = 2.0

/// How long after its fix went live a problem of which nothing was met since, in too few runs to tell, is quiet, in microseconds.
public let quietAfter = Int64(keptDays) * 86_400_000_000
