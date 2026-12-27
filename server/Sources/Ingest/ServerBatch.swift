public import Domain
import Foundation
import Reports
public import VigilServerWire

/// The most logged errors of a server's batch that are kept, the first it lists: each is a report, grouped while the writer
/// is held. The servers' SDK counts no line of a batch as less than 512 bytes (its `frameBytes`), so it puts fewer into
/// one of `batchLimitBytes`.
public let maxErrorsPerServerBatch = 10_240

/// What a server's batch writes, which arrived at `arrival`. Only what names the batch, its process and its clock is
/// refused.
public func plan(_ batch: API.SendServerBatch.Input, arrival: Timestamp) throws(IngestRefusal)
  -> PlannedBatch
{
  let sent = batch.process
  let batchID = try lowercaseUUID(batch.batchID, parameter: "batchID")
  let clock = try CorrectedClock(sentAt: batch.sentAt, arrival: arrival)
  guard isName(sent.service), ServiceKind(named: sent.service) == .server else {
    throw .notAServersName(parameter: "process.service", value: sent.service)
  }
  let release = ReleaseName(
    version: try releaseText(sent.version, parameter: "process.version"), build: "")
  let instance = try lowercaseUUID(sent.instance, parameter: "process.instance")
  var process = PlannedProcess(
    host: try releaseText(sent.host, parameter: "process.host"),
    startedAt: try clock.corrected(sent.startedAt, parameter: "process.startedAt"), stoppedAt: nil)
  var leftOut = LeftOut()
  var planned = PlannedBatch(
    batchID: batchID, service: sent.service, release: release,
    counts: isProduction(sent.environment.rawValue), instance: instance, sender: .server(process),
    runs: [], reports: [], moreErrors: [], rules: [], leftOut: leftOut)
  for (place, record) in batch.records.enumerated() {
    let parameter = "records[\(place)]"
    switch record {
    case .operation(let operation):
      let run = leftOut.reading { _ throws(IngestRefusal) in
        try plannedRun(operation, clock: clock, parameter: "\(parameter).operation")
      }
      if let run { planned.runs.append(run) }
    case .loggedError(let error):
      guard planned.reports.count < maxErrorsPerServerBatch else {
        leftOut.unreadable += 1
        continue
      }
      let report = leftOut.reading { leftOut throws(IngestRefusal) in
        try plannedReport(
          error, of: release, key: "logged:\(instance):\(batchID):\(place)", clock: clock,
          leftOut: &leftOut, parameter: "\(parameter).loggedError")
      }
      if let report { planned.reports.append(report) }
    case .moreErrors(let more):
      let errors = leftOut.reading { _ throws(IngestRefusal) in
        try plannedMore(more, clock: clock, parameter: "\(parameter).moreErrors")
      }
      if let errors { planned.moreErrors.append(errors) }
    case .flow(let flow):
      guard planned.rules.count < maxRulesPerBatch else {
        leftOut.rules += 1
        continue
      }
      let rule = leftOut.reading { leftOut throws(IngestRefusal) in
        try plannedRule(flow, leftOut: &leftOut, parameter: "\(parameter).flow")
      }
      if let rule { planned.rules.append(rule) }
    case .stopped(let stopped):
      // it says of the process and of no hour, so it is taken however old it is
      let at = leftOut.reading { _ throws(IngestRefusal) in
        try clock.corrected(stopped.at, parameter: "\(parameter).stopped.at")
      }
      process.stoppedAt = at ?? process.stoppedAt
    case .dropped(let dropped):
      leftOut.count(
        dropped.what.rawValue, dropped.count, at: dropped.at, by: clock,
        parameter: "\(parameter).dropped")
    }
  }
  planned.sender = .server(process)
  planned.leftOut = leftOut
  return planned
}

private func plannedRun(
  _ operation: API.ServerOperation, clock: CorrectedClock, parameter: String
) throws(IngestRefusal) -> PlannedRun? {
  // `app` is a kind of vigil's own, which an app's key says
  let kind: RunKind = try word(
    operation.kind.rawValue, of: API.OperationKind.known.map(\.rawValue),
    parameter: "\(parameter).kind")
  let name = try notEmpty(operation.name, parameter: "\(parameter).name")
  let outcome: RunOutcome = try word(
    operation.outcome.rawValue, of: API.Outcome.known.map(\.rawValue),
    parameter: "\(parameter).outcome")
  let duration = try runLength(
    operation.durationMicroseconds, parameter: "\(parameter).durationMicroseconds")
  let database = min(
    duration,
    try atLeast(
      0, operation.databaseMicroseconds, parameter: "\(parameter).databaseMicroseconds"))
  let outside = min(
    duration - database,
    try atLeast(0, operation.outsideMicroseconds, parameter: "\(parameter).outsideMicroseconds"))
  let caller = try operation.caller.map { caller throws(IngestRefusal) in
    let kinds = API.CallerKind.known.map(\.rawValue)
    guard isOne(caller.kind.rawValue, of: kinds) else {
      throw unknownWord(caller.kind.rawValue, of: kinds, parameter: "\(parameter).caller.kind")
    }
    return "\(caller.kind.rawValue):" + bounded(caller.id, to: maxNameBytes)
  }
  let named = operation.calls.compactMap(callsMade).prefix(maxCallsNamed)
  let more =
    operation.calls.count - named.count
    + min(
      maxStoredCount,
      try atLeast(0, operation.callsLeftOut, parameter: "\(parameter).callsLeftOut"))
  let traceID = try idBytes(
    operation.traceID, digits: traceIDDigits, parameter: "\(parameter).traceID")
  let spanID = try idBytes(operation.spanID, digits: spanIDDigits, parameter: "\(parameter).spanID")
  let parent = try operation.parentSpanID.map { id throws(IngestRefusal) in
    try idBytes(id, digits: spanIDDigits, parameter: "\(parameter).parentSpanID")
  }
  guard let at = try clock.correctedIfTaken(operation.start, parameter: "\(parameter).start") else {
    return nil
  }
  func text(_ sent: String?) -> String? { sent.map { bounded($0, to: maxNameBytes) } }
  return PlannedRun(
    kind: kind, name: bounded(name, to: maxNameBytes), part: text(operation.part) ?? "",
    outcome: outcome, word: text(operation.word) ?? "", at: at, durationMicroseconds: duration,
    databaseMicroseconds: database, outsideMicroseconds: outside,
    calls: Listed(Array(named), of: named.count + more), detail: text(operation.detail),
    caller: caller, subject: text(operation.subject), requestID: text(operation.requestID),
    traceID: traceID, spanID: spanID, parentSpanID: parent, before: [])
}

/// The calls of one name, nil where a number of them is none or their target is not known.
private func callsMade(_ sent: API.CallsMade) -> CallsMade? {
  guard let target: CallsMade.Target = known(sent.to.rawValue), sent.count >= 1,
    sent.microseconds >= 0
  else { return nil }
  return CallsMade(
    to: target, name: bounded(sent.name, to: maxNameBytes), count: sent.count,
    microseconds: sent.microseconds)
}

private func plannedReport(
  _ sent: API.ServerError, of release: ReleaseName, key: String, clock: CorrectedClock,
  leftOut: inout LeftOut, parameter: String
) throws(IngestRefusal) -> PlannedReport? {
  let severity = try severity(sent.severity, parameter: "\(parameter).severity")
  let traceID = try sent.traceID.map { id throws(IngestRefusal) in
    try hexID(id, digits: traceIDDigits, parameter: "\(parameter).traceID")
  }
  let spanID = try sent.spanID.map { id throws(IngestRefusal) in
    try hexID(id, digits: spanIDDigits, parameter: "\(parameter).spanID")
  }
  guard let at = try clock.correctedIfTaken(sent.at, parameter: "\(parameter).at") else {
    return nil
  }
  leftOut.attributes += max(0, sent.attributes.count - maxAttributes)
  return PlannedReport(
    kind: .loggedError, release: release, dedupeKey: key, at: at,
    content: .logged(
      LoggedError(
        atMilliseconds: at.milliseconds, severity: severity,
        message: bounded(sent.message, to: maxMessageBytes), count: 1,
        site: .swift(frame(sent.site)))),
    traceID: traceID, spanID: spanID,
    requestID: sent.requestID.map { bounded($0, to: maxNameBytes) },
    attributes: kept(sent.attributes),
    before: linesBefore(sent.before, most: maxLinesBeforeOfServer, leftOut: &leftOut) { line in
      guard let severity: Severity = known(line.severity.rawValue),
        let at = try? clock.corrected(line.at, parameter: "at")
      else { return nil }
      return (
        LineBefore(
          at: at, severity: severity, message: bounded(line.message, to: maxMessageBytes),
          attributes: kept(line.attributes)), line.attributes.count
      )
    })
}

private func kept(_ attributes: [API.ServerAttribute]) -> [Attribute] {
  attributes.prefix(maxAttributes).map { bounded(key: $0.key, value: $0.value) }
}

private func plannedMore(_ sent: API.MoreErrors, clock: CorrectedClock, parameter: String)
  throws(IngestRefusal) -> MoreErrors?
{
  let severity = try severity(sent.severity, parameter: "\(parameter).severity")
  let count = try atLeast(1, sent.count, parameter: "\(parameter).count")
  guard count <= maxStoredCount else {
    throw .over(parameter: "\(parameter).count", value: count, most: maxStoredCount)
  }
  guard let at = try clock.correctedIfTaken(sent.at, parameter: "\(parameter).at") else {
    return nil
  }
  return MoreErrors(
    at: at,
    error: LoggedError(
      atMilliseconds: at.milliseconds, severity: severity,
      message: bounded(sent.message, to: maxMessageBytes), count: count,
      site: .swift(frame(sent.site))), count: count)
}

private func plannedRule(
  _ sent: API.FlowRule, leftOut: inout LeftOut, parameter: String
) throws(IngestRefusal) -> PlannedRule {
  let name = try notEmpty(sent.name, parameter: "\(parameter).name")
  let repeatedAfter = try atLeast(1, sent.repeatedAfter, parameter: "\(parameter).repeatedAfter")
  let silence = try sent.longestSilenceSeconds.map { seconds throws(IngestRefusal) in
    try atLeast(1, seconds, parameter: "\(parameter).longestSilenceSeconds")
  }
  var followed: [FollowRule] = []
  for (place, rule) in sent.followedBy.prefix(maxNamedByARule).enumerated() {
    let parameter = "\(parameter).followedBy[\(place)]"
    followed.append(
      FollowRule(
        word: rule.word.map { bounded($0, to: maxNameBytes) },
        flow: bounded(try notEmpty(rule.flow, parameter: "\(parameter).flow"), to: maxNameBytes),
        withinSeconds: try atLeast(
          1, rule.withinSeconds, parameter: "\(parameter).withinSeconds")))
  }
  leftOut.rules +=
    max(0, sent.faults.count - maxNamedByARule) + sent.followedBy.count - followed.count
  return PlannedRule(
    flow: bounded(name, to: maxNameBytes),
    rule: FlowRule(
      faults: sent.faults.prefix(maxNamedByARule).map { bounded($0, to: maxNameBytes) },
      repeatedAfter: repeatedAfter, longestSilenceSeconds: silence, followedBy: followed))
}

private func severity(_ sent: API.ErrorSeverity, parameter: String) throws(IngestRefusal)
  -> Severity
{
  try word(sent.rawValue, of: API.ErrorSeverity.known.map(\.rawValue), parameter: parameter)
}

func frame(_ site: API.ServerSite) -> SourceFrame {
  bounded(SourceFrame(fileID: site.fileID, function: site.function, line: site.line))
}
