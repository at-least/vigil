public import Domain

/// A signal older than this is stale: no findings could mean all is well, or that nothing arrives.
public let signalStaleAfter: Int64 = 24 * 3_600_000_000
/// Reports waiting longer than this are a backlog: the worker reads one within the second it arrives.
public let backlogStaleAfter: Int64 = 10 * 60_000_000

/// The reports the worker has not read.
public struct Backlog: Equatable, Sendable {
  public var waiting: Int
  /// When the oldest waiting report arrived.
  public var oldestWaitingAt: Timestamp?
  /// Those whose read failed, each read again later.
  public var failed: Int

  public init(waiting: Int, oldestWaitingAt: Timestamp?, failed: Int) {
    self.waiting = waiting
    self.oldestWaitingAt = oldestWaitingAt
    self.failed = failed
  }
}

/// A fixed finding, as its stale fix is read from.
public struct FixFacts: Equatable, Sendable {
  public var finding: FindingID
  public var rule: FixRule
  public var commit: CommitSHA
  public var declaredAt: Timestamp
  /// The deploys whose releases registered the commit, by id.
  public var deploys: [FixDeploy]

  public init(
    finding: FindingID, rule: FixRule, commit: CommitSHA, declaredAt: Timestamp,
    deploys: [FixDeploy]
  ) {
    self.finding = finding
    self.rule = rule
    self.commit = commit
    self.declaredAt = declaredAt
    self.deploys = deploys
  }
}

/// The names past `maxOperationNames` a status line holds of a service.
public let maxNewestNames = 3

/// The rows a service may store a day before its status says so: past it a day's rows are some hundreds of MB of SQLite.
/// A guess, measured on no app.
public let rowsPerDayBudget = 1_000_000

/// A service's unsymbolicated errors of the last `untrackedWeek`.
public struct UnsymbolicatedWeek: Equatable, Sendable {
  public var errors: Int
  /// The symbol files they lacked, those first that are missing still. Each other that a row names is not any more:
  /// uploaded, though perhaps no file that can be read, or its binary declared symbol-less.
  public var missing: LackedFiles
  /// How many of those that the rows name are missing still.
  public var awaited: Int
  /// The newest of them that keeps its body and has a frame whose symbol file was there and could not be read; nil of
  /// none.
  public var newestUnreadable: ReportID?
  /// When the newest of them is as old as `untrackedWeek`.
  public var endsAt: Timestamp

  /// The `errors`, the last of them in `lastMinute`.
  public init(
    errors: Int, missing: LackedFiles, awaited: Int, lastMinute: Int64, newestUnreadable: ReportID?
  ) {
    self.errors = errors
    self.missing = missing
    self.awaited = awaited
    self.newestUnreadable = newestUnreadable
    endsAt = Timestamp(rawValue: (lastMinute + 1) * 60_000_000).adding(untrackedWeek)
  }
}

/// An app's releases that `liveInstalls` production installs ran and no release step registered, so none is a deploy: those
/// since the newest that is one.
public struct UnregisteredReleases: Equatable, Sendable {
  /// The last met first, the first `maxNewestNames` of them.
  public var newest: Listed<ReleaseName>
  /// The release step's part that registers one, as the setup item's gap says it.
  public var step: String

  public init(newest: Listed<ReleaseName>, step: String) {
    self.newest = newest
    self.step = step
  }
}

/// What a service's status lines are read from.
public struct ServiceFacts: Sendable {
  public var name: String
  /// When its newest batch arrived, if one has.
  public var lastBatchAt: Timestamp?
  public var hasDeploy: Bool
  /// An app's live releases that no release step registered, nil of none.
  public var unregistered: UnregisteredReleases?
  /// Its unsymbolicated errors of the last `untrackedWeek`, nil of none.
  public var unsymbolicatedWeek: UnsymbolicatedWeek?
  /// Of a service past `maxOperationNames` in that time, the newest names counted together.
  public var newestPastTheNames: [String]?
  /// The rows of today and yesterday, the newest day first.
  public var rowsByDay: [DayOfRows]
  /// Of an app, the newer of today and yesterday on which its calls named `maxNewReleasesPerDay` new releases that nobody
  /// has registered.
  public var fullOfNewReleases: Int64?
  /// Its releases that hold `maxDebugIDsPerRelease` debug ids and that a call named in the last `untrackedWeek`, the last
  /// met first, `maxNewestNames` of them at the most; nil of none.
  public var fullReleases: Listed<ReleaseName>?

  public init(
    name: String, lastBatchAt: Timestamp?, hasDeploy: Bool, unregistered: UnregisteredReleases?,
    unsymbolicatedWeek: UnsymbolicatedWeek?, newestPastTheNames: [String]?, rowsByDay: [DayOfRows],
    fullOfNewReleases: Int64?, fullReleases: Listed<ReleaseName>?
  ) {
    self.name = name
    self.lastBatchAt = lastBatchAt
    self.hasDeploy = hasDeploy
    self.unregistered = unregistered
    self.unsymbolicatedWeek = unsymbolicatedWeek
    self.newestPastTheNames = newestPastTheNames
    self.rowsByDay = rowsByDay
    self.fullOfNewReleases = fullOfNewReleases
    self.fullReleases = fullReleases
  }
}

/// What a project's status lines are read from.
public struct ProjectFacts: Sendable {
  public var slug: String
  /// By name.
  public var services: [ServiceFacts]
  /// Its fixed findings, by id.
  public var fixes: [FixFacts]
  /// How many gaps its release steps left, which its setup item lists, or the least that can be.
  public var setupGaps: (count: Int, isAtLeast: Bool)

  public init(
    slug: String, services: [ServiceFacts], fixes: [FixFacts],
    setupGaps: (count: Int, isAtLeast: Bool)
  ) {
    self.slug = slug
    self.services = services
    self.fixes = fixes
    self.setupGaps = setupGaps
  }
}

/// A status line's place: a project's service, or the project itself.
public struct StatusPlace: Equatable, Sendable {
  public var project: String
  public var service: String?

  public init(project: String, service: String?) {
    self.project = project
    self.service = service
  }
}

/// A day a service stored more rows than `rowsPerDayBudget`, and what would have kept it under.
public struct RowsPastBudget: Equatable, Sendable {
  public var day: Int64
  public var rows: Int
  /// The service whose rate sampled the most of them, and its rate now.
  public var origin: String
  public var rate: SamplingRate
  /// The rows of the day that come whatever that rate is.
  public var otherRows: Int
  /// The rate of `origin` that would have kept the day under; nil where `otherRows` alone pass the budget.
  public var rateToHold: SamplingRate?

  public init(
    day: Int64, rows: Int, origin: String, rate: SamplingRate, otherRows: Int,
    rateToHold: SamplingRate?
  ) {
    self.day = day
    self.rows = rows
    self.origin = origin
    self.rate = rate
    self.otherRows = otherRows
    self.rateToHold = rateToHold
  }
}

/// What only the server knows, which the status tool answers: what no finding holds as work, or what keeps a
/// finding from moving on.
public enum StatusLine: Equatable, Sendable {
  /// Reports have waited to be read since `oldestAt`, past `backlogStaleAfter`.
  case reportsWaiting(Int, oldestAt: Timestamp)
  /// Reports whose read failed, each read again later.
  case reportsFailed(Int)
  /// Nothing ever arrived: for the service, or for a project that has none.
  case noSignal(StatusPlace)
  /// Nothing arrived for the service since `lastAt`, past `signalStaleAfter`.
  case staleSignal(StatusPlace, lastAt: Timestamp)
  /// The service sends, and no release of it became a deploy: nothing of it is verified.
  case noDeploy(StatusPlace)
  /// Production runs releases of the app that were never registered, so nothing of them is verified.
  case unregistered(StatusPlace, UnregisteredReleases)
  /// A service's errors of the last week that joined no group, any of them: each is a crash no finding can name.
  case unsymbolicated(StatusPlace, UnsymbolicatedWeek)
  /// The service has more operation names than `maxOperationNames`: those past them, `newest` the last to arrive, are
  /// counted together as `otherOperations`.
  case tooManyOperationNames(StatusPlace, newest: [String])
  /// The service stored more rows a day than `rowsPerDayBudget`: the newest such day of today and yesterday.
  case rowsPastBudget(StatusPlace, RowsPastBudget)
  /// The app's calls named as many new releases on the day as one may make unregistered (`maxNewReleasesPerDay`): each call
  /// whose own release is one more is refused until the day is over.
  case tooManyNewReleases(StatusPlace, day: Int64)
  /// Releases of the service that hold as many debug ids as one may (`maxDebugIDsPerRelease`): what else named one of them
  /// was left out, and a file that only such an id is of is in no gap.
  case tooManyDebugIDs(StatusPlace, Listed<ReleaseName>)
  /// A fix declared at `declaredAt`, past `fixStaleAfter`, that no deploy settled and none that could still watches:
  /// the decided deploys that held its commit, each with why it settled nothing.
  case unsettledFix(
    StatusPlace, finding: FindingID, commit: CommitSHA, declaredAt: Timestamp, [UnsettledFix])
  /// The project's release steps left `gaps`, or more where `isAtLeast`, which its setup item lists with their steps.
  case setupGap(StatusPlace, gaps: Int, isAtLeast: Bool)

  /// The project it is of, nil of the server's own.
  public var project: String? {
    switch self {
    case .reportsWaiting, .reportsFailed: nil
    case .noSignal(let place), .staleSignal(let place, _), .noDeploy(let place),
      .unregistered(let place, _), .unsymbolicated(let place, _),
      .tooManyOperationNames(let place, _),
      .rowsPastBudget(let place, _), .tooManyNewReleases(let place, _),
      .tooManyDebugIDs(let place, _),
      .unsettledFix(let place, _, _, _, _), .setupGap(let place, _, _):
      place.project
    }
  }
}

/// The status lines that stand now: the backlog of reports, then each project's, by slug: its services' by name, its
/// fixes by finding id, its setup.
public func standingStatus(backlog: Backlog, projects: [ProjectFacts], now: Timestamp)
  -> [StatusLine]
{
  var lines: [StatusLine] = []
  if let oldest = backlog.oldestWaitingAt, now >= oldest.adding(backlogStaleAfter) {
    lines.append(.reportsWaiting(backlog.waiting, oldestAt: oldest))
  }
  if backlog.failed > 0 {
    lines.append(.reportsFailed(backlog.failed))
  }
  for project in projects {
    let whole = StatusPlace(project: project.slug, service: nil)
    if project.services.isEmpty {
      lines.append(.noSignal(whole))
    }
    for service in project.services {
      lines += standing(
        service, at: StatusPlace(project: project.slug, service: service.name), now: now)
    }
    for fix in project.fixes
    where !isFixWatched(fix.deploys) && now >= fix.declaredAt.adding(fixStaleAfter) {
      lines.append(
        .unsettledFix(
          whole, finding: fix.finding, commit: fix.commit, declaredAt: fix.declaredAt,
          unsettledFix(fix.deploys, rule: fix.rule, declaredAt: fix.declaredAt)))
    }
    let gaps = project.setupGaps
    if gaps.count > 0 {
      lines.append(.setupGap(whole, gaps: gaps.count, isAtLeast: gaps.isAtLeast))
    }
  }
  return lines
}

private func standing(_ service: ServiceFacts, at place: StatusPlace, now: Timestamp)
  -> [StatusLine]
{
  let fullDay = service.fullOfNewReleases.map { StatusLine.tooManyNewReleases(place, day: $0) }
  // one that never sent has nothing else to say but why it may be: a day full of new releases refuses its first batch
  guard let last = service.lastBatchAt else {
    return [.noSignal(place)] + (fullDay.map { [$0] } ?? [])
  }
  var lines: [StatusLine] = []
  if now >= last.adding(signalStaleAfter) {
    lines.append(.staleSignal(place, lastAt: last))
  }
  if !service.hasDeploy {
    lines.append(.noDeploy(place))
  }
  if let releases = service.unregistered {
    lines.append(.unregistered(place, releases))
  }
  if let week = service.unsymbolicatedWeek {
    lines.append(.unsymbolicated(place, week))
  }
  if let newest = service.newestPastTheNames {
    lines.append(.tooManyOperationNames(place, newest: newest))
  }
  if let past = service.rowsByDay.lazy.compactMap(rowsPastBudget).first {
    lines.append(.rowsPastBudget(place, past))
  }
  if let fullDay {
    lines.append(fullDay)
  }
  if let releases = service.fullReleases {
    lines.append(.tooManyDebugIDs(place, releases))
  }
  return lines
}

/// What a day's rows say where they pass `rowsPerDayBudget`: nil of a day within it, and of one the rate its origin has
/// now would have held, as what mends it is done.
func rowsPastBudget(_ day: DayOfRows) -> RowsPastBudget? {
  let rows = day.origins.reduce(0) { $0 + $1.rows.all }
  guard rows > rowsPerDayBudget, let most = day.origins.first else { return nil }
  let others = rows - most.rows.sampled
  let held =
    most.rows.whole > 0
    ? SamplingRate(rawValue: min(1, Double(rowsPerDayBudget - others) / most.rows.whole)) : nil
  if let held, most.rate.rawValue <= held.rawValue { return nil }
  return RowsPastBudget(
    day: day.day, rows: rows, origin: most.service, rate: most.rate, otherRows: others,
    rateToHold: held)
}
