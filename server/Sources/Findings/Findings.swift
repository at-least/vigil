public import Domain

/// What moves a finding.
public enum FindingEvent: Equatable, Sendable {
  case fix(commit: CommitSHA, by: TokenName)
  case dismiss(reason: String, by: TokenName)
  case reopen
  /// A deploy that brought the fix decided with no recurrence.
  case verify(byDeploy: DeployID)
  /// Its subject came back.
  case recur
}

/// The one transition of a finding: open → fixed → verified, plus dismissed, which reopen undoes; a recurrence
/// reopens a fix. No state is a dead end: an open, fixed or verified finding can be dismissed, a dismissed one
/// reopened or fixed.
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
  case (.fixed, .verify(let deploy)):
    return .verified(byDeploy: deploy, at: now)
  case (.fixed, .recur):
    return .open
  case (_, .verify), (_, .recur):
    return state
  }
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
  switch dismissed {
  case .regression(let found, _):
    switch found.subject {
    case .crashRate:
      return .openAnew
    case .group(_, .errorRate):
      // the rate it was dismissed at, over this window's estimated sessions
      let expected = Expected<Estimated>(count: Double(found.after))
        .rescaled(from: found.exposure.estimated, to: regression.exposure.estimated)
      return rose(WholeCount(problems: regression.after), expected: expected) ? .reopen : .note
    case .group:
      return isRateRise(regression) ? .reopen : .note
    case .operation(_, _, let rule):
      return isPast(found, regression, rule: rule) ? .reopen : .note
    }
  case .untracked:
    return isRateRise(regression) ? .reopen : .note
  }
}

/// Whether `regression` moved past the level `found` was dismissed at, by the test of the rule both are of; of a rule by
/// origin, each origin past its own, as their shares of the runs, and their rates, move between windows.
private func isPast(_ found: Regression, _ regression: Regression, rule: OperationRule) -> Bool {
  let now = regression.basis.origins.map(\.after)
  switch rule {
  case .failureRate, .untracked:
    let level = now.map { expectedFailures(of: found.basis.origins, { $0.after.runs }, in: $0) }
    return rose(
      Sampled(records: regression.after), expected: level.reduce(Expected(count: 0), +))
  case .duration:
    return isSlower(Int64(regression.after), than: Int64(found.after))
  case .volume:
    if case .days(let origins) = found.basis {
      // an origin that ran in neither of this look's days has no row in them: it ran none of its level
      let stopped = origins.map(\.after).filter { level in
        !now.contains { $0.origin == level.origin }
      }.map { OriginSeen(origin: $0.origin, runs: .none, leastRate: $0.leastRate) }
      let day = dayCompared(origins, { $0.after.runs }, in: now + stopped)
      return fell(day.seen, expected: day.expected)
    }
    return fell(
      Sampled(records: regression.after),
      expected: Expected<Sampled>(count: Double(found.after))
        .rescaled(from: found.exposure.sampled, to: regression.exposure.sampled))
  }
}

/// Whether a deploy's verdict found a rate risen, or an operation changed: no look finds an untracked one.
private func isRateRise(_ regression: Regression) -> Bool {
  switch regression.subject {
  case .group(_, let rule): rule == .errorRate
  case .operation: true
  case .crashRate: false
  }
}

/// What a verdict's regression does with the newest finding of its subject.
public enum Settlement: Equatable, Sendable {
  case openFinding
  /// It logs `recurred` on that finding.
  case logRecurrence
  /// It logs `recurred` on that dismissed finding, which reopens standing for the new rate: an error_rate finding of
  /// its group from then on.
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
