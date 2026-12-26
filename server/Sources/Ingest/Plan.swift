import Budget
import Crypto
public import Domain
public import Foundation
import MarkRuns
import Reports
public import VigilWire

/// What tells one of a release's installs from another while the release is kept, which is past `keptDays`: the first
/// 8 bytes of the SHA-256 of both ids. It names no install, and an install's digests of two releases show nothing in
/// common.
public func installDigest(_ install: String, of release: ReleaseID) -> Int64 {
  let digest = SHA256.hash(data: Data("\(release.rawValue):\(install)".utf8))
  return digest.prefix(8).reduce(0) { $0 << 8 | Int64($1) }
}

/// What storing a batch writes, decided from the batch alone.
public struct IngestPlan: Equatable, Sendable {
  public var batchID: String
  public var instance: String
  /// The app's service, named by the launch's platform.
  public var service: AppPlatform
  public var release: ReleaseName
  /// Only `production` counts toward deploys, sessions and rules.
  public var counts: Bool
  /// A counted batch that is its sampled launch's first: the launch's session.
  public var startsSession: Bool
  /// Whether the install was in the sample, and the rate it was decided at: the store checks the rate is one its
  /// service holds, which the plan cannot know.
  public var sampled: Bool
  public var rate: SamplingRate
  /// The launch's debug ids of the app's own, sorted.
  public var debugIDs: [DebugID]
  /// Whether the launch named an R8 map id that is none, which is left out.
  public var mapIDLeftOut: Bool
  /// The lines in time order.
  public var lines: [PlannedLine]
  public var operations: [PlannedOperation]
  public var reports: [PlannedReport]
  /// The records left out, which the batch's journal line counts: the lines of a severity this build does not know, and the
  /// reports past `maxReportsPerBatch` or that name a release past `maxReleaseTextBytes`, with the lines sent as their context.
  public var unreadable: Int
  /// The diagnostics whose own release could not be read, stored under the launch's and read as no crash of it.
  public var releasesUnread: Int { reports.count(where: \.isReleaseUnread) }
  /// What the launch said of where it ran, which its reports are read beside.
  public var launch: ReportLaunch
  /// The names of `appBinaries` past `maxAppBinaries` or longer than `maxBinaryNameBytes`.
  public var appBinariesLeftOut: Int
  /// How many of the launch's OS version and device model were cut to `maxDeviceTextBytes`.
  public var deviceTextsCut: Int
  /// The attributes of its lines and operations past `maxAttributes` of each.
  public var attributesLeftOut: Int
}

/// The most reports of an app's batch that are kept, the first it lists: each has a body, a file flushed to the disk by
/// itself. The apps' SDKs seal a batch at as many records. A guess, measured on no app.
public let maxReportsPerBatch = 100

/// The most binaries of its own an iOS app's launch is kept with, the first it lists: the SDK lists the executable, then
/// each embedded framework's, of which an app has some tens. A frame in one left out is read as the platform's are, so its
/// report is kept and its group told by its other frames. The list is stored once for a batch and once for a release, and
/// read for each report: one of this length, of the longest names, in 0.2 ms on an Intel Core Ultra 7 270K Plus.
public let maxAppBinaries = 500

/// The most UTF-8 bytes kept of a launch's OS version and of its device model, by which each group counts its errors: a
/// phone says some ten.
public let maxDeviceTextBytes = 256

/// The problem a line or an operation was sent as the context of: its place in the plan's `reports` or
/// `operations`.
public enum ContextTarget: Equatable, Sendable {
  case report(Int)
  case operation(Int)
}

public struct PlannedLine: Equatable, Sendable {
  public var line: Line
  /// Nil for a line a sampled install sent of itself.
  public var contextOf: ContextTarget?
  /// 1/rate for a sampled install's line, 0 for one sent as a problem's context, which counts nothing (6.1).
  public var weight: Estimated

  public init(line: Line, contextOf: ContextTarget?, weight: Estimated) {
    self.line = line
    self.contextOf = contextOf
    self.weight = weight
  }
}

/// Whether an operation ran past the budget its service sets its name.
public func isPastBudget(_ operation: PlannedOperation, _ budget: OperationBudget?) -> Bool {
  budget.map { operation.durationMicroseconds > microseconds(milliseconds: $0.milliseconds) }
    ?? false
}

/// Whether an operation is a problem (6.1): a failed one, one past its budget, or any an install outside the sample
/// sent, which sends problems alone: one this server's budget does not find past it was past the budget the install
/// held, which `service set` may have changed since.
public func isProblem(_ operation: PlannedOperation, sampled: Bool, budget: OperationBudget?)
  -> Bool
{
  !sampled || operation.outcome == .failed || isPastBudget(operation, budget)
}

/// An operation's weight, set once at ingest (6.1): 1 for a problem, and 1/rate for a sampled one that is none. An
/// app's operation is never sent as a problem's context.
public func weight(
  of operation: PlannedOperation, sampled: Bool, rate: SamplingRate, budget: OperationBudget?
) -> Estimated {
  isProblem(operation, sampled: sampled, budget: budget)
    ? Estimated(weight: 1) : Estimated(sampledAt: rate)
}

public struct PlannedOperation: Equatable, Sendable {
  public var name: String
  public var span: SpanRef
  public var parentSpanID: String?
  public var startedAt: Timestamp
  public var durationMicroseconds: Int64
  public var outcome: OperationOutcome
  /// Why it failed; nil when it did not, or the SDK said no reason.
  public var reason: String?
  public var attributes: [Attribute]
  /// How many times it was sent for in the launch: shown, counted in nothing.
  public var count: Int
}

public struct PlannedReport: Equatable, Sendable {
  public var kind: ReportKind
  /// The release the report names: an exit record's planted one, a diagnostic's own; the launch's when it names none.
  public var release: ReleaseName
  /// Whether it is under the launch's as the release of its own could not be read (`DiagnosticRelease.unread`).
  public var isReleaseUnread = false
  /// Unique in its service: an exit record is (install, pid, time); a diagnostic is its payload's SHA-256.
  public var dedupeKey: String
  /// The body to store: the exit record as the server keeps it, the diagnostic's payload as Apple wrote it, but
  /// for its long runs of combining marks.
  public var body: Data
  /// A logged error's own time, the client's: its install's lines are read back from it. Nil for a platform's report,
  /// which a later launch sends and whose lines are read back from its arrival.
  public var loggedAt: Timestamp?
}

/// Why a batch is refused: answered 400, which tells the SDK to drop it. `parameter` is the field's path in the batch,
/// as its JSON names it (`records[3].line.at`).
public enum IngestRefusal: Error, Equatable, Sendable {
  case notAUUID(parameter: String, value: String)
  /// A time past what the server counts in (Int64 microseconds). OneRPC refuses one in a body before it, so only a
  /// batch made in Swift meets it.
  case timeOutOfRange(parameter: String, date: Date)
  /// A field no batch is counted without, sent as "".
  case empty(parameter: String)
  /// A version, a build or a server's host of more than `maxReleaseTextBytes`.
  case tooLong(parameter: String, bytes: Int, most: Int)
  case notBase64(parameter: String)
  /// A number the platform keeps in 32 bits (Android's reason, status, importance and pid) past them.
  case notInt32(parameter: String, value: Int)
  /// A logged error under the threshold the launch sent it at.
  case underTheThreshold(parameter: String, severity: String, threshold: String)
  /// A sampling rate under `SamplingRate.least` or past 1.
  case notARate(parameter: String, value: Double)
  /// A rate the service has not held for `rateHeldFor`: a forged rate would be a forged weight.
  case rateNotHeld(parameter: String, value: Double)
  /// A trace or span id that is not the lowercase hex digits of its length.
  case notAnID(parameter: String, value: String, hexDigits: Int)
  /// A line's span id without its trace id, or its trace id without its span id.
  case halfASpan(parameter: String)
  /// A count or a duration under the least it can be.
  case under(parameter: String, value: Int64, least: Int64)
  /// A count past the most it can be (`maxCountedProblems`).
  case over(parameter: String, value: Int, most: Int)
  /// A server's batch whose count records together say more problems than one batch may (`maxCountedProblems`), each of
  /// them within it.
  case tooManyCounted(together: Int, most: Int)
  /// A line's `contextOf` that names no report or operation of the batch.
  case contextOfNoProblem(parameter: String, place: Int)
  /// A record sent as a problem's context by a sampled install, which sends every record of itself.
  case contextFromTheSample(parameter: String)
  /// A line of an install not sampled sent as no problem's context, which counts in no estimate.
  case outsideTheSample(parameter: String)
  /// A launch's first batch from an install not sampled, which counts no session.
  case sessionOutsideTheSample(parameter: String)
  /// A word of a closed set (a threshold, an outcome, a logged error's severity) this server does not know: what it
  /// would mean is not known.
  case unknownWord(parameter: String, value: String, known: [String])
  /// A server's line in no span that is neither sampled nor a logged error, which counts in no estimate.
  case looseLineOutsideTheSample(parameter: String)
  /// Lines sent as the context of a server's line that is no logged error.
  case contextOfNoError(parameter: String)
  /// A server's service that is no name (`isName`), as it stands in the commands the brief prints, or an app's: a
  /// server's batch would write into that app's service.
  case notAServersName(parameter: String, value: String)
}

/// How many hex digits a trace id and a span id are.
let traceIDDigits = 32
let spanIDDigits = 16

public func plan(_ batch: API.SendRecords.Input) throws(IngestRefusal) -> IngestPlan {
  let launch = batch.launch
  // before the records, as each logged error's dedupe key holds it
  let batchID = try lowercaseUUID(batch.batchID, parameter: "batchID")
  let release = ReleaseName(
    version: try releaseText(launch.version, parameter: "launch.version"),
    build: try releaseText(launch.build, parameter: "launch.build"))
  let instance = try lowercaseUUID(launch.installID, parameter: "launch.installID")
  guard let rate = SamplingRate(rawValue: launch.rate) else {
    throw .notARate(parameter: "launch.rate", value: launch.rate)
  }
  if batch.launchStart, !launch.sampled {
    throw .sessionOutsideTheSample(parameter: "launchStart")
  }
  let threshold: Severity = try word(
    launch.threshold.rawValue, of: API.LogSeverity.known.map(\.rawValue),
    parameter: "launch.threshold")
  let counts = launch.environment == .production
  let (service, debugIDs, mapIDLeftOut, appBinaries) = try program(
    launch.platform, parameter: "launch.platform")
  // what became of each record, which a line's `contextOf` names by its place in the batch
  var places: [PlacedRecord] = []
  var operations: [PlannedOperation] = []
  var reports: [PlannedReport] = []
  var unreadable = 0
  for (place, record) in batch.records.enumerated() {
    let report: PlannedReport?
    switch record {
    case .line:
      places.append(.line)
      continue
    case .operation(let operation):
      places.append(.kept(.operation(operations.count)))
      operations.append(try planned(operation, place: place))
      continue
    case .androidExit, .metricKitDiagnostic, .loggedError:
      guard reports.count < maxReportsPerBatch else {
        places.append(.leftOut)
        unreadable += 1
        continue
      }
      report = try planned(
        record, place: place, instance: instance, batchID: batchID, launchRelease: release,
        threshold: threshold)
    }
    guard let report else {
      places.append(.leftOut)
      unreadable += 1
      continue
    }
    places.append(.kept(.report(reports.count)))
    reports.append(report)
  }
  var lines: [PlannedLine] = []
  for (place, record) in batch.records.enumerated() {
    guard case .line(let log) = record else { continue }
    let parameter = "records[\(place)].line"
    let at = try timestamp(log.at, parameter: "\(parameter).at")
    guard let severity = Severity(rawValue: log.severity.rawValue) else {
      unreadable += 1
      continue
    }
    var contextOf: ContextTarget?
    if let target = log.contextOf {
      guard !launch.sampled else {
        throw .contextFromTheSample(parameter: "\(parameter).contextOf")
      }
      switch places.indices.contains(target) ? places[target] : .line {
      case .line:
        throw .contextOfNoProblem(parameter: "\(parameter).contextOf", place: target)
      case .leftOut:
        // it goes with the report it was sent for
        unreadable += 1
        continue
      case .kept(let problem):
        contextOf = problem
      }
    }
    if contextOf == nil, !launch.sampled {
      throw .outsideTheSample(parameter: parameter)
    }
    let span: SpanRef?
    switch (log.traceID, log.spanID) {
    case (nil, nil):
      span = nil
    case (let trace?, let spanID?):
      span = SpanRef(
        traceID: try hexID(trace, digits: traceIDDigits, parameter: "\(parameter).traceID"),
        spanID: try hexID(spanID, digits: spanIDDigits, parameter: "\(parameter).spanID"))
    case (nil, _):
      throw .halfASpan(parameter: "\(parameter).traceID")
    case (_, nil):
      throw .halfASpan(parameter: "\(parameter).spanID")
    }
    lines.append(
      PlannedLine(
        line: Line(
          at: at, severity: severity, message: bounded(log.message, to: maxMessageBytes),
          attributes: log.attributes.prefix(maxAttributes).map {
            bounded(key: $0.key, value: $0.value)
          },
          span: span),
        contextOf: contextOf,
        weight: contextOf == nil ? Estimated(sampledAt: rate) : Estimated(weight: 0)))
  }
  let ordered = lines.enumerated().sorted {
    ($0.element.line.at, $0.offset) < ($1.element.line.at, $1.offset)
  }
  .map(\.element)
  let kept = Array(
    appBinaries.lazy.filter { $0.utf8.count <= maxBinaryNameBytes }.prefix(maxAppBinaries))
  let device = [launch.osVersion, launch.deviceModel]
  return IngestPlan(
    batchID: batchID, instance: instance,
    service: service, release: release, counts: counts,
    startsSession: counts && batch.launchStart, sampled: launch.sampled, rate: rate,
    debugIDs: debugIDs, mapIDLeftOut: mapIDLeftOut, lines: ordered, operations: operations,
    reports: reports,
    unreadable: unreadable,
    launch: ReportLaunch(
      osVersion: beginning(of: launch.osVersion, atMost: maxDeviceTextBytes),
      deviceModel: beginning(of: launch.deviceModel, atMost: maxDeviceTextBytes),
      appBinaries: kept, sampledAt: launch.sampled ? rate : nil),
    appBinariesLeftOut: appBinaries.count - kept.count,
    deviceTextsCut: device.count { $0.utf8.count > maxDeviceTextBytes },
    attributesLeftOut: batch.records.reduce(0) { sum, record in
      switch record {
      case .line(let line): sum + max(0, line.attributes.count - maxAttributes)
      case .operation(let operation): sum + max(0, operation.attributes.count - maxAttributes)
      case .androidExit, .metricKitDiagnostic, .loggedError: sum
      }
    })
}

/// What became of a record of the batch, as a line that names it for its problem asks.
private enum PlacedRecord {
  /// No problem, so no line is its context.
  case line
  case leftOut
  case kept(ContextTarget)
}

/// The report a record is, `place` its place in the batch; nil of one that names a release of its own past
/// `maxReleaseTextBytes`, which is left out: under the launch's it would be another's.
private func planned(
  _ record: API.BatchRecord, place: Int, instance: String, batchID: String,
  launchRelease: ReleaseName, threshold: Severity
) throws(IngestRefusal) -> PlannedReport? {
  switch record {
  case .androidExit(let exit):
    return try plannedExit(
      exit, instance: instance, launchRelease: launchRelease,
      parameter: "records[\(place)].androidExit")
  case .metricKitDiagnostic(let diagnostic):
    return planDiagnostic(diagnostic.payloadJSON, launchRelease: launchRelease)
  case .loggedError(let logged):
    let kept = try stored(
      logged, threshold: threshold, parameter: "records[\(place)].loggedError")
    return PlannedReport(
      kind: .loggedError, release: launchRelease,
      dedupeKey: "logged:\(instance):\(batchID):\(place)",
      body: encoded(kept), loggedAt: Timestamp(clampingMilliseconds: kept.atMilliseconds))
  case .line, .operation:
    fatalError("record \(place) of the batch \(batchID) is no report, and was planned as one")
  }
}

/// The report of an exit record, nil of one that names a release past `maxReleaseTextBytes`.
func plannedExit(
  _ exit: API.AndroidExit, instance: String, launchRelease: ReleaseName, parameter: String
) throws(IngestRefusal) -> PlannedReport? {
  guard isBounded(exit.releaseVersion, exit.releaseBuild) else { return nil }
  let stored = try stored(exit, parameter: parameter)
  // the trace's own size: a tombstone's fields are a step each, at least 2 bytes apart
  var budget = WorkBudget(reading: stored.trace?.count ?? 0)
  return planExit(kept(stored, budget: &budget), instance: instance, launchRelease: launchRelease)
}

/// What a settings call writes: the install it names among its release's, when production.
public struct SettingsPlan: Equatable, Sendable {
  public var instance: String
  public var service: AppPlatform
  public var release: ReleaseName
  public var counts: Bool
}

public func plan(_ call: API.GetSettings.Input) throws(IngestRefusal) -> SettingsPlan {
  // the release's debug ids are its launches': a settings call says where to send, and names no binary
  let (service, _, _, _) = try program(call.platform, parameter: "platform")
  return SettingsPlan(
    instance: try lowercaseUUID(call.installID, parameter: "installID"), service: service,
    release: ReleaseName(
      version: try releaseText(call.version, parameter: "version"),
      build: try releaseText(call.build, parameter: "build")),
    counts: call.environment == .production)
}

/// The service a platform names, the debug ids of the app's own it says, whether it said an R8 map id that is none, and the
/// app's binaries on iOS.
func program(_ platform: API.Platform, parameter: String) throws(IngestRefusal) -> (
  AppPlatform, [DebugID], mapIDLeftOut: Bool, [String]
) {
  switch platform {
  case .ios(let build):
    let executable = try lowercaseUUID(
      build.executableUUID, parameter: "\(parameter).ios.executableUUID")
    return (.ios, [DebugID(kind: .machO, id: executable)], false, build.appBinaries)
  case .android(let build):
    guard let sent = build.r8MapID else { return (.android, [], false, []) }
    guard let id = DebugID(kind: .r8Mapping, sent: sent) else { return (.android, [], true, []) }
    return (.android, [id], false, [])
  }
}

private func planned(_ operation: API.Operation, place: Int) throws(IngestRefusal)
  -> PlannedOperation
{
  let parameter = "records[\(place)].operation"
  guard !operation.name.isEmpty else {
    throw .empty(parameter: "\(parameter).name")
  }
  guard operation.durationMs >= 0 else {
    throw .under(parameter: "\(parameter).durationMs", value: operation.durationMs, least: 0)
  }
  guard operation.count >= 1 else {
    throw .under(parameter: "\(parameter).count", value: Int64(operation.count), least: 1)
  }
  let outcome: OperationOutcome = try word(
    operation.outcome.rawValue, of: API.OperationOutcome.known.map(\.rawValue),
    parameter: "\(parameter).outcome")
  return PlannedOperation(
    name: bounded(operation.name, to: maxNameBytes),
    span: SpanRef(
      traceID: try hexID(
        operation.traceID, digits: traceIDDigits, parameter: "\(parameter).traceID"),
      spanID: try hexID(operation.spanID, digits: spanIDDigits, parameter: "\(parameter).spanID")),
    parentSpanID: try operation.parentSpanID.map { id throws(IngestRefusal) in
      try hexID(id, digits: spanIDDigits, parameter: "\(parameter).parentSpanID")
    },
    startedAt: try timestamp(operation.start, parameter: "\(parameter).start"),
    durationMicroseconds: microseconds(milliseconds: operation.durationMs),
    outcome: outcome,
    reason: outcome == .failed ? operation.reason.map { bounded($0, to: maxValueBytes) } : nil,
    attributes: operation.attributes.prefix(maxAttributes).map {
      bounded(key: $0.key, value: $0.value)
    },
    count: operation.count)
}

/// A duration the wire said in milliseconds, held to what Int64 microseconds can say.
private func microseconds(milliseconds: Int64) -> Int64 {
  let (product, overflow) = milliseconds.multipliedReportingOverflow(by: 1_000)
  return overflow ? .max : product
}

/// A trace or span id: exactly `digits` lowercase hex digits, as the W3C's `traceparent` writes them.
func hexID(_ text: String, digits: Int, parameter: String) throws(IngestRefusal) -> String {
  guard text.utf8.count == digits,
    text.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
  else {
    throw .notAnID(parameter: parameter, value: text, hexDigits: digits)
  }
  return text
}

/// A UUID the SDK wrote, in the lowercase the server keeps every id in.
func lowercaseUUID(_ text: String, parameter: String) throws(IngestRefusal) -> String {
  guard let uuid = UUID(uuidString: text) else {
    throw .notAUUID(parameter: parameter, value: text)
  }
  return uuid.uuidString.lowercased()
}

/// The server's own value of a word of the wire's closed set, refused where it is none of the `known` that its field may have, or
/// the server does not know it: vigil's own type may have more words than the field.
func word<Known: RawRepresentable<String>>(
  _ value: String, of known: [String], parameter: String
) throws(IngestRefusal) -> Known {
  guard known.contains(value), let word = Known(rawValue: value) else {
    throw .unknownWord(parameter: parameter, value: value, known: known)
  }
  return word
}

/// A time the wire said, at the millisecond it said, refused past what a `Timestamp` holds.
func timestamp(_ date: Date, parameter: String) throws(IngestRefusal) -> Timestamp {
  Timestamp(rawValue: try milliseconds(date, parameter: parameter) * 1_000)
}

/// A time as the milliseconds since the epoch the server counts in.
private func milliseconds(_ date: Date, parameter: String) throws(IngestRefusal) -> Int64 {
  guard let milliseconds = Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded()),
    Timestamp(exactMilliseconds: milliseconds) != nil
  else {
    throw .timeOutOfRange(parameter: parameter, date: date)
  }
  return milliseconds
}

/// The exit record as the server keeps it, `parameter` naming it in the batch: its time in milliseconds, its trace
/// decoded and its numbers in Android's 32 bits.
private func stored(_ exit: API.AndroidExit, parameter: String) throws(IngestRefusal) -> AndroidExit
{
  func int32(_ value: Int, _ field: String) throws(IngestRefusal) -> Int32 {
    guard let narrow = Int32(exactly: value) else {
      throw .notInt32(parameter: "\(parameter).\(field)", value: value)
    }
    return narrow
  }
  var trace: Data?
  if let text = exit.traceBase64 {
    guard let bytes = Data(base64Encoded: text) else {
      throw .notBase64(parameter: "\(parameter).traceBase64")
    }
    trace = bytes
  }
  return AndroidExit(
    releaseVersion: exit.releaseVersion, releaseBuild: exit.releaseBuild,
    reason: try int32(exit.reason, "reason"), status: try int32(exit.status, "status"),
    importance: try int32(exit.importance, "importance"), pssKB: exit.pssKB, rssKB: exit.rssKB,
    atMilliseconds: try milliseconds(exit.at, parameter: "\(parameter).at"),
    description: exit.description.map { bounded($0, to: maxValueBytes) },
    processName: bounded(exit.processName, to: maxValueBytes), pid: try int32(exit.pid, "pid"),
    trace: trace, javaStackTrace: exit.javaStackTrace.map { bounded($0, to: maxStackBytes) })
}

/// The logged error as the server keeps it, `parameter` naming it in the batch.
private func stored(_ logged: API.LoggedError, threshold: Severity, parameter: String)
  throws(IngestRefusal) -> LoggedError
{
  let severity: Severity = try word(
    logged.severity.rawValue, of: API.LogSeverity.known.map(\.rawValue),
    parameter: "\(parameter).severity")
  guard severity >= threshold else {
    throw .underTheThreshold(
      parameter: "\(parameter).severity", severity: logged.severity.rawValue,
      threshold: threshold.rawValue)
  }
  guard logged.count >= 1 else {
    throw .under(parameter: "\(parameter).count", value: Int64(logged.count), least: 1)
  }
  return LoggedError(
    atMilliseconds: try milliseconds(logged.at, parameter: "\(parameter).at"),
    severity: severity, message: bounded(logged.message, to: maxMessageBytes), count: logged.count,
    site: try site(logged.site, parameter: "\(parameter).site"))
}

/// Where an app's error was logged, each name in its bound.
func site(_ sent: API.LogSite, parameter: String) throws(IngestRefusal) -> LoggedError.Site {
  switch sent {
  case .swift(let swift):
    return .swift(
      bounded(SourceFrame(fileID: swift.fileID, function: swift.function, line: swift.line)))
  case .jvm(let jvm):
    guard !jvm.frames.isEmpty else {
      throw .empty(parameter: "\(parameter).jvm.frames")
    }
    // Java writes an unknown line as a negative number
    return .jvm(
      jvm.frames.prefix(maxSiteFrames).map {
        LoggedError.JVMFrame(
          className: bounded($0.className, to: maxSourceNameBytes),
          method: bounded($0.method, to: maxSourceNameBytes),
          file: $0.file.map { bounded($0, to: maxSourceNameBytes) },
          line: $0.line.flatMap { $0 >= 0 ? $0 : nil })
      })
  }
}

/// The JSON of a report's body that the server keeps. Its types are vigil's own, whose keys and whose depth no caller
/// chooses, and every text of a caller's in one is a value, so there is none that `OneRPCWire.json` refuses.
func encoded(_ value: some Encodable) -> Data {
  do {
    return try OneRPCWire.json(of: value, nameOfTheWhole: "the \(type(of: value))")
  } catch {
    fatalError("a body to keep is not written as JSON: \(error)")
  }
}

/// The release a report names itself, nil when it names none: a version or a build left out or empty, which no
/// registration could name either.
private func named(version: String?, build: String?) -> ReleaseName? {
  guard let version, let build, !version.isEmpty, !build.isEmpty else { return nil }
  return ReleaseName(version: version, build: build)
}

/// Whether a version and a build that a report names could be a release's.
private func isBounded(_ version: String?, _ build: String?) -> Bool {
  [version, build].allSatisfy { ($0?.utf8.count ?? 0) <= maxReleaseTextBytes }
}

private func planExit(_ exit: AndroidExit, instance: String, launchRelease: ReleaseName)
  -> PlannedReport
{
  let release = named(version: exit.releaseVersion, build: exit.releaseBuild) ?? launchRelease
  return PlannedReport(
    kind: .androidExit, release: release,
    dedupeKey: "exit:\(instance):\(exit.pid):\(exit.atMilliseconds)", body: encoded(exit),
    loggedAt: nil)
}

func planDiagnostic(_ payloadJSON: String, launchRelease: ReleaseName) -> PlannedReport? {
  // JSON written in the batch's: a mark it wrote as an escape is none in the batch
  let body = withoutLongMarkRuns(inJSON: Data(payloadJSON.utf8))
  var budget = WorkBudget(decodingJSON: body.count)
  let read = release(ofDiagnostic: body, budget: &budget)
  let named: ReleaseName
  switch read {
  case .named(let name):
    guard isBounded(name.version, name.build) else { return nil }
    named = name
  // stored under the launch's, and the worker, which reads the release too, makes no crash of it
  case .unnamed, .unread: named = launchRelease
  }
  let digest = lowercaseHex(SHA256.hash(data: body))
  return PlannedReport(
    kind: .metricKitDiagnostic, release: named, isReleaseUnread: read == .unread,
    dedupeKey: "diagnostic:\(digest)", body: body, loggedAt: nil)
}
