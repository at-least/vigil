public import Domain

/// What an agent moves a finding by.
public enum FindingEvent: Equatable, Sendable {
  case fix(commit: CommitSHA, by: TokenName)
  case dismiss(reason: String, by: TokenName)
  case reopen
}

/// An agent's transition of a finding: open → fixed, plus dismissed, which reopen undoes. A verdict alone moves a fixed one
/// on (`DeclaredFix.verified`, `DeclaredFix.recurred`). No state is a dead end: an open, fixed or verified finding can be
/// dismissed, a dismissed one reopened or fixed.
public func next(_ state: FindingState, _ event: FindingEvent, now: Timestamp) throws(Refusal)
  -> FindingState
{
  switch (state, event) {
  case (.verified, .fix):
    throw .fixOfAVerifiedFinding
  case (_, .fix(let commit, let by)):
    return .fixed(commit: commit, declaredAt: now, by: by)
  case (.dismissed, .dismiss):
    throw .dismissalOfADismissedFinding
  case (_, .dismiss(let reason, let by)):
    return .dismissed(reason: reason, by: by, at: now)
  case (.dismissed, .reopen):
    return .open
  case (_, .reopen):
    throw .reopenOfAFindingNotDismissed
  }
}

/// A verdict's transitions of a finding, of a fixed one alone, as they take what its state holds.
extension DeclaredFix {
  /// `deploy` brought the fix, and decided with no recurrence.
  public func verified(byDeploy deploy: DeployID, at now: Timestamp) -> FindingState {
    .verified(byDeploy: deploy, at: now)
  }

  /// Its subject came back.
  public func recurred() -> FindingState { .open }
}

/// What a regression does to a dismissed finding of its subject.
public enum AfterDismissal: Equatable, Sendable {
  /// A note on the dismissed finding: it holds.
  case note
  case reopen
  /// A finding of its own.
  case openAnew
}

/// A group's dismissal holds for its group's errors, new or returned; a group dismissed for its errors (new_error,
/// error_returned, untracked) reopens when its rate rises, as the dismissal accepted the level it had then and a rise
/// is news; a dismissed error_rate reopens only above the rate it was dismissed at, scaled by sessions; a crash rate's
/// opens anew. An operation's holds for its fault, up to the rule's test against the level it was dismissed at; one
/// dismissed for its failures of a week reopens when their rate rises.
public func afterDismissal(of dismissed: FindingEvidence, regression: Regression) -> AfterDismissal
{
  let found: Regression
  switch dismissed {
  case .regression(let its, _): found = its
  case .untracked: return isRateRise(regression) ? .reopen : .note
  }
  let isPast: Bool
  switch (found, regression) {
  case (.crashRate, .crashRate):
    return .openAnew
  case (.newError, .newError), (.newError, .errorReturned), (.newError, .errorRate),
    (.errorReturned, .newError), (.errorReturned, .errorReturned), (.errorReturned, .errorRate):
    isPast = isRateRise(regression)
  case (.errorRate(_, let level), .newError(_, let events, let over)),
    (.errorRate(_, let level), .errorReturned(_, _, let events, let over)):
    isPast = isPastTheLevel(level, events, over: over)
  case (.errorRate(_, let level), .errorRate(_, let risen)):
    isPast = isPastTheLevel(level, risen.after, over: risen.over)
  case (.failureRate(_, _, let level), .failureRate(_, let risen, let origins)):
    // each origin past its own, as their shares of the runs, and their rates, move between windows
    let expected = origins.map { expectedFailures(of: level, { $0.after.runs }, in: $0.after) }
    isPast = rose(risen.after, expected: expected.reduce(Expected(count: 0), +))
  case (.duration(_, _, let level, _), .duration(_, _, let p95, _)):
    isPast = isSlower(p95, than: level)
  case (.volume(_, _, let level, _, let levelOver), .volume(_, _, let runs, _, let sessions)):
    isPast = fell(runs, expected: Expected(level).rescaled(from: levelOver, to: sessions))
  case (.dailyVolume(_, _, _, _, let level), .dailyVolume(_, _, _, _, let days)):
    isPast = isPastTheLevel(level, days)
  case (.newError, _), (.errorReturned, _), (.errorRate, _), (.crashRate, _), (.failureRate, _),
    (.duration, _), (.volume, _), (.dailyVolume, _):
    // no look pairs these: the store's `latestFinding` seeks one fault of one subject (a group, a service's crash rate,
    // an operation's failures, slowness or volume), and a service is an app or a server for good, so its volumes are all
    // of one case
    return .openAnew
  }
  return isPast ? .reopen : .note
}

/// Whether a group's events rose over the rate it was dismissed at, over this window's estimated units.
private func isPastTheLevel(_ level: Risen<WholeCount>, _ events: WholeCount, over: Estimated)
  -> Bool
{
  rose(events, expected: Expected(level.after).rescaled(from: level.over, to: over))
}

/// Whether a server's runs of a day fell under those of the day the volume was dismissed at, by origin.
private func isPastTheLevel(_ level: [OriginWindow], _ days: [OriginWindow]) -> Bool {
  let now = days.map(\.after)
  // an origin that ran in neither of this look's days has no row in them: it ran none of its level
  let stopped = level.map(\.after).filter { seen in
    !now.contains { $0.origin == seen.origin }
  }.map { OriginSeen(origin: $0.origin, runs: .none, leastRate: $0.leastRate) }
  let day = dayCompared(level, { $0.after.runs }, in: now + stopped)
  return fell(day.seen, expected: day.expected)
}

/// Whether a deploy's verdict found a rate risen, or an operation changed.
private func isRateRise(_ regression: Regression) -> Bool {
  switch regression {
  case .errorRate, .failureRate, .duration, .volume, .dailyVolume: true
  case .newError, .errorReturned, .crashRate: false
  }
}

/// What a verdict's regression does with the newest finding of its subject.
public enum Settlement: Equatable, Sendable {
  case openFinding
  /// It logs `recurred` on that finding.
  case logRecurrence
  /// It logs `recurred` on that dismissed finding, which reopens standing for what this verdict found of its group or its
  /// operation, by the rule that found it, from then on.
  case reopen
}

/// An open or fixed finding logs the recurrence; a verified one is followed by a finding of its own; a dismissed one
/// as `afterDismissal` says. A subject with no finding opens one.
public func settlement(
  of regression: Regression, newest: (state: FindingState, evidence: FindingEvidence)
) -> Settlement {
  switch newest.state {
  case .open, .fixed:
    return .logRecurrence
  case .verified:
    return .openFinding
  case .dismissed:
    switch afterDismissal(of: newest.evidence, regression: regression) {
    case .note: return .logRecurrence
    case .reopen: return .reopen
    case .openAnew: return .openFinding
    }
  }
}

/// Of the symbol files earlier errors lacked, those that may have kept this group's errors from being read: a file
/// of a frame of the group (`named`: one that names it now, or one its declared symbol-less binary never gets), by
/// its id; and any R8 mapping when a mapping names one, since each build has
/// a mapping of its own id, so the same crash lacked another.
public func mayHaveHidden(groupNamedBy named: [DebugID], lacked: [DebugID]) -> [DebugID] {
  let isRetraced = named.contains { $0.kind == .r8Mapping }
  return lacked.filter { named.contains($0) || (isRetraced && $0.kind == .r8Mapping) }
}
