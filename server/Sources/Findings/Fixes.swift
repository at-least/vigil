public import Domain

/// How a finding's fix is judged: by which count over which exposure, with the rate the finding was opened at.
public enum FixRule: Equatable, Sendable {
  /// A crash or hang group: one event is a recurrence, and `minSessions` without one verify its fix.
  case anyEvent
  /// A logged error's group, and any group's error_rate: its events, whole, over the estimated sessions.
  case eventRate(OpenedRate<Estimated>)
  /// The crash rate: the crashes sampled over the sessions sampled.
  case crashRate(OpenedRate<Sampled>)
  /// An operation's failure_rate: its problems sampled over its runs sampled.
  case failureRate(OpenedRate<Sampled>)
  /// An untracked operation: its problems, whole, over its estimated runs.
  case problemRate(OpenedRate<Estimated>)
  /// An operation's p95, in microseconds, before the regression and as it was opened at.
  case duration(p95Before: Int, opened: Int)
  /// An operation's runs sampled over `sessions`: as the window before predicted them, and as it was opened at.
  case volume(before: Expected<Sampled>, opened: Int, sessions: Sampled)
}

/// The rate a finding was opened at, beside the rate before it.
public struct OpenedRate<Population: Exposed>: Equatable, Sendable {
  public var opened: Int
  /// What the window before predicted over `exposure`; 0 of a finding no rate before was read for.
  public var before: Expected<Population>
  /// What `opened` was counted over; zero when nothing was sampled, as of problems from installs outside the sample.
  public var exposure: Population

  init(opened: Int, before: Double, exposure: Population) {
    self.opened = opened
    self.before = Expected(count: before)
    self.exposure = exposure
  }

  /// A regression's, its rate before without the 1 its rule added: that one stands for a window too small to show an
  /// event, and over a longer window after would allow a fixed rate many.
  init(_ found: Regression, over exposure: Population) {
    self.init(opened: found.after, before: found.unsmoothed, exposure: exposure)
  }

  /// The exposure in which `count` events show that the rate fell; none of a rate opened over nothing sampled, whose
  /// bound is zero.
  func needed(toTell count: Int) -> Double {
    guard exposure.amount > 0 else { return 0 }
    return exposure.amount * exposureThatShowsAFall(to: count, from: opened)
  }

  /// The most a fixed rate predicts over `window`: a fifth of the rate opened at, or the rate before where that is the
  /// higher, as a rise from a level the service always had is fixed when it is back at that level. One opened over
  /// nothing sampled is no rate, so one event is above it.
  func bound(over window: Population) -> Expected<Population> {
    guard exposure.amount > 0 else { return Expected(count: 0) }
    return Expected(
      count: max(
        Expected<Population>(count: Double(opened)).rescaled(from: exposure, to: window).count
          * fixedShareOfOpenedRate,
        before.rescaled(from: exposure, to: window).count))
  }

  fileprivate func seen(_ count: Int, over window: Population, sampled: Sampled, isEstimate: Bool)
    -> RateSeen
  {
    let bound = bound(over: window).count
    return RateSeen(
      chanceAtItsBound: poissonTail(count, bound), isAtMostItsBound: Double(count) <= bound,
      over: window.amount, needed: needed(toTell: count), sampled: sampled,
      isEstimate: isEstimate && exposure.amount > 0)
  }
}

extension OpenedRate<Sampled> {
  fileprivate func seen(_ count: Sampled, over window: Sampled) -> RateSeen {
    seen(count.records, over: window, sampled: window, isEstimate: false)
  }
}

extension OpenedRate<Estimated> {
  fileprivate func seen(_ count: WholeCount, over window: Counted) -> RateSeen {
    seen(count.problems, over: window.estimated, sampled: window.sampled, isEstimate: true)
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
    switch regression.subject {
    case .crashRate:
      return .crashRate(OpenedRate(regression, over: regression.exposure.sampled))
    case .group(_, let rule):
      guard rule == .errorRate || outcome == .loggedError else { return .anyEvent }
      return .eventRate(OpenedRate(regression, over: regression.exposure.estimated))
    case .operation(_, _, .duration):
      return .duration(p95Before: regression.before, opened: regression.after)
    case .operation(_, _, .volume):
      return .volume(
        before: Expected(count: regression.expected), opened: regression.after,
        sessions: regression.exposure.sampled)
    case .operation(_, _, .failureRate), .operation(_, _, .untracked):
      return .failureRate(OpenedRate(regression, over: regression.exposure.sampled))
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
    let rate = OpenedRate(opened: week.events, before: 0, exposure: exposure.estimated)
    if case .group = week.subject { return .eventRate(rate) }
    return .problemRate(rate)
  }
}

/// What a deploy's window after held of a fix's subject: of a group its events, of an operation its counts, and neither
/// of a crash rate, which the window's sessions hold.
public struct SubjectSeen: Equatable, Sendable {
  public var groupEvents: WholeCount
  public var operation: OperationCounts

  public init(
    groupEvents: WholeCount = WholeCount(problems: 0), operation: OperationCounts = .none
  ) {
    self.groupEvents = groupEvents
    self.operation = operation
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
  seen: Evidence, held: SubjectSeen
) -> FixJudgment {
  guard !isFound(evidence, by: deploy) else { return .recurred }
  let judgment = judgeFix(fixRule(of: evidence, outcome: outcome), seen: seen, subject: held)
  let isFoundAgain = seen.regressions.contains { $0.subject.isOfTheSameFault(as: subject) }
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
  case .volume(_, let opened, let over):
    return showsAFall(
      to: opened, over: over, from: operation.count.sampled.records, over: after.sessions.sampled)
  }
}

/// The sessions in which the runs `before` predicts show that an operation is back from the `opened` it had fallen to.
private func sessionsThatShowAReturn(
  to before: Expected<Sampled>, from opened: Int, over: Sampled
) -> Double {
  predictedRunsThatShowAReturn(from: opened, of: before.count) * over.amount / before.count
}

/// The runs sampled that tell a fixed p95 from the one opened at: the nearer the two, the more.
private func runsThatTellAP95(before: Int, opened: Int) -> Sampled {
  Double(opened) >= clearlySlowerRatio * Double(before)
    ? minOperationsForAP95 : minOperationsToTellAP95
}

/// The longest p95 a fix leaves: no slower than its rule allows, and nearer the one before than the one opened at, as a
/// ratio.
private func fixedP95(before: Int, opened: Int) -> Int64 {
  Int64(min(slowerRatio * Double(before), (Double(before) * Double(opened)).squareRoot()))
}

/// The window after against the rule's rate, nil of a rule that is judged by none.
private func rateSeen(_ rule: FixRule, after: Exposure, subject: SubjectSeen) -> RateSeen? {
  let runs = subject.operation
  return switch rule {
  case .eventRate(let rate): rate.seen(subject.groupEvents, over: after.sessions)
  case .crashRate(let rate): rate.seen(after.crashed.sampled, over: after.sessions.sampled)
  case .failureRate(let rate): rate.seen(runs.failed, over: runs.count.sampled)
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
    return isSlower(p95, than: Int64(p95Before))
  case .volume(let before, _, let over):
    let sessions = after.sessions.sampled
    return sessions >= minSessions
      && fell(operation.count.sampled, expected: before.rescaled(from: over, to: sessions))
  }
}

/// What a window holds of one thing a fix is judged on, and what it must hold.
private struct Held {
  var have: Double
  var need: Double
  /// Of the operation's runs, not the sessions.
  var isOfRuns = false
}

/// What a window must hold for the rule to judge its fix: `minSessions` sampled of what a rate is over, with what shows
/// its fall; of a duration what tells its p95 from the one opened at, and of a volume the sessions that show its return.
private func held(_ rule: FixRule, after: Exposure, subject: SubjectSeen) -> [Held] {
  let sessions = after.sessions.sampled
  let enoughSessions = Held(have: sessions.amount, need: minSessions.amount)
  switch rule {
  case .anyEvent:
    return [enoughSessions]
  case .eventRate, .crashRate, .failureRate, .problemRate:
    guard let rate = rateSeen(rule, after: after, subject: subject) else { return [] }
    let isOfRuns =
      switch rule {
      case .failureRate, .problemRate: true
      case .anyEvent, .eventRate, .crashRate, .duration, .volume: false
      }
    return [
      Held(have: rate.sampled.amount, need: minSessions.amount, isOfRuns: isOfRuns),
      Held(have: rate.over, need: rate.needed, isOfRuns: isOfRuns),
    ]
  case .duration(let before, let opened):
    return [
      Held(
        have: subject.operation.count.sampled.amount,
        need: runsThatTellAP95(before: before, opened: opened).amount, isOfRuns: true)
    ]
  case .volume(let before, let opened, let over):
    // runs that show the return already need no more than the fall would: the rest is for those that run a little under
    let isBack = showsAFall(
      to: opened, over: over, from: subject.operation.count.sampled.records, over: sessions)
    return [
      enoughSessions,
      Held(
        have: sessions.amount,
        need: isBack
          ? fellMinExpected / fellShare * over.amount / before.count
          : sessionsThatShowAReturn(to: before, from: opened, over: over)),
    ]
  }
}

/// What the window after lacks of what the rule judges a fix on, nil when it holds it.
func exposureLacking(_ rule: FixRule, after: Exposure, subject: SubjectSeen) -> UnsettledFix.Why? {
  guard let lacking = held(rule, after: after, subject: subject).first(where: { $0.have < $0.need })
  else { return nil }
  return lacking.isOfRuns
    ? .tooFewOperations : .tooFewSessions(have: said(lacking.have), need: said(lacking.need))
}

/// An exposure as a sentence says it: whole, and held where a weight no rate gives would be past an Int.
private func said(_ amount: Double) -> Int {
  Int(min(amount.rounded(.up), Double(Int32.max)))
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
  func rate<Population>(
    _ rate: OpenedRate<Population>, _ counted: FixTerms.Counted, _ window: Population
  )
    -> FixTerms
  {
    .rate(
      counted, perThousand: rate.bound(over: window).count,
      over: said(max(rate.needed(toTell: 0), minSessions.amount)))
  }
  let sampled = Sampled(records: 1_000)
  let estimated = Estimated(weight: 1_000)
  return switch rule {
  case .anyEvent: .gone
  case .eventRate(let opened): rate(opened, .eventsOverSessions, estimated)
  case .crashRate(let opened): rate(opened, .crashesOverSessionsSampled, sampled)
  case .failureRate(let opened): rate(opened, .problemsOverRunsSampled, sampled)
  case .problemRate(let opened): rate(opened, .problemsOverRuns, estimated)
  case .duration(let before, let opened):
    .duration(
      atMost: fixedP95(before: before, opened: opened),
      past: Int64(slowerRatio * Double(before)),
      over: runsThatTellAP95(before: before, opened: opened).records)
  case .volume(let before, let opened, let over):
    .volume(
      perThousand: before.rescaled(from: over, to: sampled).count,
      over: said(
        max(minSessions.amount, sessionsThatShowAReturn(to: before, from: opened, over: over))))
  }
}

/// Why a window that shows no recurrence still verifies no fix, whatever its count, nil where it may: the one list of
/// the reasons, which `judgeFix` judges by and `unsettledFix` says.
func whyItVerifiesNoFix(_ rule: FixRule, _ seen: Evidence, subject: SubjectSeen)
  -> UnsettledFix.Why?
{
  if seen.unsymbolicated.errors > 0 {
    return .unsymbolicated(errors: seen.unsymbolicated.errors)
  }
  if seen.pendingReports > 0 {
    return .pendingReports(seen.pendingReports)
  }
  return exposureLacking(rule, after: seen.after, subject: subject)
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
    guard case .decided(_, let evidence) = held.verification else { return nil }
    let judgedIt =
      evidence.lookedAt >= declaredAt && held.registeredAt.map { $0 <= evidence.lookedAt } ?? false
    let why =
      judgedIt
      ? whyItVerifiesNoFix(rule, evidence, subject: SubjectSeen()) ?? .tooCloseToTell
      : .decidedBefore
    return UnsettledFix(deploy: held.deploy, why: why)
  }
}
