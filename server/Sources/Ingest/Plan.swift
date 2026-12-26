import Budget
import Crypto
public import Domain
public import Foundation
import MarkRuns
import Reports
import VigilWire

/// The most reports of an app's batch that are kept, the first it lists: each has a body, a file flushed to the disk by
/// itself. The apps' SDKs seal a batch at as many records. A guess, measured on no app.
public let maxReportsPerBatch = 100

/// The most binaries of its own an iOS app's launch is kept with, the first it lists: the SDK lists the executable, then
/// each embedded framework's, of which an app has some tens. A frame in one left out is read as the platform's are, so its
/// report is kept and its group told by its other frames. The list is stored once for a batch and once for a release, and
/// read for each report: one of this length, of the longest names, in 0.2 ms on an Intel Core Ultra 7 270K Plus.
public let maxAppBinaries = 500

/// The most UTF-8 bytes kept of a launch's OS version and of its device model: a
/// phone says some ten.
public let maxDeviceTextBytes = 256

public struct PlatformReport: Equatable, Sendable {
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
}

/// Why a batch is refused: answered 400, which tells the SDK to drop it. `parameter` is the field's path in the batch,
/// as its JSON names it (`launch.startedAt`).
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
  /// A trace or span id that is not the lowercase hex digits of its length.
  case notAnID(parameter: String, value: String, hexDigits: Int)
  /// A count or a duration under the least it can be.
  case under(parameter: String, value: Int64, least: Int64)
  /// A count or a duration past the most it can be.
  case over(parameter: String, value: Int, most: Int)
  /// A word of a closed set (an outcome, a logged error's severity) this server does not know: what it
  /// would mean is not known.
  case unknownWord(parameter: String, value: String, known: [String])
  /// A server's service that is no name (`isName`), as it stands in the commands an answer prints, or an app's: a
  /// server's batch would write into that app's service.
  case notAServersName(parameter: String, value: String)
}

/// How many hex digits a trace id and a span id are.
let traceIDDigits = 32
let spanIDDigits = 16

/// The report of an exit record, nil of one that names a release past `maxReleaseTextBytes`.
func plannedExit(
  _ exit: API.AndroidExit, instance: String, launchRelease: ReleaseName, parameter: String
) throws(IngestRefusal) -> PlatformReport? {
  guard isBounded(exit.releaseVersion, exit.releaseBuild) else { return nil }
  let stored = try stored(exit, parameter: parameter)
  // the trace's own size: a tombstone's fields are a step each, at least 2 bytes apart
  var budget = WorkBudget(reading: stored.trace?.count ?? 0)
  return planExit(kept(stored, budget: &budget), instance: instance, launchRelease: launchRelease)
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
  -> PlatformReport
{
  let release = named(version: exit.releaseVersion, build: exit.releaseBuild) ?? launchRelease
  return PlatformReport(
    kind: .androidExit, release: release,
    dedupeKey: "exit:\(instance):\(exit.pid):\(exit.atMilliseconds)", body: encoded(exit))
}

func planDiagnostic(_ payloadJSON: String, launchRelease: ReleaseName) -> PlatformReport? {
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
  return PlatformReport(
    kind: .metricKitDiagnostic, release: named, isReleaseUnread: read == .unread,
    dedupeKey: "diagnostic:\(digest)", body: body)
}
