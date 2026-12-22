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
  return Regression(
    subject: .operation(service: service, name: operation.name, rule: .failureRate),
    before: operation.before.failed.records, after: operation.after.failed.records,
    expected: expected.count, unsmoothed: unsmoothed.count, exposure: operation.after.count,
    basis: .origins(operation.origins))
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
  return Regression(
    subject: .operation(service: service, name: operation.name, rule: .duration),
    before: Int(p95Before), after: Int(p95After), expected: Double(p95Before),
    unsmoothed: Double(p95Before), exposure: after.count, basis: .exposure)
}

/// The runs sampled fell from what those before predict over the sessions sampled, with `minSessions` on each side: an
/// app's operation that stopped being reached leaves no problem to send.
func volume(_ operation: OperationWindow, _ windows: Windows) -> Regression? {
  let before = windows.before.units.sampled
  let after = windows.after.units
  guard before >= minSessions, after.sampled >= minSessions else { return nil }
  let count = operation.before.count.sampled
  let expected = Expected<Sampled>(count: count.amount).rescaled(from: before, to: after.sampled)
  guard fell(operation.after.count.sampled, expected: expected) else { return nil }
  return Regression(
    subject: .operation(service: windows.service, name: operation.name, rule: .volume),
    before: count.records, after: operation.after.count.sampled.records, expected: expected.count,
    unsmoothed: expected.count, exposure: after, basis: .exposure)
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
  return Regression(
    subject: .operation(service: windows.service, name: operation.name, rule: .volume),
    before: operation.before.count.sampled.records, after: day.seen.records,
    expected: day.expected.count, unsmoothed: day.expected.count, exposure: windows.after.units,
    basis: .days(operation.origins))
}
