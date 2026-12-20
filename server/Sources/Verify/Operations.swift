import Domain

/// The operations' rules, by operation: a name's failures, its durations and how often it ran, each a finding of its own.
/// What past-the-cap names were counted together as is judged by none: what moved in it may be which names it holds.
func operationRegressions(_ windows: Windows) -> [Regression] {
  windows.operations.filter { $0.name != otherOperations }.flatMap { operation in
    [
      failureRate(operation, service: windows.service),
      duration(operation, service: windows.service), volume(operation, windows),
    ].compactMap { $0 }
  }
}

/// The failed and over-budget runs sampled rose over the sum of what each origin's share before predicts of its runs
/// after, +1 smoothed: an origin with no run before predicts nothing but failures, so a new operation opens none.
func failureRate(_ operation: OperationWindow, service: ServiceID) -> Regression? {
  let expected = operation.origins.map {
    smoothedExpectation(crashed: $0.failedBefore, before: $0.before, after: $0.after)
  }.reduce(Expected(count: 0), +)
  guard rose(operation.after.failed, expected: expected) else { return nil }
  let unsmoothed = operation.origins.map {
    Expected<Sampled>(count: $0.failedBefore.amount).rescaled(from: $0.before, to: $0.after)
  }.reduce(Expected(count: 0), +)
  return Regression(
    subject: .operation(service: service, name: operation.name, rule: .failureRate),
    before: operation.before.failed.records, after: operation.after.failed.records,
    expected: expected.count, unsmoothed: unsmoothed.count, exposure: operation.after.count)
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
    unsmoothed: Double(p95Before), exposure: after.count)
}

/// The runs sampled fell from what those before predict over the sessions sampled, with `minSessions` on each side: an
/// app's operation that stopped being reached leaves no problem to send.
func volume(_ operation: OperationWindow, _ windows: Windows) -> Regression? {
  let before = windows.before.sessions.sampled
  let after = windows.after.sessions
  guard before >= minSessions, after.sampled >= minSessions else { return nil }
  let count = operation.before.count.sampled
  let expected = Expected<Sampled>(count: count.amount).rescaled(from: before, to: after.sampled)
  guard fell(operation.after.count.sampled, expected: expected) else { return nil }
  return Regression(
    subject: .operation(service: windows.service, name: operation.name, rule: .volume),
    before: count.records, after: operation.after.count.sampled.records, expected: expected.count,
    unsmoothed: expected.count, exposure: after)
}
