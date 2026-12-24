public import Domain

/// The most sessions sampled a release waits for: a crash rate this low needs no more to show a doubling.
public let maxSessionsToDecide = Sampled(records: 5_000)
/// An app reaches its users over days of review and staged rollout.
public let adoptionDeadline: Int64 = 14 * 86_400_000_000
/// A server's window after a deploy: one day's cycle of its traffic. A guess, measured on no server.
public let serverWindow: Int64 = 24 * 3_600_000_000
/// The root operations sampled a server's verdict needs on each side. A guess, measured on no server.
public let minRoots = Sampled(records: 1_000)
/// The most of a deploy's window the status compares with as much before it, read at each call: a day's cycle of the
/// traffic, where an app's whole window is `adoptionDeadline` of every operation's minutes. A guess, measured on no app.
public let comparedWindow: Int64 = 24 * 3_600_000_000
/// A verification looks this often until it decides.
public let lookEvery: Int64 = 3_600_000_000

/// One group's events in both windows.
public struct GroupCount: Equatable, Sendable {
  public var group: GroupID
  /// The group's first production report is in the deployed release.
  public var isNew: Bool
  /// A finding of the group was verified: an event of it now is error_returned.
  public var wasVerified: Bool
  /// Its events in the service's other releases in the window before.
  public var before: WholeCount
  /// Its events in the deployed release in the window after.
  public var after: WholeCount

  public init(
    group: GroupID, isNew: Bool, wasVerified: Bool, before: WholeCount, after: WholeCount
  ) {
    self.group = group
    self.isNew = isNew
    self.wasVerified = wasVerified
    self.before = before
    self.after = after
  }
}

/// What the windows of one look held.
public struct Windows: Equatable, Sendable {
  /// The deployed release's service, whose other releases the window before reads.
  public var service: ServiceID
  public var before: Exposure
  public var after: Exposure
  /// The groups with events in the deployed release in the window after that a rule may find something of.
  public var groups: [GroupCount]
  /// The service's operations with a run in either window, read for a verdict alone.
  public var operations: [OperationWindow]
  /// The deployed release's production reports in the window after that are still to be read (waiting, or their read
  /// failed and is due again): their crashes are not yet in the counts.
  public var pendingReports: Int
  /// The deployed release's errors in the window after that made no group.
  public var unsymbolicated: Unsymbolicated
  /// A fix the release holds cannot be judged on the window so far, and can be on what it will hold.
  public var aFixNeedsMore: Bool
  /// Of a server: the window is a whole day (`WatchedDeploy.isWholeDay`) that the deployed release served
  /// (`servedTheDay`).
  public var holdsAWholeDay: Bool

  public init(
    service: ServiceID, before: Exposure, after: Exposure, groups: [GroupCount],
    operations: [OperationWindow] = [], pendingReports: Int = 0,
    unsymbolicated: Unsymbolicated = .none, aFixNeedsMore: Bool = false,
    holdsAWholeDay: Bool = false
  ) {
    self.service = service
    self.before = before
    self.after = after
    self.groups = groups
    self.operations = operations
    self.pendingReports = pendingReports
    self.unsymbolicated = unsymbolicated
    self.aFixNeedsMore = aFixNeedsMore
    self.holdsAWholeDay = holdsAWholeDay
  }
}

/// What one look of a verification does.
public enum Look: Equatable, Sendable {
  /// Not yet due; `found` are the new and returned errors seen so far, whose findings open at once.
  case wait(nextLookAt: Timestamp, Evidence, found: [Regression])
  case decide(Verdict, Evidence, found: [Regression])
}

extension WatchedDeploy {
  /// When its window after ends, and it decides at the latest: an app reaches its users over days of review and staged
  /// rollout; a deploy step replaces a server's release on every instance within minutes, so a day's cycle of its
  /// traffic is enough, and the next deploy ends the window there, as the release then serves no more.
  public var windowEnd: Timestamp {
    switch kind {
    case .app: at.adding(adoptionDeadline)
    case .server: min(at.adding(serverWindow), replacedAt ?? at.adding(serverWindow))
    }
  }

  /// When the look after one at `now` is: an hour later, and a server's at its window's end at the latest, as its verdict
  /// comes there.
  func nextLook(after now: Timestamp) -> Timestamp {
    let hourly = now.adding(lookEvery)
    return switch kind {
    case .app: hourly
    case .server: min(hourly, windowEnd)
    }
  }

  /// Whether the window at `now` holds each hour of a day once, which a server's volume is judged on alone: its night
  /// and its day differ by more than half.
  public func isWholeDay(at now: Timestamp) -> Bool {
    min(now, windowEnd) >= at.adding(serverWindow)
  }

  /// The minutes a look's windows cover: after from the deploy's minute to the look's, ending at the window's end, so a
  /// look a stopped vigil made late reads no further back than one made on time; before as many minutes just before
  /// the deploy's.
  public func windowMinutes(at now: Timestamp) -> (
    before: ClosedRange<Int64>, after: ClosedRange<Int64>
  ) {
    let first = at.minute
    let last = max(first, min(now, windowEnd).minute)
    let length = last - first + 1
    return (first - length...first - 1, first...last)
  }

  /// The minutes the status compares: the last of its window after at `now`, `comparedWindow` at most, and as many just
  /// before the deploy.
  public func comparedMinutes(at now: Timestamp) -> (
    before: ClosedRange<Int64>, after: ClosedRange<Int64>
  ) {
    let after = windowMinutes(at: now).after
    let length = min(Int64(after.count), comparedWindow.floorDivided(by: 60_000_000))
    let last = after.upperBound
    return (after.lowerBound - length...after.lowerBound - 1, last - length + 1...last)
  }

  /// The first minute any look of it reads: the window before of a look at its window's end.
  public var earliestMinuteRead: Int64 {
    windowMinutes(at: windowEnd).before.lowerBound
  }

  /// The share of the time to its window's end gone by at `now`.
  public func elapsed(at now: Timestamp) -> Double {
    Double(now.rawValue - at.rawValue) / Double(max(1, windowEnd.rawValue - at.rawValue))
  }

  /// The units sampled in its window that decide it: of an app's, the sessions in which a doubled crash rate would show;
  /// a server sends no crash of its own.
  func unitsToDecide(before: Exposure) -> Sampled {
    switch kind {
    case .app: sessionsToDecide(before: before)
    case .server: minRoots
    }
  }
}

/// The units sampled a verdict needs on each side.
public func leastToCompare(of kind: ServiceKind) -> Sampled {
  switch kind {
  case .app: minSessions
  case .server: minRoots
  }
}

/// The most of a service's roots that its other releases answer in a day the deployed release is said to have served: the
/// minutes in which a deploy replaces them, and well under the half a volume falls by. A guess, measured on no server.
let mostServedByOthers = 0.1

/// Whether the deployed release, with `own` of the `all` roots its service answered in the window, served it: one rolled
/// back, or that stands beside an older one, ran a part of the day's operations alone, and an old release coming back
/// makes no deploy that would end the window.
public func servedTheDay(_ own: Estimated, of all: Estimated) -> Bool {
  own.weight > 0 && own.weight >= (1 - mostServedByOthers) * all.weight
}

/// When a deploy's verification first looks: an hour after it, as at the deploy its release may have no more than
/// `liveInstalls` installs.
public func firstLook(deployedAt: Timestamp) -> Timestamp {
  deployedAt.adding(lookEvery)
}

/// Whether a look may decide a deploy that is no baseline: an app's release has `sessionsToDecide` sessions and every
/// report of its window is read, as a verdict before that would pass a release that crashed; or it is at its window's
/// end, where alone a server's is judged. Asked before `Windows.operations` is read, which only such a look
/// judges.
public func mayDecide(_ deploy: WatchedDeploy, now: Timestamp, windows: Windows) -> Bool {
  if now >= deploy.windowEnd { return true }
  switch deploy.kind {
  case .app:
    return windows.after.units.sampled >= deploy.unitsToDecide(before: windows.before)
      && windows.pendingReports == 0
  case .server:
    return false
  }
}

/// One look at a deploy's verification: a service's first deploy is a baseline; otherwise it waits until it may decide
/// (`mayDecide`), and then the rules judge it: what they find decides it at once, and with nothing found an app's may
/// wait on, to its window's end at most, for what a fix it holds is judged on. A new or returned error holds at its first
/// event, so a look while waiting answers those it sees, for their findings to open before the verdict. A window with
/// unsymbolicated errors never passes: what the rules found in it stands, and where they found nothing, what those
/// errors are is still unknown.
public func look(_ deploy: WatchedDeploy, now: Timestamp, windows: Windows) -> Look {
  let need = deploy.unitsToDecide(before: windows.before)
  let service: JudgedService =
    switch deploy.kind {
    case .app: .app
    case .server where now < deploy.windowEnd: .server(.windowStillOpen)
    case .server: .server(windows.holdsAWholeDay ? .wholeDay : .underADay)
    }
  let evidence = Evidence(
    service: service, lookedAt: now, before: windows.before, after: windows.after,
    unitsToDecide: need, unsymbolicated: windows.unsymbolicated,
    pendingReports: windows.pendingReports)
  if deploy.isBaseline {
    return .decide(.inconclusive(reason: .baseline), evidence, found: [])
  }
  let firstEvents = windows.groups.compactMap {
    firstEventRegression($0, over: windows.after.units.estimated)
  }
  guard mayDecide(deploy, now: now, windows: windows) else {
    return .wait(nextLookAt: deploy.nextLook(after: now), evidence, found: firstEvents)
  }
  let crashes: [Regression] =
    switch deploy.kind {
    case .app: crashRate(windows)
    // it sends no crash, and its units are root operations and no sessions
    case .server: []
    }
  let regressions =
    firstEvents + errorRates(windows) + crashes + operationRegressions(windows, of: deploy.kind)
  if !regressions.isEmpty {
    return .decide(.regressed, evidence, found: regressions)
  }
  // a fix is judged at its deploy's verdict alone
  if windows.aFixNeedsMore, now < deploy.windowEnd {
    return .wait(nextLookAt: deploy.nextLook(after: now), evidence, found: [])
  }
  if windows.after.units.sampled == .zero {
    return .decide(.inconclusive(reason: .noData), evidence, found: [])
  }
  if windows.after.units.sampled >= need {
    guard windows.before.units.sampled >= leastToCompare(of: deploy.kind) else {
      return .decide(.inconclusive(reason: .tooFewBefore), evidence, found: [])
    }
    let verdict: Verdict =
      windows.unsymbolicated.errors == 0 ? .pass : .inconclusive(reason: .unsymbolicated)
    return .decide(verdict, evidence, found: [])
  }
  return .decide(.inconclusive(reason: .deadline), evidence, found: [])
}

/// The most subjects without a finding that one rule's looks at a deploy open findings of, less those the rule found that
/// have one already: an app's key is enough to make any number of groups, and of operations up to `maxOperationNames`. It
/// bounds no finding that follows one on its subject, as of an error that came back after its fix was verified: each deploy
/// opens one at the most for a finding that an agent closed, so a stranger gets no more of them than agents closed. A
/// guess, measured on no app: more than an agent works through before the daily pass has come round.
public let maxNamedOfARule = 20

/// Of a rule's places, those of the groups of one kind: a stranger's logged errors, or an honest release's, take none of
/// the crashes' and hangs'.
public let maxNamedOfAGroupKind = maxNamedOfARule / 2

/// The places a rule's subjects of the kind have.
private func places(of kind: FaultKind) -> Int {
  switch kind {
  case .crashOrHang, .loggedError: maxNamedOfAGroupKind
  case .operation: maxNamedOfARule
  }
}

/// What a look knows of a regression's subject.
public struct KnownSubject: Equatable, Sendable {
  public var kind: FaultKind
  /// A finding names it.
  public var isNamed: Bool

  public init(kind: FaultKind, isNamed: Bool) {
    self.kind = kind
    self.isNamed = isNamed
  }
}

/// What a look does with what it found: each regression whose subject a finding names meets that finding, and of the
/// others those counted most get one of their own while their kind has room in their rule.
public struct Settling: Equatable, Sendable {
  /// Those that meet a finding or open one, rule by rule, those with one first, then kind by kind, the most counted first.
  public var named: [Regression]
  /// Those that open none, in the same order.
  public var leftOut: [Regression]
  /// The new errors that open none: those of `leftOut`, and those past them that the look counted alone.
  public var newErrorsLeftOut: NewErrorsLeftOut
  /// How many each rule found, of the rules that found any.
  public var counts: [RuleCount]

  /// `unread` are the new errors without a finding that the look counted and did not read.
  public init(
    _ found: [Regression], unread: NewErrorsLeftOut, subject: (Regression) -> KnownSubject
  ) {
    (named, leftOut, newErrorsLeftOut, counts) = ([], [], unread, [])
    for rule in LookRule.allCases {
      // the first of as many comes first, so a look made again opens the same
      let ofIt = found.filter { $0.rule == rule }.enumerated()
        .sorted { ($1.element.countToRankBy, $0.offset) < ($0.element.countToRankBy, $1.offset) }
        .map { (regression: $0.element, known: subject($0.element)) }
      named += ofIt.filter(\.known.isNamed).map(\.regression)
      var left = rule == .newError ? unread.count : 0
      for kind in FaultKind.allCases {
        let ofKind = ofIt.filter { $0.known.kind == kind }
        let others = ofKind.filter { !$0.known.isNamed }.map(\.regression)
        let room = max(0, places(of: kind) - (ofKind.count - others.count))
        let without = others.dropFirst(room)
        named += others.prefix(room)
        leftOut += without
        left += without.count
        switch (rule, kind) {
        case (.newError, .crashOrHang): newErrorsLeftOut.crashesAndHangs += without.count
        case (.newError, .loggedError): newErrorsLeftOut.loggedErrors += without.count
        default: break
        }
      }
      let whole = ofIt.count + (rule == .newError ? unread.count : 0)
      if whole > 0 {
        counts.append(RuleCount(rule: rule, found: whole, leftOut: left))
      }
    }
  }

  /// What a verdict stores of it.
  public var asFound: Found {
    Found(regressions: Array((named + leftOut).prefix(maxListedRegressions)), counts: counts)
  }
}

/// new_error and error_returned hold at a group's first event, so each look may decide on them.
func firstEventRegression(_ group: GroupCount, over units: Estimated) -> Regression? {
  guard group.after.problems > 0 else { return nil }
  if group.wasVerified {
    return .errorReturned(
      group: group.group, before: group.before, events: group.after, over: units)
  }
  if group.isNew {
    return .newError(group: group.group, events: group.after, over: units)
  }
  return nil
}

/// A group's count rose over what its count before predicts over the estimated units: its count is whole, as every
/// problem is sent, so its exposure is the whole's estimate (6.3).
func errorRates(_ windows: Windows) -> [Regression] {
  guard windows.before.units.sampled > .zero, windows.after.units.sampled > .zero else {
    return []
  }
  let (before, after) = (windows.before.units.estimated, windows.after.units.estimated)
  return windows.groups.compactMap { group in
    guard !group.isNew, !group.wasVerified else { return nil }
    let expected = smoothedExpectation(group.before, before: before, after: after)
    guard rose(group.after, expected: expected) else { return nil }
    return .errorRate(
      group: group.group,
      risen: Risen(
        before: group.before, after: group.after, expected: expected,
        unsmoothed: Expected(group.before).rescaled(from: before, to: after), over: after))
  }
}

/// Crashed sessions rose over the window before's smoothed rate, with `minSessions` on each side: the sampled
/// installs' sessions and their crashes, one population (6.3).
func crashRate(_ windows: Windows) -> [Regression] {
  let before = windows.before
  let after = windows.after
  guard before.units.sampled >= minSessions, after.units.sampled >= minSessions else {
    return []
  }
  let expected = smoothedExpectation(
    before.crashed.sampled, before: before.units.sampled, after: after.units.sampled)
  guard rose(after.crashed.sampled, expected: expected) else { return [] }
  return [
    .crashRate(
      service: windows.service,
      risen: Risen(
        before: before.crashed.sampled, after: after.crashed.sampled, expected: expected,
        unsmoothed: Expected(before.crashed.sampled).rescaled(
          from: before.units.sampled, to: after.units.sampled), over: after.units.sampled))
  ]
}

/// The sessions in which a doubled crash rate would show `roseMinCount` crashes, held between `minSessions` and
/// `maxSessionsToDecide`; `minSessions` when the window before has too few to give a rate.
public func sessionsToDecide(before: Exposure) -> Sampled {
  guard before.units.sampled >= minSessions else { return minSessions }
  let rate = smoothedRate(before.crashed.sampled, over: before.units.sampled)
  let sessions = (Double(roseMinCount) / (roseRatio * rate)).rounded(.up)
  return min(max(minSessions, Sampled(records: Int(holding: sessions))), maxSessionsToDecide)
}
