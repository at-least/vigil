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
  /// Of some releases of the service no gap was read, so files of theirs that are missing are in no setup item.
  public var areReleasesUnread: Bool
  /// When the newest of them is as old as `untrackedWeek`.
  public var endsAt: Timestamp

  /// The `errors`, the last of them in `lastMinute`.
  public init(
    errors: Int, missing: LackedFiles, awaited: Int, lastMinute: Int64, newestUnreadable: ReportID?,
    areReleasesUnread: Bool
  ) {
    self.errors = errors
    self.missing = missing
    self.awaited = awaited
    self.newestUnreadable = newestUnreadable
    self.areReleasesUnread = areReleasesUnread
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
  /// The newer of today and yesterday that made `maxNewGroupsPerDay` groups.
  public var fullOfNewGroups: Int64?
  /// Those of today and yesterday that did not store everything, the newer first.
  public var fullDays: [FullDayFacts]

  public init(
    slug: String, services: [ServiceFacts], fixes: [FixFacts],
    setupGaps: (count: Int, isAtLeast: Bool), fullOfNewGroups: Int64?, fullDays: [FullDayFacts]
  ) {
    self.slug = slug
    self.services = services
    self.fixes = fixes
    self.setupGaps = setupGaps
    self.fullOfNewGroups = fullOfNewGroups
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

/// A project's day that did not store everything, with what each of its services sent.
public struct FullDayFacts: Equatable, Sendable {
  public var day: ProjectDay
  public var services: [ServiceDay]

  public init(day: ProjectDay, services: [ServiceDay]) {
    self.day = day
    self.services = services
  }
}

/// A day that did not store everything that a project's services sent, and what filled it.
public struct FullDay: Equatable, Sendable {
  /// What it stored, less the bodies that the worker has dropped since.
  public var day: ProjectDay
  public var problemsAloneSince: Timestamp
  /// It holds less than the bound that it reached: bodies filled it that the worker has dropped since.
  public var isOfDroppedBodies: Bool
  /// The service that sent the most rows, where the rows reached the bound; nil where the bytes alone did.
  public var ofRows: FullDaySender?
  /// The service that sent the most bytes, where the bytes reached the bound, those of dropped bodies too.
  public var ofBytes: FullDaySender?

  public init(
    day: ProjectDay, problemsAloneSince: Timestamp, isOfDroppedBodies: Bool,
    ofRows: FullDaySender?, ofBytes: FullDaySender?
  ) {
    self.day = day
    self.problemsAloneSince = problemsAloneSince
    self.isOfDroppedBodies = isOfDroppedBodies
    self.ofRows = ofRows
    self.ofBytes = ofBytes
  }
}

/// What a service sent of a full day.
public struct FullDaySender: Equatable, Sendable {
  public var service: String
  public var use: DayUse
  /// The service whose rate sampled the most of it, nil where nothing of it was sampled.
  public var origin: Origin?

  public struct Origin: Equatable, Sendable {
    public var service: String
    /// Its rate now.
    public var rate: SamplingRate

    public init(service: String, rate: SamplingRate) {
      self.service = service
      self.rate = rate
    }
  }

  public init(service: String, use: DayUse, origin: Origin?) {
    self.service = service
    self.use = use
    self.origin = origin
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
  /// The project's day did not store all that came: today or else yesterday.
  case dayFull(StatusPlace, FullDay)
  /// What came to the project on the day made as many new groups as one may (`maxNewGroupsPerDay`): an error whose group would
  /// be one more is in none.
  case tooManyNewGroups(StatusPlace, day: Int64)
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
      .dayFull(let place, _), .tooManyNewGroups(let place, _), .tooManyNewReleases(let place, _),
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
    if let full = project.fullDays.lazy.compactMap(fullDay).first {
      lines.append(.dayFull(whole, full))
    }
    if let day = project.fullOfNewGroups {
      lines.append(.tooManyNewGroups(whole, day: day))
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
func fullDay(_ facts: FullDayFacts) -> FullDay? {
  let day = facts.day
  guard let since = day.problemsAloneSince else { return nil }
  /// The service that sent the most of `portion`, the first by name of two alike.
  func most(_ portion: KeyPath<DayUse, Portion>) -> FullDaySender? {
    let names = Set(facts.services.map(\.service)).sorted()
    let senders = names.map { name in
      let rows = facts.services.filter { $0.service == name }
      let origin = rows.filter { $0.use[keyPath: portion].sampled > 0 }.max {
        $0.use[keyPath: portion].sampled < $1.use[keyPath: portion].sampled
      }
      return FullDaySender(
        service: name, use: rows.reduce(.none) { $0 + $1.use },
        origin: origin.map { FullDaySender.Origin(service: $0.origin, rate: $0.rate) })
    }
    return senders.max {
      ($0.use[keyPath: portion].all, $1.service) < ($1.use[keyPath: portion].all, $0.service)
    }
  }
  let bound = day.countsAloneSince == nil ? shareForEverything : 1
  let isOfDroppedBodies = day.used < bound
  return FullDay(
    day: day, problemsAloneSince: since, isOfDroppedBodies: isOfDroppedBodies,
    ofRows: day.usedRows >= bound ? most(\.rows) : nil,
    ofBytes: day.usedBytes >= bound || isOfDroppedBodies ? most(\.bytes) : nil)
}
