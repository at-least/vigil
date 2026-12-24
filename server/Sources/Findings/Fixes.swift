public import Domain

/// How a finding's fix is judged: by which count over which exposure, with the rate the finding was opened at.
public enum FixRule: Equatable, Sendable {
  /// A crash or hang group: one event is a recurrence, and `minSessions` without one verify its fix.
  case anyEvent
  /// A logged error's group, and any group's error_rate: its events, whole, over the estimated units.
  case eventRate(OpenedRate<WholeCount>)
  /// The crash rate: the crashes sampled over the sessions sampled.
  case crashRate(OpenedRate<Sampled>)
  /// An operation's failure_rate: its problems sampled over its runs sampled, each origin's at its own rate.
  case failureRate(OpenedRate<Sampled>, origins: [OriginWindow])
  /// An untracked operation: its problems, whole, over its estimated runs.
  case problemRate(OpenedRate<WholeCount>)
  /// An operation's p95, in microseconds, before the regression and as it was opened at.
  case duration(p95Before: Int64, opened: Int64)
  /// An operation's runs sampled: as the window before predicted them, and as it was opened at.
  case volume(before: Expected<Sampled>, opened: Sampled, over: VolumeBase)
}

/// What an operation's runs are compared over.
public enum VolumeBase: Equatable, Sendable {
  /// An app's: the sessions sampled of the window it was opened at.
  case sessions(Sampled)
  /// A server's: a whole day against the day before the regression, by the origins that had fallen (`fallenOrigins`).
  case wholeDay([OriginWindow])
}

/// The rate a finding was opened at, beside the rate before it, by which a fix is judged: a rise's, or that of a first
/// event or a week, of which no rate before is known.
public struct OpenedRate<Count: RateCount>: Equatable, Sendable {
  public var opened: Count
  /// What the window before predicted over `over`, without the 1 a rise's rule added: that one stands for a window too
  /// small to show an event, and over a longer window after would allow a fixed rate many. 0 of a finding no rate before
  /// was read for.
  public var unsmoothed: Expected<Count.Population>
  /// What `opened` was counted over; zero when nothing was sampled, as of problems from installs outside the sample.
  public var over: Count.Population

  init(opened: Count, over: Count.Population) {
    self.opened = opened
    unsmoothed = Expected(count: 0)
    self.over = over
  }

  init(_ risen: Risen<Count>) {
    opened = risen.after
    unsmoothed = risen.unsmoothed
    over = risen.over
  }

  /// The exposure in which `count` events show that the rate fell; none of a rate opened over nothing sampled, whose
  /// bound is zero.
  func needed(toTell count: Int) -> Double {
    guard over.amount > 0 else { return 0 }
    return over.amount * exposureThatShowsAFall(to: count, from: opened.number)
  }

  /// The most a fixed rate predicts over `window`: a fifth of the rate opened at, or the rate before where that is the
  /// higher, as a rise from a level the service always had is fixed when it is back at that level. One opened over
  /// nothing sampled is no rate, so one event is above it.
  func bound(over window: Count.Population) -> Expected<Count.Population> {
    guard over.amount > 0 else { return Expected(count: 0) }
    return Expected(
      count: max(
        Expected(opened).rescaled(from: over, to: window).count * fixedShareOfOpenedRate,
        unsmoothed.rescaled(from: over, to: window).count))
  }

  fileprivate func seen(
    _ count: Count, over window: Count.Population, sampled: Sampled, isEstimate: Bool
  ) -> RateSeen {
    let bound = bound(over: window).count
    return RateSeen(
      chanceAtItsBound: poissonTail(count.number, bound),
      isAtMostItsBound: Double(count.number) <= bound,
      over: window.amount, needed: needed(toTell: count.number), sampled: sampled,
      isEstimate: isEstimate && over.amount > 0)
  }
}

extension OpenedRate<Sampled> {
  fileprivate func seen(_ count: Sampled, over window: Sampled) -> RateSeen {
    seen(count, over: window, sampled: window, isEstimate: false)
  }
}

extension OpenedRate<WholeCount> {
  fileprivate func seen(_ count: WholeCount, over window: Counted) -> RateSeen {
    seen(count, over: window.estimated, sampled: window.sampled, isEstimate: true)
  }
}

/// A window after, read against the rate a finding was opened at.
private struct RateSeen {
  /// How likely a fixed rate shows as many events.
  var chanceAtItsBound: Double
  var isAtMostItsBound: Bool
  var over: Double
  /// What `over` must be for its count to show a fall.
  var needed: Double
  var sampled: Sampled
  /// Whether the bound was read off an estimate. Off a few sampled it may be many times off, or nothing, so it shows no
  /// recurrence under `minSessions` sampled; a count over what was sampled itself does, however few, and so does any
  /// event of a finding opened at no known rate, whose bound is zero over any window.
  var isEstimate: Bool

  func isRecurrence(unlikelierThan chance: Double) -> Bool {
    chanceAtItsBound < chance && (!isEstimate || sampled >= minSessions)
  }
}

/// `outcome` is the subject's group's, nil for another subject.
public func fixRule(of found: FindingEvidence, outcome: Outcome?) -> FixRule {
  switch found {
  case .regression(let regression, _):
    switch regression {
    case .newError(_, let events, let over), .errorReturned(_, _, let events, let over):
      guard outcome == .loggedError else { return .anyEvent }
      return .eventRate(OpenedRate(opened: events, over: over))
    case .errorRate(_, let risen):
      return .eventRate(OpenedRate(risen))
    case .crashRate(_, let risen):
      return .crashRate(OpenedRate(risen))
    case .failureRate(_, let risen, let origins):
      return .failureRate(OpenedRate(risen), origins: origins)
    case .duration(_, let p95Before, let p95After, _):
      return .duration(p95Before: p95Before, opened: p95After)
    case .volume(_, _, let after, let expected, let sessions):
      return .volume(before: expected, opened: after, over: .sessions(sessions))
    case .dailyVolume(_, _, _, _, let days):
      let fallen = fallenOrigins(days)
      let day = dayCompared(fallen, { $0.before }, in: fallen.map(\.after))
      return .volume(before: day.expected, opened: day.seen, over: .wholeDay(fallen))
    }
  case .untracked(let week):
    var exposure = week.exposure
    switch week.subject {
    case .group:
      guard outcome == .loggedError else { return .anyEvent }
    case .operation:
      // every problem is a run, so an estimate under their count is too low, and would read as a rate past 1
      if exposure.sampled > .zero {
        exposure.estimated.weight = max(exposure.estimated.weight, Double(week.events))
      }
    }
    let rate = OpenedRate(opened: WholeCount(problems: week.events), over: exposure.estimated)
    if case .group = week.subject { return .eventRate(rate) }
    return .problemRate(rate)
  }
}

/// What a deploy's window after held of a fix's subject: of a group its events, of an operation its counts, and neither
/// of a crash rate, which the window's sessions hold.
public struct SubjectSeen: Equatable, Sendable {
  public var groupEvents: WholeCount
  public var operation: OperationCounts
  /// The operation's runs by origin, those the finding was opened on among them.
  public var origins: [OriginSeen]
  /// Whether the window is a server's of a whole day its release served (`Windows.holdsAWholeDay`), which its volume is
  /// judged on alone.
  public var holdsAWholeDay: Bool

  public init(
    groupEvents: WholeCount = .zero, operation: OperationCounts = .none,
    origins: [OriginSeen] = [], holdsAWholeDay: Bool = false
  ) {
    self.groupEvents = groupEvents
    self.operation = operation
    self.origins = origins
    self.holdsAWholeDay = holdsAWholeDay
  }
}

/// A fixed finding as a deploy that brought its commit judges it.
public enum FixJudgment: Equatable, Sendable {
  case verified
  case recurred
  /// The window shows neither (`whyItVerifiesNoFix`): a later deploy judges it.
  case waiting
}

/// What a deploy that holds a finding's fix says of it at its verdict: what the finding's rule says of the window after,
/// and where that says nothing, what the deploy itself found. Its release held the fix and had the fault all the same
/// where the finding stands for this deploy's own look, its release registered late; and where its verdict finds the
/// fault again in a window that cannot judge the fix, as a regression logged on a fixed finding is on no list of work.
public func judgeFix(
  of subject: FindingSubject, evidence: FindingEvidence, outcome: Outcome?, by deploy: DeployID,
  seen: Evidence, found: [Regression], held: SubjectSeen
) -> FixJudgment {
  guard !isFound(evidence, by: deploy) else { return .recurred }
  let judgment = judgeFix(fixRule(of: evidence, outcome: outcome), seen: seen, subject: held)
  let isFoundAgain = found.contains { $0.subject.isOfTheSameFault(as: subject) }
  return judgment == .waiting && isFoundAgain ? .recurred : judgment
}

/// Whether the evidence is what the deploy's own look found.
func isFound(_ evidence: FindingEvidence, by deploy: DeployID) -> Bool {
  if case .regression(_, deploy) = evidence { true } else { false }
}

/// A crash or hang is back when it happens at all, and gone when it does not. A rate is back when its count is above its
/// bound (`OpenedRate.bound`) by more than chance, and gone when it is at most the bound in a window that shows a fall
/// from the rate opened at: what is neither tells nothing. A duration or a volume is back when its own rule would find
/// it against the window before the regression, and gone when it is told from the level opened at (`isShownFixed`).
/// Nothing is gone in a window that cannot show it gone
/// (`whyItVerifiesNoFix`). `seen` is what the deploy's decided look saw, `subject` what its window held of the fix's
/// subject.
func judgeFix(_ rule: FixRule, seen: Evidence, subject: SubjectSeen) -> FixJudgment {
  if isBack(rule, after: seen.after, subject: subject, unlikelierThan: aboveP) {
    return .recurred
  }
  let isShownGone =
    whyItVerifiesNoFix(rule, seen, subject: subject) == nil
    && isShownFixed(rule, after: seen.after, subject: subject)
  return isShownGone ? .verified : .waiting
}

/// Whether a window with no recurrence is what a fix leaves, not only less than the rule finds: one that changed
/// nothing of a regression just past its rule's edge is under it half the time, and later releases are compared with
/// the level it left.
private func isShownFixed(_ rule: FixRule, after: Exposure, subject: SubjectSeen) -> Bool {
  let operation = subject.operation
  switch rule {
  case .anyEvent:
    return true
  case .eventRate, .crashRate, .failureRate, .problemRate:
    return rateSeen(rule, after: after, subject: subject)?.isAtMostItsBound ?? false
  case .duration(let before, let opened):
    guard let p95 = operation.durations.percentile(0.95) else { return false }
    return p95 <= fixedP95(before: before, opened: opened)
  case .volume(let before, let opened, let base):
    let volume = volumeSeen(base, before: before, after: after, subject: subject)
    return showsAReturn(volume, from: opened)
  }
}

/// A volume's runs in the window that judges its fix, what they are compared over, and the same of the window it was
/// opened at: of an app its sessions sampled, of a server the runs that the day before the regression predicts. The two
/// are no one population, so each stands here as its number, a weight, for the one arithmetic both are judged by.
private struct VolumeSeen {
  var runs: Sampled
  var over: Estimated
  var opened: Estimated
  /// Of a server, what a fix that changed nothing leaves in the window, origin by origin: the one that fell may be
  /// sampled less now, and the others' runs would stand in for its own.
  var unchanged: Expected<Sampled>?
}

private func volumeSeen(
  _ base: VolumeBase, before: Expected<Sampled>, after: Exposure, subject: SubjectSeen
) -> VolumeSeen {
  switch base {
  case .sessions(let opened):
    return VolumeSeen(
      runs: subject.operation.count.sampled, over: Estimated(weight: after.units.sampled.amount),
      opened: Estimated(weight: opened.amount), unchanged: nil)
  case .wholeDay(let origins):
    let day = dayCompared(origins, { $0.before }, in: subject.origins)
    return VolumeSeen(
      runs: day.seen, over: Estimated(weight: day.expected.count),
      opened: Estimated(weight: before.count), unchanged: day.unchanged)
  }
}

/// Whether the window's runs show more than the `opened` the volume was found at, by `showsAFall`'s test from them to
/// that. A server's window stands for as many times the one opened at as what is unchanged in it does; opened at no run
/// at all, as what is predicted of it does.
private func showsAReturn(_ volume: VolumeSeen, from opened: Sampled) -> Bool {
  if let unchanged = volume.unchanged, opened > .zero {
    return showsAFall(
      to: opened.records, over: Estimated(weight: opened.amount), from: volume.runs.records,
      over: Estimated(weight: unchanged.count))
  }
  return showsAFall(
    to: opened.records, over: volume.opened, from: volume.runs.records, over: volume.over)
}

/// A failure rate against the window after, each origin's runs there at the share that origin was opened at and had
/// before (`expectedFailures`): the origins' shares of the runs move between windows, and a window that holds less of the
/// one that fails would read as a fix.
private func failuresSeen(
  _ rate: OpenedRate<Sampled>, origins: [OriginWindow], subject: SubjectSeen
) -> RateSeen {
  let runs = subject.operation
  let unchanged = subject.origins.map { expectedFailures(of: origins, { $0.after.runs }, in: $0) }
  let bound = failuresBound(origins, over: subject.origins)

  return RateSeen(
    chanceAtItsBound: poissonTail(runs.failed.records, bound),
    isAtMostItsBound: runs.failed.amount <= bound,
    // the runs of the mix opened at that an unchanged rate would fail as often in
    over: unchanged.reduce(0) { $0 + $1.count } * rate.over.amount
      / max(rate.opened.amount, 1),
    needed: rate.needed(toTell: runs.failed.records), sampled: runs.count.sampled, isEstimate: false
  )
}

/// The most failures a fixed rate leaves in `window`, `OpenedRate.bound` origin by origin.
private func failuresBound(_ origins: [OriginWindow], over window: [OriginSeen]) -> Double {
  window.reduce(0) { sum, seen in
    let unchanged = expectedFailures(of: origins, { $0.after.runs }, in: seen)
    let before = expectedFailures(of: origins, { $0.before }, in: seen)
    return sum + max(unchanged.count * fixedShareOfOpenedRate, before.count)
  }
}

/// What a volume must be compared over (`VolumeSeen.over`) for the runs `before` predicts to show that an operation is
/// back from the `opened` it had fallen to.
private func exposureThatShowsAReturn(
  to before: Expected<Sampled>, from opened: Sampled, over: Estimated
) -> Double {
  predictedRunsThatShowAReturn(from: opened.records, of: before.count) * over.amount / before.count
}

/// The runs sampled that tell a fixed p95 from the one opened at: the nearer the two, the more.
private func runsThatTellAP95(before: Int64, opened: Int64) -> Sampled {
  Double(opened) >= clearlySlowerRatio * Double(before)
    ? minOperationsForAP95 : minOperationsToTellAP95
}

/// The longest p95 a fix leaves: no slower than its rule allows, and nearer the one before than the one opened at, as a
/// ratio.
private func fixedP95(before: Int64, opened: Int64) -> Int64 {
  Int64(
    holding: min(slowerRatio * Double(before), (Double(before) * Double(opened)).squareRoot())
      .rounded(.down))
}

/// The window after against the rule's rate, nil of a rule that is judged by none.
private func rateSeen(_ rule: FixRule, after: Exposure, subject: SubjectSeen) -> RateSeen? {
  let runs = subject.operation
  return switch rule {
  case .eventRate(let rate): rate.seen(subject.groupEvents, over: after.units)
  case .crashRate(let rate): rate.seen(after.crashed.sampled, over: after.units.sampled)
  case .failureRate(let rate, let origins): failuresSeen(rate, origins: origins, subject: subject)
  case .problemRate(let rate): rate.seen(runs.problems, over: runs.count)
  case .anyEvent, .duration, .volume: nil
  }
}

private func isBack(
  _ rule: FixRule, after: Exposure, subject: SubjectSeen, unlikelierThan chance: Double
) -> Bool {
  let operation = subject.operation
  switch rule {
  case .anyEvent:
    return subject.groupEvents.problems > 0
  case .eventRate, .crashRate, .failureRate, .problemRate:
    return rateSeen(rule, after: after, subject: subject)?.isRecurrence(unlikelierThan: chance)
      ?? false
  case .duration(let p95Before, _):
    guard operation.count.sampled >= minOperationsForAP95,
      let p95 = operation.durations.percentile(0.95)
    else { return false }
    return isSlower(p95, than: p95Before)
  case .volume(let before, _, let base):
    let volume = volumeSeen(base, before: before, after: after, subject: subject)
    let isEnough =
      switch base {
      case .sessions: after.units.sampled >= minSessions
      case .wholeDay: subject.holdsAWholeDay
      }
    let expected = Expected<Estimated>(count: before.count).rescaled(
      from: volume.opened, to: volume.over)
    // out of `VolumeSeen`'s weights: what is predicted is runs sampled, as `runs` is
    return isEnough && fell(volume.runs, expected: Expected(count: expected.count))
  }
}

/// What a window holds of one thing a fix is judged on, and what it must hold.
private struct Held {
  enum Unit {
    /// The deploy's service's: an app's sessions, or a server's root operations.
    case exposure
    case runs
    /// A day the release served whole.
    case day
    /// The operation's runs in such a day.
    case runsOfTheDay
  }

  var have: Double
  var need: Double
  var unit = Unit.exposure
}

/// What a window must hold for the rule to judge its fix: `minSessions` sampled of what a rate is over, with what shows
/// its fall; of a duration what tells its p95 from the one opened at, and of a volume the sessions, or of a server the
/// whole day, that show its return.
private func held(_ rule: FixRule, after: Exposure, subject: SubjectSeen) -> [Held] {
  let sessions = after.units.sampled
  let enoughSessions = Held(have: sessions.amount, need: minSessions.amount)
  switch rule {
  case .anyEvent:
    return [enoughSessions]
  case .eventRate, .crashRate, .failureRate, .problemRate:
    guard let rate = rateSeen(rule, after: after, subject: subject) else { return [] }
    let unit: Held.Unit =
      switch rule {
      case .failureRate, .problemRate: .runs
      case .anyEvent, .eventRate, .crashRate, .duration, .volume: .exposure
      }
    return [
      Held(have: rate.sampled.amount, need: minSessions.amount, unit: unit),
      Held(have: rate.over, need: rate.needed, unit: unit),
    ]
  case .duration(let before, let opened):
    return [
      Held(
        have: subject.operation.count.sampled.amount,
        need: runsThatTellAP95(before: before, opened: opened).amount, unit: .runs)
    ]
  case .volume(let before, let opened, let base):
    let volume = volumeSeen(base, before: before, after: after, subject: subject)
    // runs that show the return already need no more than the fall would: the rest is for those that run a little under
    let isBack = showsAReturn(volume, from: opened)
    let need =
      isBack
      ? fellMinExpected / fellShare * volume.opened.amount / before.count
      : exposureThatShowsAReturn(to: before, from: opened, over: volume.opened)
    switch base {
    case .sessions:
      return [enoughSessions, Held(have: volume.over.amount, need: need)]
    case .wholeDay:
      return [
        Held(have: subject.holdsAWholeDay ? 1 : 0, need: 1, unit: .day),
        Held(have: volume.over.amount, need: need, unit: .runsOfTheDay),
      ]
    }
  }
}

/// What the window after lacks of what the rule judges a fix on, nil when it holds it.
func exposureLacking(
  _ rule: FixRule, after: Exposure, of kind: ServiceKind, subject: SubjectSeen
) -> UnsettledFix.Why? {
  guard let lacking = held(rule, after: after, subject: subject).first(where: { $0.have < $0.need })
  else { return nil }
  return switch lacking.unit {
  case .exposure: .tooFewUnits(of: kind, have: said(lacking.have), need: said(lacking.need))
  case .runs: .tooFewOperations
  case .day: .noWholeDay
  case .runsOfTheDay: .tooFewRunsInItsDay
  }
}

/// An exposure as a sentence says it: whole.
private func said(_ amount: Double) -> Int {
  Int(holding: amount.rounded(.up))
}

/// Whether a deploy's verdict is worth holding back for the fix of a finding it holds: not for one its verdict would
/// reopen or could not verify whatever comes, as the finding stands for the deploy's own look, or the window holds an
/// unsymbolicated error.
public func isWorthWaitingFor(
  fixOf evidence: FindingEvidence, outcome: Outcome?, by deploy: DeployID, after: Exposure,
  held: SubjectSeen, unsymbolicated: Unsymbolicated, elapsed: Double
) -> Bool {
  unsymbolicated.errors == 0 && !isFound(evidence, by: deploy)
    && isWorthWaitingFor(
      fixRule(of: evidence, outcome: outcome), after: after, subject: held, elapsed: elapsed)
}

/// Whether a window is worth waiting on for a fix of the rule: it does not yet hold what the fix is judged on,
/// shows no recurrence, and at its pace so far holds it by the deadline. `elapsed` is the share of the time to the
/// deadline gone by. A fix its window will never judge is left to a later deploy, and holds nothing back. Every look
/// until then asks this, so a recurrence that ends the wait is held to `roseP`, as `aboveP` at each of hundreds of
/// looks would call many a fix that worked one.
func isWorthWaitingFor(
  _ rule: FixRule, after: Exposure, subject: SubjectSeen, elapsed: Double
) -> Bool {
  let held = held(rule, after: after, subject: subject)
  return held.contains { $0.have < $0.need }
    && !isBack(rule, after: after, subject: subject, unlikelierThan: roseP)
    && held.allSatisfy { $0.have >= elapsed * $0.need }
}

/// What settles a fix of the rule, for an agent to read.
public func terms(of rule: FixRule) -> FixTerms {
  func rate<Count>(
    _ rate: OpenedRate<Count>, _ counted: FixTerms.Counted, _ window: Count.Population
  ) -> FixTerms {
    .rate(
      counted, perThousand: rate.bound(over: window).count,
      over: said(max(rate.needed(toTell: 0), minSessions.amount)))
  }
  let sampled = Sampled(records: 1_000)
  let estimated = Estimated(weight: 1_000)
  return switch rule {
  case .anyEvent: .gone
  case .eventRate(let opened): rate(opened, .eventsOverExposure, estimated)
  case .crashRate(let opened): rate(opened, .crashesOverSessionsSampled, sampled)
  case .failureRate(let opened, let origins):
    .rate(
      origins.count > 1 ? .problemsOverRunsSampledByOrigin : .problemsOverRunsSampled,
      perThousand: 1_000 * failuresBound(origins, over: origins.map(\.after))
        / max(opened.over.amount, 1),
      over: said(max(opened.needed(toTell: 0), minSessions.amount)))
  case .problemRate(let opened): rate(opened, .problemsOverRuns, estimated)
  case .duration(let before, let opened):
    .duration(
      atMost: fixedP95(before: before, opened: opened),
      past: Int64(holding: (slowerRatio * Double(before)).rounded(.down)),
      over: runsThatTellAP95(before: before, opened: opened).records)
  case .volume(let before, _, .wholeDay): .dailyVolume(runs: before.count)
  case .volume(let before, let opened, .sessions(let over)):
    .volume(
      perThousand: before.rescaled(from: over, to: sampled).count,
      over: said(
        max(
          minSessions.amount,
          // the sessions as a weight, as `VolumeSeen` has them
          exposureThatShowsAReturn(
            to: before, from: opened, over: Estimated(weight: over.amount)))))
  }
}

/// Why a window that shows no recurrence still verifies no fix, whatever its count, nil where it may: the one list of
/// the reasons, which `judgeFix` judges by and `unsettledFix` says.
func whyItVerifiesNoFix(_ rule: FixRule, _ seen: Evidence, subject: SubjectSeen)
  -> UnsettledFix.Why?
{
  if seen.unsymbolicated.errors > 0 {
    let errors = seen.unsymbolicated.errors
    return seen.unsymbolicated.missing.count == 0
      ? .pastTheDaysGroups(errors: errors) : .unsymbolicated(errors: errors)
  }
  if seen.pendingReports > 0 {
    return .pendingReports(seen.pendingReports)
  }
  return exposureLacking(rule, after: seen.after, of: seen.service.kind, subject: subject)
}

/// A fix no deploy has settled by then was likely merged under another commit, never merged, or brought by a deploy
/// that could not judge it (`UnsettledFix.Why`).
public let fixStaleAfter: Int64 = 7 * 86_400_000_000

/// Whether a deploy that holds a fix's commit still watches, and may yet settle it.
public func isFixWatched(_ deploys: [FixDeploy]) -> Bool {
  deploys.contains { if case .watching = $0.verification { true } else { false } }
}

/// The decided deploys among those that hold the commit of a fix of `rule` declared at `declaredAt`, each with why its
/// verdict settled nothing: one that judged the fix, what its window lacked, or that its count told neither; one
/// decided before the fix was declared, or before its release was registered, that it judged none. A verdict's evidence
/// keeps no count of a group or an operation, so a window is asked whether none at all would have been enough, and an
/// operation's runs are said to be the cause.
public func unsettledFix(_ deploys: [FixDeploy], rule: FixRule, declaredAt: Timestamp)
  -> [UnsettledFix]
{
  deploys.compactMap { held in
    guard case .decided(_, let evidence, _) = held.verification else { return nil }
    let judgedIt =
      evidence.lookedAt >= declaredAt && held.registeredAt.map { $0 <= evidence.lookedAt } ?? false
    let why =
      judgedIt
      ? whyItVerifiesNoFix(
        rule, evidence,
        subject: SubjectSeen(holdsAWholeDay: evidence.service == .server(.wholeDay)))
        ?? .tooCloseToTell
      : .decidedBefore
    return UnsettledFix(deploy: held.deploy, why: why)
  }
}
