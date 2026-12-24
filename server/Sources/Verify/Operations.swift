import Domain

/// The operations' rules, by operation: a name's failures, its durations and how often it ran, each a finding of its own.
/// What past-the-cap names were counted together as is judged by none: what moved in it may be which names it holds.
func operationRegressions(_ windows: Windows, of kind: ServiceKind) -> [Regression] {
  windows.operations.filter { $0.name != otherOperations }.flatMap { operation in
    [
      failureRate(operation, service: windows.service),
      duration(operation, service: windows.service),
      kind == .app ? volume(operation, windows) : dailyVolume(operation, windows),
    ].compactMap { $0 }
  }
}

/// The failed and over-budget runs sampled rose over the sum of what each origin's share before predicts of its runs
/// after (`smoothedExpectedFailures`), as a fix is judged by those shares too: an origin with no run before has the
/// operation's, so a client's first day hides no rise.
func failureRate(_ operation: OperationWindow, service: ServiceID) -> Regression? {
  // no share of a new operation's is known: its failures are the daily pass's
  guard operation.before.count.sampled > .zero else { return nil }
  let expected = operation.origins.map {
    smoothedExpectedFailures(of: operation.origins, { $0.before }, in: $0.after)
  }.reduce(Expected(count: 0), +)
  guard rose(operation.after.failed, expected: expected) else { return nil }
  let unsmoothed = operation.origins.map {
    expectedFailures(of: operation.origins, { $0.before }, in: $0.after)
  }.reduce(Expected(count: 0), +)
  return .failureRate(
    operation: OperationName(service: service, name: operation.name),
    risen: Risen(
      before: operation.before.failed, after: operation.after.failed, expected: expected,
      unsmoothed: unsmoothed, over: operation.after.count.sampled),
    origins: operation.origins)
}

/// The p95 of the runs sampled, by weight, is past `slowerRatio` times the p95 before.
func duration(_ operation: OperationWindow, service: ServiceID) -> Regression? {
  let before = operation.before
  let after = operation.after
  guard before.count.sampled >= minOperationsForAP95, after.count.sampled >= minOperationsForAP95,
    let p95Before = before.durations.percentile(0.95),
    let p95After = after.durations.percentile(0.95),
    isSlower(p95After, than: p95Before)
  else { return nil }
  return .duration(
    operation: OperationName(service: service, name: operation.name),
    p95BeforeMicroseconds: p95Before, p95AfterMicroseconds: p95After, runs: after.count.sampled)
}

/// The runs sampled fell from what those before predict over the sessions sampled, with `minSessions` on each side: an
/// app's operation that stopped being reached leaves no problem to send.
func volume(_ operation: OperationWindow, _ windows: Windows) -> Regression? {
  let sessionsBefore = windows.before.units.sampled
  let sessions = windows.after.units.sampled
  guard sessionsBefore >= minSessions, sessions >= minSessions else { return nil }
  let (before, after) = (operation.before.count.sampled, operation.after.count.sampled)
  let expected = Expected(before).rescaled(from: sessionsBefore, to: sessions)
  guard fell(after, expected: expected) else { return nil }
  return .volume(
    operation: OperationName(service: windows.service, name: operation.name), before: before,
    after: after, expected: expected, sessions: sessions)
}

/// A server's runs sampled over a whole day fell from what the day before predicts (`dayCompared`): its requests come by
/// the hour and not by its other requests, so a whole day alone is compared with one.
func dailyVolume(_ operation: OperationWindow, _ windows: Windows) -> Regression? {
  guard windows.holdsAWholeDay else { return nil }
  let day = dayCompared(operation.origins, { $0.before }, in: operation.origins.map(\.after))
  let fallen = dayCompared(
    fallenOrigins(operation.origins), { $0.before }, in: operation.origins.map(\.after))
  guard fell(day.seen, expected: day.expected),
    isToldBack(from: fallen.seen.records, to: fallen.expected)
  else { return nil }
  return .dailyVolume(
    operation: OperationName(service: windows.service, name: operation.name),
    before: operation.before.count.sampled, after: day.seen, expected: day.expected,
    days: operation.origins)
}
