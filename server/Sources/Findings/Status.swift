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
  /// Of an app, the newer of today and yesterday on which its calls named `maxNewReleasesPerDay` new releases that nobody
  /// has registered.
  public var fullOfNewReleases: Int64?
  /// Its releases that hold `maxDebugIDsPerRelease` debug ids and that a call named in the last `untrackedWeek`, the last
  /// met first, `maxNewestNames` of them at the most; nil of none.
  public var fullReleases: Listed<ReleaseName>?

  public init(
    name: String, lastBatchAt: Timestamp?, hasDeploy: Bool, unregistered: UnregisteredReleases?,
    unsymbolicatedWeek: UnsymbolicatedWeek?, newestPastTheNames: [String]?,
    fullOfNewReleases: Int64?, fullReleases: Listed<ReleaseName>?
  ) {
    self.name = name
    self.lastBatchAt = lastBatchAt
    self.hasDeploy = hasDeploy
    self.unregistered = unregistered
    self.unsymbolicatedWeek = unsymbolicatedWeek
    self.newestPastTheNames = newestPastTheNames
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
  /// Those of today and yesterday that did not store everything, the newer first.
  public var fullDays: [FullDayFacts]

  public init(
    slug: String, services: [ServiceFacts], fixes: [FixFacts],
    setupGaps: (count: Int, isAtLeast: Bool), fullDays: [FullDayFacts]
  ) {
    self.slug = slug
    self.services = services
    self.fixes = fixes
    self.setupGaps = setupGaps
    self.fullDays = fullDays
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

/// A project's day that did not store everything, with what each of its services stored.
public struct FullDayFacts: Equatable, Sendable {
  public var day: ProjectDay
  public var services: [ServiceDay]

  public init(day: ProjectDay, services: [ServiceDay]) {
    self.day = day
    self.services = services
  }
}

/// Which of a project's two bounds a day comes nearer to.
public enum DayBound: Equatable, Sendable {
  case rows, bytes

  /// What a project stores of it in a day.
  public var most: Int {
    switch self {
    case .rows: rowsPerProjectDay
    case .bytes: bytesPerProjectDay
    }
  }

  func portion(of use: DayUse) -> Portion {
    switch self {
    case .rows: use.rows
    case .bytes: use.bytes
    }
  }
}

/// A day that did not store everything that a project's services sent, what filled it and what would have held it.
public struct FullDay: Equatable, Sendable {
  public var day: Int64
  public var problemsAloneSince: Timestamp
  public var countsAloneSince: Timestamp?
  /// The bound that the day is fuller of, and what it stored of it.
  public var bound: DayBound
  public var stored: Int
  /// The service that sent the most of that, and how much.
  public var service: String
  public var servicesOwn: Int
  /// The service whose rate sampled the most of it, and its rate now.
  public var origin: String
  public var rate: SamplingRate
  /// The rate of `origin` that holds a day of the same pace in `shareForEverything`; nil where none does, as what comes
  /// whatever that rate is passes it alone.
  public var rateToHold: SamplingRate?

  public init(
    day: Int64, problemsAloneSince: Timestamp, countsAloneSince: Timestamp?, bound: DayBound,
    stored: Int, service: String, servicesOwn: Int, origin: String, rate: SamplingRate,
    rateToHold: SamplingRate?
  ) {
    self.day = day
    self.problemsAloneSince = problemsAloneSince
    self.countsAloneSince = countsAloneSince
    self.bound = bound
    self.stored = stored
    self.service = service
    self.servicesOwn = servicesOwn
    self.origin = origin
    self.rate = rate
    self.rateToHold = rateToHold
  }

  /// Whether the rate that `origin` has now holds a day as full.
  public var isMended: Bool { rateToHold.map { rate.rawValue <= $0.rawValue } ?? false }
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
  /// The project's day did not store all that came: today, until it is over, or else yesterday, until the rate is one that
  /// would have held it.
  case dayFull(StatusPlace, FullDay)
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
      .dayFull(let place, _), .tooManyNewReleases(let place, _),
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
    // what a day did not store is missing all day, whatever mends the next
    if let full = project.fullDays.lazy.compactMap({ fullDay($0, now: now) }).first(where: {
      $0.day == now.day || !$0.isMended
    }) {
      lines.append(.dayFull(whole, full))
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
  if let fullDay {
    lines.append(fullDay)
  }
  if let releases = service.fullReleases {
    lines.append(.tooManyDebugIDs(place, releases))
  }
  return lines
}

/// What a full day says: nil of one that stored everything.
func fullDay(_ facts: FullDayFacts, now: Timestamp) -> FullDay? {
  let day = facts.day
  guard let since = day.problemsAloneSince else { return nil }
  let bound: DayBound =
    Double(day.rows) / Double(rowsPerProjectDay) >= Double(day.bytes) / Double(bytesPerProjectDay)
    ? .rows : .bytes
  /// What each service of the name that `name` gives stored, and of those the one of the most.
  func most(by name: (ServiceDay) -> String, _ amount: (Portion) -> Int) -> (
    name: String, use: DayUse
  )? {
    var uses: [(name: String, use: DayUse)] = []
    for one in facts.services {
      if let held = uses.firstIndex(where: { $0.name == name(one) }) {
        uses[held].use = uses[held].use + one.use
      } else {
        uses.append((name(one), one.use))
      }
    }
    return uses.max {
      let (a, b) = (amount(bound.portion(of: $0.use)), amount(bound.portion(of: $1.use)))
      return (a, $1.name) < (b, $0.name)
    }
  }
  guard let sender = most(by: \.service, \.all), let origin = most(by: \.origin, \.sampled),
    let rate = facts.services.first(where: { $0.origin == origin.name })?.rate
  else { return nil }
  let all = facts.services.reduce(DayUse.none) { $0 + $1.use }
  let rates = [DayBound.rows, .bytes].map {
    rateToHold($0.portion(of: origin.use), among: $0.portion(of: all), of: $0, day, now: now)
  }
  return FullDay(
    day: day.day, problemsAloneSince: since, countsAloneSince: day.countsAloneSince, bound: bound,
    stored: bound == .rows ? day.rows : day.bytes, service: sender.name,
    servicesOwn: bound.portion(of: sender.use).all, origin: origin.name, rate: rate,
    rateToHold: rates.contains(nil)
      ? nil : rates.compactMap(\.self).min { $0.rawValue < $1.rawValue })
}

/// The rate at which what `origin`'s rate sampled, beside the rest of `all`, takes `shareForEverything` of the bound in a
/// whole day: what is sampled came until the day stored problems alone, and what comes whatever the rate until it
/// stored counts alone, so each is taken to go on for the day at the pace that it had until then.
private func rateToHold(
  _ origin: Portion, among all: Portion, of bound: DayBound, _ day: ProjectDay, now: Timestamp
) -> SamplingRate? {
  let length: Int64 = 86_400_000_000
  /// How much longer than until `end` the day is. One that was full within its first second had a pace of a second.
  func pace(until end: Timestamp) -> Double {
    Double(length) / Double(max(1_000_000, end.rawValue - day.day * length))
  }
  let end = min(now, Timestamp(rawValue: (day.day + 1) * length))
  let sampled = origin.whole * pace(until: day.problemsAloneSince ?? end)
  let others = Double(all.all - origin.sampled) * pace(until: day.countsAloneSince ?? end)
  let room = Double(bound.most) * shareForEverything - others
  guard room > 0 else { return nil }
  // nothing of it is sampled: any rate holds it
  guard sampled > 0 else { return .whole }
  return SamplingRate(rawValue: min(1, room / sampled))
}
