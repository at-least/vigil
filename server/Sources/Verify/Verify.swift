public import Domain

/// The most sessions sampled a release waits for: a crash rate this low needs no more to show a doubling.
public let maxSessionsToDecide = Sampled(records: 5_000)
/// An app reaches its users over days of review and staged rollout.
public let adoptionDeadline: Int64 = 14 * 86_400_000_000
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
  /// The groups with events in the deployed release in the window after.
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

  public init(
    service: ServiceID, before: Exposure, after: Exposure, groups: [GroupCount],
    operations: [OperationWindow] = [], pendingReports: Int = 0,
    unsymbolicated: Unsymbolicated = .none, aFixNeedsMore: Bool = false
  ) {
    self.service = service
    self.before = before
    self.after = after
    self.groups = groups
    self.operations = operations
    self.pendingReports = pendingReports
    self.unsymbolicated = unsymbolicated
    self.aFixNeedsMore = aFixNeedsMore
  }
}

/// What one look of a verification does.
public enum Look: Equatable, Sendable {
  /// Not yet due; the evidence's regressions are the new and returned errors seen so far, whose findings open at once.
  case wait(nextLookAt: Timestamp, Evidence)
  case decide(Verdict, Evidence)
}

/// When a verification decides at the latest: an app reaches its users over days of review and staged rollout.
public func deadline(deployedAt: Timestamp) -> Timestamp {
  deployedAt.adding(adoptionDeadline)
}

/// The minutes a look's windows cover: after from the deploy's minute to the look's, ending at the deadline, so a
/// look a stopped server made late reads no further back than one made on time; before as many minutes just before
/// the deploy's.
public func windowMinutes(deployedAt: Timestamp, now: Timestamp) -> (
  before: ClosedRange<Int64>, after: ClosedRange<Int64>
) {
  let first = deployedAt.minute
  let last = max(first, min(now, deadline(deployedAt: deployedAt)).minute)
  let length = last - first + 1
  return (first - length...first - 1, first...last)
}

/// The first minute any look of a deploy still watching reads: the window before of a look at its deadline.
public func earliestMinuteRead(deployedAt: Timestamp) -> Int64 {
  windowMinutes(deployedAt: deployedAt, now: deadline(deployedAt: deployedAt)).before.lowerBound
}

/// When a deploy's verification first looks: an hour after it, as at the deploy its release has three sessions.
public func firstLook(deployedAt: Timestamp) -> Timestamp {
  deployedAt.adding(lookEvery)
}

/// Whether a look may decide a deploy that is no baseline: its release has `sessionsToDecide` sessions and every report
/// of its window is read, as a verdict before that would pass a release that crashed; or it is at its deadline. Asked
/// before `Windows.operations` is read, which only such a look judges.
public func mayDecide(deployedAt: Timestamp, now: Timestamp, windows: Windows) -> Bool {
  (windows.after.sessions.sampled >= sessionsToDecide(before: windows.before)
    && windows.pendingReports == 0)
    || now >= deadline(deployedAt: deployedAt)
}

/// One look at a deploy's verification: a service's first deploy is a baseline; otherwise the release waits for
/// `sessionsToDecide` sessions or its deadline, and then the rules judge it: what they find decides it at once, and with
/// nothing found it may wait on, to its deadline at most, for what a fix it holds is judged on. A new or returned error holds at its
/// first event, so a look while waiting answers those it sees, for their findings to open before the verdict. A window
/// with unsymbolicated errors never passes: what the rules found in it stands, and where they found nothing, what
/// those errors are is still unknown.
public func look(isBaseline: Bool, deployedAt: Timestamp, now: Timestamp, windows: Windows) -> Look
{
  let need = sessionsToDecide(before: windows.before)
  func evidence(_ regressions: [Regression]) -> Evidence {
    Evidence(
      lookedAt: now, before: windows.before, after: windows.after, sessionsToDecide: need,
      regressions: regressions, unsymbolicated: windows.unsymbolicated,
      pendingReports: windows.pendingReports)
  }
  if isBaseline {
    return .decide(.inconclusive(reason: .baseline), evidence([]))
  }
  let firstEvents = windows.groups.compactMap {
    firstEventRegression($0, sessions: windows.after.sessions)
  }
  guard mayDecide(deployedAt: deployedAt, now: now, windows: windows) else {
    return .wait(nextLookAt: now.adding(lookEvery), evidence(firstEvents))
  }
  let regressions =
    firstEvents + errorRates(windows) + crashRate(windows) + operationRegressions(windows)
  if !regressions.isEmpty {
    return .decide(.regressed, evidence(regressions))
  }
  // a fix is judged at its deploy's verdict alone
  if windows.aFixNeedsMore, now < deadline(deployedAt: deployedAt) {
    return .wait(nextLookAt: now.adding(lookEvery), evidence([]))
  }
  if windows.after.sessions.sampled == .zero {
    return .decide(.inconclusive(reason: .noData), evidence([]))
  }
  if windows.after.sessions.sampled >= need {
    guard windows.before.sessions.sampled >= minSessions else {
      return .decide(.inconclusive(reason: .tooFewBefore), evidence([]))
    }
    let verdict: Verdict =
      windows.unsymbolicated.errors == 0 ? .pass : .inconclusive(reason: .unsymbolicated)
    return .decide(verdict, evidence([]))
  }
  return .decide(.inconclusive(reason: .deadline), evidence([]))
}

/// new_error and error_returned hold at a group's first event, so each look may decide on them.
func firstEventRegression(_ group: GroupCount, sessions: Counted) -> Regression? {
  guard group.after.problems > 0 else { return nil }
  if group.wasVerified {
    return Regression(
      subject: .group(id: group.group, rule: .errorReturned), before: group.before.problems,
      after: group.after.problems, expected: 0, unsmoothed: 0, exposure: sessions)
  }
  if group.isNew {
    return Regression(
      subject: .group(id: group.group, rule: .newError), before: 0, after: group.after.problems,
      expected: 0, unsmoothed: 0, exposure: sessions)
  }
  return nil
}

/// A group's count rose over what its count before predicts over the estimated sessions: its count is whole, as every
/// problem is sent, so its exposure is the whole's estimate (6.3).
func errorRates(_ windows: Windows) -> [Regression] {
  guard windows.before.sessions.sampled > .zero, windows.after.sessions.sampled > .zero else {
    return []
  }
  return windows.groups.compactMap { group in
    guard !group.isNew, !group.wasVerified else { return nil }
    let expected = smoothedExpectation(
      events: group.before, before: windows.before.sessions.estimated,
      after: windows.after.sessions.estimated)
    guard rose(group.after, expected: expected) else { return nil }
    return Regression(
      subject: .group(id: group.group, rule: .errorRate), before: group.before.problems,
      after: group.after.problems, expected: expected.count,
      unsmoothed: Expected<Estimated>(count: Double(group.before.problems)).rescaled(
        from: windows.before.sessions.estimated, to: windows.after.sessions.estimated
      ).count, exposure: windows.after.sessions)
  }
}

/// Crashed sessions rose over the window before's smoothed rate, with `minSessions` on each side: the sampled
/// installs' sessions and their crashes, one population (6.3).
func crashRate(_ windows: Windows) -> [Regression] {
  let before = windows.before
  let after = windows.after
  guard before.sessions.sampled >= minSessions, after.sessions.sampled >= minSessions else {
    return []
  }
  let expected = smoothedExpectation(
    crashed: before.crashed.sampled, before: before.sessions.sampled, after: after.sessions.sampled)
  guard rose(after.crashed.sampled, expected: expected) else { return [] }
  return [
    Regression(
      subject: .crashRate(service: windows.service), before: before.crashed.sampled.records,
      after: after.crashed.sampled.records, expected: expected.count,
      unsmoothed: Expected<Sampled>(count: before.crashed.sampled.amount).rescaled(
        from: before.sessions.sampled, to: after.sessions.sampled
      ).count, exposure: after.sessions)
  ]
}

/// The sessions in which a doubled crash rate would show `roseMinCount` crashes, held between `minSessions` and
/// `maxSessionsToDecide`; `minSessions` when the window before has too few to give a rate.
public func sessionsToDecide(before: Exposure) -> Sampled {
  guard before.sessions.sampled >= minSessions else { return minSessions }
  let rate = smoothedRate(crashed: before.crashed.sampled, of: before.sessions.sampled)
  let sessions = (Double(roseMinCount) / (roseRatio * rate)).rounded(.up)
  let held = Int(min(sessions, Double(maxSessionsToDecide.records)))
  return min(max(minSessions, Sampled(records: held)), maxSessionsToDecide)
}
