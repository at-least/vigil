import Budget
public import Domain
import Foundation
import Reports
public import VigilWire

/// What an app's timed batch writes, which arrived at `arrival`. Only what names the batch, its launch and its clock is refused.
public func plan(_ batch: API.SendBatch.Input, arrival: Timestamp) throws(IngestRefusal)
  -> TimedBatch
{
  let sent = batch.launch
  let batchID = try lowercaseUUID(batch.batchID, parameter: "batchID")
  let clock = try CorrectedClock(sentAt: batch.sentAt, arrival: arrival)
  let release = ReleaseName(
    version: try releaseText(sent.version, parameter: "launch.version"),
    build: try releaseText(sent.build, parameter: "launch.build"))
  let install = try lowercaseUUID(sent.installID, parameter: "launch.installID")
  let (service, debugIDs, mapIDLeftOut, appBinaries) = try program(
    sent.platform, parameter: "launch.platform")
  let counts = isProduction(sent.environment.rawValue)
  var leftOut = TimedLeftOut()
  let startedAt = try clock.correctedIfTaken(sent.startedAt, parameter: "launch.startedAt")
  if batch.launchStart, startedAt == nil { leftOut.tooOld += 1 }

  func before(_ lines: [API.LineBefore], _ leftOut: inout TimedLeftOut) -> [LineBefore] {
    linesBefore(lines, most: maxLinesBeforeOfApp, leftOut: &leftOut) { line(of: $0, by: clock) }
  }
  var runs: [PlannedRun] = []
  var reports: [TimedReport] = []
  for (place, record) in batch.records.enumerated() {
    let parameter = "records[\(place)]"
    switch record {
    case .operation(let operation):
      let run = leftOut.reading { leftOut throws(IngestRefusal) -> PlannedRun? in
        try planned(
          operation, install: install, clock: clock, before: before(operation.before, &leftOut),
          parameter: "\(parameter).operation")
      }
      if let run { runs.append(run) }
    case .loggedError, .androidExit, .metricKitDiagnostic, .lines:
      guard reports.count < maxReportsPerBatch else {
        leftOut.unreadable += 1
        continue
      }
      let report = leftOut.reading { leftOut throws(IngestRefusal) -> TimedReport? in
        try planned(
          record, key: "\(install):\(batchID):\(place)", install: install, launchRelease: release,
          clock: clock, before: before, leftOut: &leftOut, parameter: parameter)
      }
      if let report { reports.append(report) }
    case .dropped(let dropped):
      leftOut.count(dropped.what.rawValue, dropped.count)
    }
  }
  let kept = Array(
    appBinaries.lazy.filter { $0.utf8.count <= maxBinaryNameBytes }.prefix(maxAppBinaries))
  return TimedBatch(
    batchID: batchID, service: service.rawValue, release: release, counts: counts,
    instance: install,
    sender: .app(
      TimedLaunch(
        began: batch.launchStart ? startedAt : nil,
        launch: ReportLaunch(
          osVersion: beginning(of: sent.osVersion, atMost: maxDeviceTextBytes),
          deviceModel: beginning(of: sent.deviceModel, atMost: maxDeviceTextBytes),
          appBinaries: kept, sampledAt: nil),
        debugIDs: debugIDs, mapIDLeftOut: mapIDLeftOut)),
    runs: runs, reports: reports, moreErrors: [], rules: [], leftOut: leftOut)
}

private func planned(
  _ operation: API.AppOperation, install: String, clock: CorrectedClock, before: [LineBefore],
  parameter: String
) throws(IngestRefusal) -> PlannedRun? {
  let name = try notEmpty(operation.name, parameter: "\(parameter).name")
  let duration = try runLength(
    operation.durationMicroseconds, parameter: "\(parameter).durationMicroseconds")
  let outcome: RunOutcome = try word(
    operation.outcome.rawValue, of: API.Outcome.known.map(\.rawValue),
    parameter: "\(parameter).outcome")
  let traceID = try idBytes(
    operation.traceID, digits: traceIDDigits, parameter: "\(parameter).traceID")
  let spanID = try idBytes(operation.spanID, digits: spanIDDigits, parameter: "\(parameter).spanID")
  let parent = try operation.parentSpanID.map { id throws(IngestRefusal) in
    try idBytes(id, digits: spanIDDigits, parameter: "\(parameter).parentSpanID")
  }
  guard let at = try clock.correctedIfTaken(operation.start, parameter: "\(parameter).start") else {
    return nil
  }
  return PlannedRun(
    kind: .app, name: bounded(name, to: maxNameBytes), part: "", outcome: outcome,
    word: bounded(operation.word ?? "", to: maxNameBytes), at: at, durationMicroseconds: duration,
    databaseMicroseconds: 0, outsideMicroseconds: 0, calls: [], detail: nil,
    caller: "device:\(install)", subject: nil, requestID: nil, traceID: traceID, spanID: spanID,
    parentSpanID: parent, before: before)
}

private func planned(
  _ record: API.AppRecord, key: String, install: String, launchRelease: ReleaseName,
  clock: CorrectedClock, before: ([API.LineBefore], inout TimedLeftOut) -> [LineBefore],
  leftOut: inout TimedLeftOut, parameter: String
) throws(IngestRefusal) -> TimedReport? {
  func report(
    _ kind: ReportKind, of release: ReleaseName, key: String, at: Timestamp,
    _ content: TimedReport.Content, before: [LineBefore]
  ) -> TimedReport {
    TimedReport(
      kind: kind, release: release, dedupeKey: key, at: at, content: content, traceID: nil,
      spanID: nil, requestID: nil, attributes: [], before: before)
  }
  switch record {
  case .loggedError(let sent):
    let parameter = "\(parameter).loggedError"
    let severity: Severity = try word(
      sent.severity.rawValue, of: API.ErrorSeverity.known.map(\.rawValue),
      parameter: "\(parameter).severity")
    // a word of vigil's own that is none of the wire's here
    guard severity >= .error else {
      throw unknownWord(
        severity.rawValue, of: API.ErrorSeverity.known.map(\.rawValue),
        parameter: "\(parameter).severity")
    }
    let site = try site(sent.site, parameter: "\(parameter).site")
    let count = try atLeast(1, sent.count, parameter: "\(parameter).count")
    let traceID = try sent.traceID.map { id throws(IngestRefusal) in
      try hexID(id, digits: traceIDDigits, parameter: "\(parameter).traceID")
    }
    let spanID = try sent.spanID.map { id throws(IngestRefusal) in
      try hexID(id, digits: spanIDDigits, parameter: "\(parameter).spanID")
    }
    guard let at = try clock.correctedIfTaken(sent.at, parameter: "\(parameter).at") else {
      return nil
    }
    var planned = report(
      .loggedError, of: launchRelease, key: "logged:\(key)", at: at,
      .logged(
        LoggedError(
          atMilliseconds: at.milliseconds, severity: severity,
          message: bounded(sent.message, to: maxMessageBytes), count: count, site: site)),
      before: before(sent.before, &leftOut))
    leftOut.attributes += max(0, sent.attributes.count - maxAttributes)
    (planned.traceID, planned.spanID) = (traceID, spanID)
    planned.attributes = kept(sent.attributes)
    return planned
  case .androidExit(let sent):
    guard
      let exit = try plannedExit(
        sent.exit, instance: install, launchRelease: launchRelease,
        parameter: "\(parameter).androidExit.exit")
    else { throw releaseTooLong("\(parameter).androidExit.exit") }
    guard
      let at = try clock.correctedIfTaken(
        sent.exit.at, parameter: "\(parameter).androidExit.exit.at")
    else { return nil }
    return report(
      exit.kind, of: exit.release, key: exit.dedupeKey, at: at, .file(exit.body),
      before: before(sent.before, &leftOut))
  case .metricKitDiagnostic(let sent):
    guard
      let at = try clock.correctedIfTaken(sent.at, parameter: "\(parameter).metricKitDiagnostic.at")
    else { return nil }
    guard let read = planDiagnostic(sent.diagnostic.payloadJSON, launchRelease: launchRelease)
    else { throw releaseTooLong("\(parameter).metricKitDiagnostic.diagnostic") }
    return report(
      read.kind, of: read.release, key: read.dedupeKey, at: at, .file(read.body),
      before: before(sent.before, &leftOut))
  case .lines(let sent):
    guard let at = try clock.correctedIfTaken(sent.at, parameter: "\(parameter).lines.at") else {
      return nil
    }
    // as many as the batch had room for, each held to its bounds
    let lines = linesBefore(sent.lines, most: .max, leftOut: &leftOut) { line(of: $0, by: clock) }
    let more = try atLeast(0, sent.leftOut, parameter: "\(parameter).lines.leftOut")
    let among = min(maxStoredCount, lines.count + min(maxStoredCount, more))
    return report(
      .lines, of: launchRelease, key: "lines:\(key)", at: at,
      .file(encoded(Listed(lines, of: among))), before: [])
  case .operation, .dropped:
    fatalError("the record \(parameter) is no report, and was planned as one")
  }
}

/// Of a report whose own release has a longer name than one may: under the launch's it would be another's.
private func releaseTooLong(_ parameter: String) -> IngestRefusal {
  .tooLong(parameter: parameter, bytes: maxReleaseTextBytes + 1, most: maxReleaseTextBytes)
}

/// A line as it is kept, nil of a severity this build does not know or a time that is none.
private func line(of sent: API.LineBefore, by clock: CorrectedClock)
  -> (line: LineBefore, attributes: Int)?
{
  guard let severity: Severity = known(sent.severity.rawValue),
    let at = try? clock.corrected(sent.at, parameter: "at")
  else { return nil }
  return (
    LineBefore(
      at: at, severity: severity, message: bounded(sent.message, to: maxMessageBytes),
      attributes: kept(sent.attributes)), sent.attributes.count
  )
}

private func kept(_ attributes: [API.Attribute]) -> [Attribute] {
  attributes.prefix(maxAttributes).map { bounded(key: $0.key, value: $0.value) }
}

/// A run's duration, which is no less than none and no more than `maxRunMicroseconds`.
func runLength(_ microseconds: Int64, parameter: String) throws(IngestRefusal) -> Int64 {
  guard try atLeast(0, microseconds, parameter: parameter) <= maxRunMicroseconds else {
    throw .over(parameter: parameter, value: Int(microseconds), most: Int(maxRunMicroseconds))
  }
  return microseconds
}

extension TimedLeftOut {
  /// Counts what the sender said that it threw away. A word that this build does not know is none of the three.
  mutating func count(_ dropped: String, _ count: Int) {
    let count = min(max(0, count), maxStoredCount)
    switch known(dropped) as DroppedKind? {
    case .batches: droppedBatches += count
    case .records: droppedRecords += count
    case .lines: droppedLines += count
    case nil: unreadable += 1
    }
  }
}
