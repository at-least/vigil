import CraftedInputs
import Domain
import Foundation
import Ingest
import Reports
import Testing
import VigilWire

func at(_ milliseconds: Int64) -> Date {
  Date(timeIntervalSince1970: Double(milliseconds) / 1000)
}

/// An iOS launch's first batch: a line and a MetricKit payload.
func iosBatch() -> API.SendRecords.Input {
  API.SendRecords.Input(
    batchID: "0B6F3A5E-6C1D-4E5F-9A7B-2C3D4E5F6A7B",
    launch: API.Launch(
      installID: "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f", version: "1.4.0", build: "212",
      environment: .production, osVersion: "18.2", deviceModel: "iPhone17,3",
      platform: .ios(
        API.IOSBuild(
          executableUUID: "1C7F4B6F-7D2E-4F60-8B8C-3D4E5F6A7B8C",
          appBinaries: ["Shop", "Shop Kit"])),
      sampled: true, rate: 1, threshold: .error),
    launchStart: true,
    records: [
      line(at: 1_765_400_000_123, .warn, "a line"),
      .metricKitDiagnostic(
        API.MetricKitDiagnostic(
          payloadJSON: #"{"crashDiagnostics":[],"timeStampBegin":"2026-12-10 21:59:00"}"#)),
    ])
}

/// A line record, sent of itself, or as the context of the record at `contextOf`.
func line(
  at milliseconds: Int64, _ severity: API.LogSeverity, _ message: String, contextOf: Int? = nil
) -> API.BatchRecord {
  .line(
    API.LogLine(
      at: at(milliseconds), severity: severity, message: message, attributes: [], traceID: nil,
      spanID: nil, contextOf: contextOf))
}

/// A debug Android launch's first batch: a line, then a crash with its planted release and Java stack (record 1), and
/// an ANR (record 2).
func androidBatch() -> API.SendRecords.Input {
  API.SendRecords.Input(
    batchID: "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d",
    launch: API.Launch(
      installID: "2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b", version: "1.4.0", build: "212",
      environment: .debug, osVersion: "14", deviceModel: "Pixel 8",
      platform: .android(
        API.AndroidBuild(
          r8MapID: "d479b6fe91574ba3eb5b70275e974d8639661a59bdf110192b2292039bfa5c50")),
      sampled: true, rate: 1, threshold: .error),
    launchStart: true,
    records: [
      line(at: 1_765_400_000_001, .fatal, "checkout failed"),
      .androidExit(
        API.AndroidExit(
          releaseVersion: "1.3.9", releaseBuild: "211", reason: 4, status: 0, importance: 100,
          pssKB: 1024, rssKB: 2048, at: at(1_765_399_990_000), description: "crash",
          processName: "com.example.shop", pid: 4242, traceBase64: "AAEC/w==",
          javaStackTrace: "java.lang.IllegalStateException: x\n\tat a.b(C.kt:1)")),
      .androidExit(
        API.AndroidExit(
          reason: 6, status: 0, importance: 400, pssKB: 0, rssKB: 0, at: at(1_765_399_990_500),
          processName: "com.example.shop", pid: 4243)),
    ])
}

extension API.SendRecords.Input {
  /// Changes the exit record at `index` of the batch's records.
  mutating func changeExit(_ index: Int, _ change: (inout API.AndroidExit) -> Void) throws {
    let held: API.AndroidExit? =
      if case .androidExit(let exit) = records[index] { exit } else { nil }
    var exit = try #require(held, "record \(index) is no exit record")
    change(&exit)
    records[index] = .androidExit(exit)
  }
}

/// A batch's id is asked before its records are read: each logged error's key would hold one, however long it is.
@Test func aBatchIDThatIsNoneIsRefusedBeforeItsRecords() throws {
  var batch = iosBatch()
  batch.batchID = "x"
  batch.records = [
    .loggedError(
      API.LoggedError(
        at: Date(timeIntervalSince1970: 1_765_400_000), severity: .error, message: "m", count: 0,
        site: .swift(API.SwiftSite(fileID: "f", function: "g", line: 1))))
  ]
  // the record is refused too, for its count of 0, when it is read
  #expect(throws: IngestRefusal.notAUUID(parameter: "batchID", value: "x")) { try plan(batch) }
}

/// Each past its bound is left out and counted, and the batch is planned as any: no name of a file is cut, as another
/// binary's might begin so.
@Test func aLaunchsListAndTextsAreKeptToTheirBounds() throws {
  var batch = iosBatch()
  let longest = String(repeating: "b", count: maxBinaryNameBytes)
  let names = [longest + "b", longest] + (0..<maxAppBinaries).map { "Kit\($0)" }
  batch.launch.platform = .ios(
    API.IOSBuild(executableUUID: UUID().uuidString, appBinaries: names))
  // a scalar of three bytes stands across the bound of the second
  batch.launch.osVersion = String(repeating: "1", count: maxDeviceTextBytes)
  batch.launch.deviceModel = String(repeating: "購", count: 100)
  let planned = try plan(batch)
  #expect(planned.launch.appBinaries == Array(names[1...maxAppBinaries]))
  #expect(planned.appBinariesLeftOut == 2)
  #expect(planned.launch.osVersion == batch.launch.osVersion)
  #expect(planned.launch.deviceModel == String(repeating: "購", count: 85))
  #expect(planned.deviceTextsCut == 1)
  #expect(planned.reports.count == 1)
}

@Test func anIOSBatchPlansItsSessionLineAndDiagnosticWithItsIdsLowercase() throws {
  let planned = try plan(iosBatch())
  #expect(planned.batchID == "0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b")
  #expect(planned.instance == "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f")
  #expect(planned.release == ReleaseName(version: "1.4.0", build: "212"))
  #expect(planned.counts)
  #expect(planned.startsSession)
  #expect(planned.launch.appBinaries == ["Shop", "Shop Kit"])
  #expect(
    planned.lines == [
      PlannedLine(
        line: Line(
          at: Timestamp(rawValue: 1_765_400_000_123_000), severity: .warn, message: "a line"),
        contextOf: nil, weight: Estimated(weight: 1))
    ])
  #expect(planned.sampled)
  #expect(planned.rate == .whole)
  #expect(planned.launch.sampledAt == .whole)
  #expect(planned.reports.map(\.kind) == [.metricKitDiagnostic])
  #expect(planned.reports.map(\.release) == [planned.release])
  #expect(planned.unreadable == 0)
}

@Test func anExitRecordIsOfItsPlantedReleaseAndKeyedByInstallPidAndTime() throws {
  let planned = try plan(androidBatch())
  #expect(planned.counts == false)
  #expect(
    planned.debugIDs == [
      DebugID(
        kind: .r8Mapping, id: "d479b6fe91574ba3eb5b70275e974d8639661a59bdf110192b2292039bfa5c50")
    ])
  #expect(planned.reports.map(\.kind) == [.androidExit, .androidExit])
  #expect(
    planned.reports.map(\.release) == [
      ReleaseName(version: "1.3.9", build: "211"), ReleaseName(version: "1.4.0", build: "212"),
    ])
  #expect(
    planned.reports.map(\.dedupeKey) == [
      "exit:2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b:4242:1765399990000",
      "exit:2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b:4243:1765399990500",
    ])
  let stored = try JSONDecoder().decode(AndroidExit.self, from: planned.reports[0].body)
  #expect(stored.trace == Data([0, 1, 2, 255]))
  #expect(stored.javaStackTrace == "java.lang.IllegalStateException: x\n\tat a.b(C.kt:1)")
}

@Test func aBuildR8DidNotProcessNamesNoMapID() throws {
  var batch = androidBatch()
  batch.launch.platform = .android(API.AndroidBuild())
  #expect(try plan(batch).debugIDs == [])
}

/// A native crash's tombstone is stored without the process's logcat tail, which debuggerd writes into it and vigil
/// does not keep; an ANR's text dump is stored whole.
@Test func aNativeCrashsTombstoneIsStoredWithoutTheProcesssLogs() throws {
  var batch = androidBatch()
  // a tombstone of a tid and a logcat tail (log_buffers, 18: a buffer's name, 1, and a message, 2, whose text is 7)
  let tid = Protobuf.varint(6, 7)
  let logs = Protobuf.message(
    18,
    Protobuf.message(1, Array("main".utf8))
      + Protobuf.message(2, Protobuf.message(7, Array("password hunter2".utf8))))
  let dump = Data("----- pid 4243 at 2026-01-01 -----\n".utf8)
  let trace = Data(tid + logs).base64EncodedString()
  try batch.changeExit(1) {
    $0.reason = 5
    $0.traceBase64 = trace
  }
  try batch.changeExit(2) { $0.traceBase64 = dump.base64EncodedString() }
  let stored = try plan(batch).reports.map {
    try JSONDecoder().decode(AndroidExit.self, from: $0.body).trace
  }
  let keptTrace = try #require(stored.first ?? nil, "the native crash's stored trace")
  #expect(Array(keptTrace) == tid)
  #expect(stored.last == dump)
}

@Test func aDiagnosticIsOfTheReleaseItsPayloadNames() throws {
  var batch = iosBatch()
  let payload =
    #"{"crashDiagnostics":[{"diagnosticMetaData":{"appVersion":"1.3.9","appBuildVersion":"200"}}]}"#
  batch.records = [.metricKitDiagnostic(API.MetricKitDiagnostic(payloadJSON: payload))]
  let report = try #require(try plan(batch).reports.first)
  #expect(report.release == ReleaseName(version: "1.3.9", build: "200"))
  #expect(report.body == Data(payload.utf8))
  #expect(report.dedupeKey.count == "diagnostic:".count + 64)
}

/// A diagnostic's JSON stands in the batch's as a text, where a mark written as an escape is none.
@Test func aDiagnosticsRunOfEscapedCombiningMarksIsCut() throws {
  func payload(_ marks: Int) -> String {
    #"{"crashDiagnostics":[],"x\#(String(repeating: #"\u0301"#, count: marks))":1}"#
  }
  var batch = iosBatch()
  batch.records = [.metricKitDiagnostic(API.MetricKitDiagnostic(payloadJSON: payload(31)))]
  let report = try #require(try plan(batch).reports.first)
  #expect(report.body == Data(payload(30).utf8))
}

@Test func onlyAProductionLaunchsFirstBatchCountsItsSession() throws {
  var batch = iosBatch()
  batch.launch.environment = .debug
  #expect(try plan(batch).counts == false)
  #expect(try plan(batch).startsSession == false)
  batch.launch.environment = API.Environment(rawValue: "a word a later SDK sends")
  #expect(try plan(batch).counts == false)
  batch.launch.environment = .production
  batch.launchStart = false
  #expect(try plan(batch).startsSession == false)
}

/// An installed app sends these words for good: a case renamed in sdk/swift/Schema/v1 keeps its word as its raw value,
/// or the batches of every build before it count nothing, lose their lines or are refused.
@Test func theWordsInstalledAppsSendStayAsTheyAre() throws {
  let environments: [API.Environment] = [.debug, .production]
  #expect(environments.map(\.rawValue) == ["debug", "production"])
  let severities: [API.LogSeverity] = [.info, .warn, .error, .fatal]
  #expect(severities.map(\.rawValue) == ["info", "warn", "error", "fatal"])
  var batch = iosBatch()
  batch.records = severities.map { line(at: 1, $0, "x") }
  #expect(try plan(batch).lines.map(\.line.severity) == [.info, .warn, .error, .fatal])
  let outcomes: [API.OperationOutcome] = [.ok, .failed]
  #expect(outcomes.map(\.rawValue) == ["ok", "failed"])
}

/// The keys every installed app's batch has, no more. This fails when sdk/swift/Schema/v1 gains a field that is no
/// `T?`: installed apps do not send it, so each of their batches would be answered 400 and deleted. Write the field
/// `T?`; never add its key here.
@Test func aBatchOfTheKeysInstalledAppsSendIsStillTaken() throws {
  let sent = #"""
    {"batchID":"0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b",
     "launch":{"installID":"2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b","version":"1.4.0","build":"212",
       "environment":"production","osVersion":"14","deviceModel":"Pixel 8","platform":{"android":{}},
       "sampled":true,"rate":1,"threshold":"error"},
     "launchStart":true,
     "records":[{"line":{"at":1765400000001,"severity":"info","message":"a line","attributes":[]}},
       {"operation":{"name":"checkout","traceID":"4bf92f3577b34da6a3ce929d0e0e4736","spanID":"00f067aa0ba902b7",
         "start":1765400000002,"durationMs":120,"outcome":"ok","attributes":[],"count":1}},
       {"androidExit":{"reason":6,"status":0,"importance":400,"pssKB":0,"rssKB":0,"at":1765399990500,
       "processName":"com.example.shop","pid":4243}},
       {"metricKitDiagnostic":{"payloadJSON":"{\"crashDiagnostics\":[]}"}}]}
    """#
  var batch = try JSONDecoder().decode(API.SendRecords.Input.self, from: Data(sent.utf8))
  let planned = try plan(batch)
  #expect(planned.lines.count == 1)
  #expect(planned.operations.count == 1)
  #expect(planned.reports.count == 2)
  let ios =
    #"{"ios":{"executableUUID":"1c7f4b6f-7d2e-4f60-8b8c-3d4e5f6a7b8c","appBinaries":["Shop"]}}"#
  batch.launch.platform = try JSONDecoder().decode(API.Platform.self, from: Data(ios.utf8))
  #expect(try plan(batch).launch.appBinaries == ["Shop"])
}

/// A severity added to sdk/swift/Schema/v1 alone compiles, and its lines would be dropped as unreadable: Domain's
/// Severity takes it too.
@Test func aLineOfEverySeverityTheAPINamesIsKept() throws {
  var batch = iosBatch()
  batch.records = API.LogSeverity.known.map { line(at: 1, $0, $0.rawValue) }
  let planned = try plan(batch)
  #expect(planned.lines.map(\.line.message) == API.LogSeverity.known.map(\.rawValue))
  #expect(planned.unreadable == 0)
}

@Test func linesAreInTimeOrderAndOnesOfAnUnknownSeverityCounted() throws {
  var batch = iosBatch()
  batch.records = [
    line(at: 3, .info, "c"),
    line(at: 2, API.LogSeverity(rawValue: "trace"), "b"),
    line(at: 1, .info, "a"),
    line(at: 3, .error, "d"),
  ]
  let planned = try plan(batch)
  #expect(planned.lines.map(\.line.message) == ["a", "c", "d"])
  #expect(planned.unreadable == 1)
}

@Test func aTimePastInt64MicrosecondsIsRefused() throws {
  var batch = iosBatch()
  // near the last millisecond Int64 microseconds hold (9_223_372_036_854_775), and under 2^53, where a Date's Double
  // still holds each millisecond
  let late: Int64 = 9_000_000_000_000_000
  batch.records = [line(at: late, .info, "a")]
  #expect(try plan(batch).lines.map(\.line.at) == [Timestamp(rawValue: late * 1_000)])
  let past = Int64.max / 1_000 + 1_000
  batch.records.append(line(at: past, .info, "b"))
  #expect(
    throws: IngestRefusal.timeOutOfRange(parameter: "records[1].line.at", date: at(past))
  ) {
    try plan(batch)
  }
  let farthest = Date(timeIntervalSince1970: 1e300)
  batch.records[1] = .line(
    API.LogLine(
      at: farthest, severity: .info, message: "b", attributes: [], traceID: nil, spanID: nil,
      contextOf: nil))
  #expect(throws: IngestRefusal.timeOutOfRange(parameter: "records[1].line.at", date: farthest)) {
    try plan(batch)
  }
}

@Test func idsThatAreNoUUIDsAreRefused() {
  var batch = iosBatch()
  batch.launch.platform = .ios(API.IOSBuild(executableUUID: "", appBinaries: []))
  #expect(
    throws: IngestRefusal.notAUUID(parameter: "launch.platform.ios.executableUUID", value: "")
  ) {
    try plan(batch)
  }
  batch = iosBatch()
  batch.batchID = "batch-1"
  #expect(throws: IngestRefusal.notAUUID(parameter: "batchID", value: "batch-1")) {
    try plan(batch)
  }
  batch = iosBatch()
  batch.launch.installID = ""
  #expect(throws: IngestRefusal.notAUUID(parameter: "launch.installID", value: "")) {
    try plan(batch)
  }
}

@Test func aBatchOfNoReleaseIsRefused() {
  for parameter in ["launch.version", "launch.build"] {
    var batch = androidBatch()
    if parameter == "launch.version" {
      batch.launch.version = ""
    } else {
      batch.launch.build = ""
    }
    #expect(throws: IngestRefusal.empty(parameter: parameter)) { try plan(batch) }
  }
}

@Test func anExitRecordsTraceThatIsNoBase64AndNumbersPast32BitsAreRefused() throws {
  var batch = androidBatch()
  try batch.changeExit(2) { $0.traceBase64 = "not base64!" }
  #expect(throws: IngestRefusal.notBase64(parameter: "records[2].androidExit.traceBase64")) {
    try plan(batch)
  }
  batch = androidBatch()
  try batch.changeExit(1) { $0.pid = Int(Int32.max) + 1 }
  #expect(
    throws: IngestRefusal.notInt32(
      parameter: "records[1].androidExit.pid", value: Int(Int32.max) + 1)
  ) {
    try plan(batch)
  }
  batch = androidBatch()
  try batch.changeExit(1) { $0.reason = Int(Int32.min) - 1 }
  #expect(
    throws: IngestRefusal.notInt32(
      parameter: "records[1].androidExit.reason", value: Int(Int32.min) - 1)
  ) {
    try plan(batch)
  }
}

@Test func theWindowAdmitsItsLimitEachSecondAndNamesTheFirstRefusal() {
  var window = RateWindow(second: 10)
  let first = (0..<3).map { _ in window.admit(at: 10, limit: 2) }
  #expect(first == [.admitted, .admitted, .refusedFirst])
  #expect(window.admit(at: 10, limit: 2) == .refused)
  #expect(window.admit(at: 11, limit: 2) == .admitted)
}

@Test func refusalsAreSaidOnceASecondWithTheirCountSinceTheLastLine() {
  var tally = RefusalTally()
  #expect(tally.count(at: 10) == 1)
  #expect(tally.count(at: 10) == nil)
  #expect(tally.count(at: 10) == nil)
  // the two the line of second 10 did not say, and this one
  #expect(tally.count(at: 12) == 3)
  #expect(tally.count(at: 13) == 1)
}

/// `release_installs` is never swept, so it keeps this and not the install's id: it names no install, and one install's
/// digests of two releases show nothing in common. Another formula would also count every install again and deploy a
/// release twice.
@Test func anInstallIsKeptAsADigestThatNamesNoInstall() {
  let install = "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f"
  #expect(installDigest(install, of: ReleaseID(rawValue: 7)) == 2_133_360_979_135_540_053)
  #expect(installDigest(install, of: ReleaseID(rawValue: 8)) != 2_133_360_979_135_540_053)
}

func loggedError(_ severity: API.LogSeverity = .error, site: API.LogSite) -> API.BatchRecord {
  .loggedError(
    API.LoggedError(
      at: at(1_765_400_000_500), severity: severity, message: "order 41 failed", count: 3,
      site: site))
}

@Test func aLoggedErrorIsAReportOfTheLaunchsReleaseWithItsSite() throws {
  var batch = androidBatch()
  batch.records = [
    loggedError(
      site: .jvm(
        API.JVMSite(frames: [
          API.JVMFrame(className: "a.b", method: "c", file: "r8-map-id-d4", line: 3),
          API.JVMFrame(className: "a.d", method: "e", file: nil, line: -2),
        ])))
  ]
  let planned = try plan(batch)
  #expect(planned.reports.map(\.kind) == [.loggedError])
  #expect(planned.reports.map(\.release) == [planned.release])
  let stored = try JSONDecoder().decode(LoggedError.self, from: planned.reports[0].body)
  #expect(stored.atMilliseconds == 1_765_400_000_500)
  #expect(stored.severity == .error)
  #expect(stored.count == 3)
  // Java writes an unknown line as a negative number
  #expect(
    stored.site
      == .jvm([
        LoggedError.JVMFrame(className: "a.b", method: "c", file: "r8-map-id-d4", line: 3),
        LoggedError.JVMFrame(className: "a.d", method: "e", file: nil, line: nil),
      ]))
}

/// The SDK sends no more, so what is past them is a crafted call's.
@Test func aLoggedErrorsSiteKeepsItsInnermostFrames() throws {
  var batch = androidBatch()
  batch.records = [
    loggedError(
      site: .jvm(
        API.JVMSite(
          frames: (1...11).map {
            API.JVMFrame(className: "a.b", method: "c", file: nil, line: $0)
          })))
  ]
  let body = try plan(batch).reports[0].body
  guard case .jvm(let frames) = try JSONDecoder().decode(LoggedError.self, from: body).site else {
    Issue.record("no JVM site")
    return
  }
  #expect(frames.map(\.line) == Array(1...8))
}

/// A logged error is sent at the launch's threshold and above: `warn` is one where the threshold is `warn`, and none
/// where it is `error`.
@Test func aLoggedErrorUnderItsLaunchsThresholdOrWithNoFrameIsRefused() throws {
  var batch = iosBatch()
  batch.records = [
    loggedError(
      .warn, site: .swift(API.SwiftSite(fileID: "Shop/A.swift", function: "f()", line: 1)))
  ]
  #expect(
    throws: IngestRefusal.underTheThreshold(
      parameter: "records[0].loggedError.severity", severity: "warn", threshold: "error")
  ) {
    try plan(batch)
  }
  batch.launch.threshold = .warn
  #expect(try plan(batch).reports.map(\.kind) == [.loggedError])
  batch.launch.threshold = API.LogSeverity(rawValue: "trace")
  #expect(
    throws: IngestRefusal.unknownWord(
      parameter: "launch.threshold", value: "trace", known: ["info", "warn", "error", "fatal"])
  ) {
    try plan(batch)
  }
  batch.launch.threshold = .error
  batch.records = [loggedError(site: .jvm(API.JVMSite(frames: [])))]
  #expect(throws: IngestRefusal.empty(parameter: "records[0].loggedError.site.jvm.frames")) {
    try plan(batch)
  }
}

/// An operation record of `outcome`, `durationMs` long.
func operation(
  _ name: String = "checkout", outcome: API.OperationOutcome = .ok, durationMs: Int64 = 120,
  reason: String? = nil, count: Int = 1,
  traceID: String = "4bf92f3577b34da6a3ce929d0e0e4736", spanID: String = "00f067aa0ba902b7"
) -> API.BatchRecord {
  .operation(
    API.Operation(
      name: name, traceID: traceID, spanID: spanID, parentSpanID: nil, start: at(1_765_400_000_200),
      durationMs: durationMs, outcome: outcome, reason: reason,
      attributes: [API.Attribute(key: "screen", value: "cart")], count: count))
}

/// An install outside the sample sends a problem with the lines before it as its context: those lines weigh 0, so
/// they count nothing, and name the problem they came with by its place among the plan's reports or operations. A
/// sampled install's line weighs the inverse of its rate.
@Test func aContextLineCountsNothing() throws {
  var batch = androidBatch()
  batch.launch.sampled = false
  batch.launchStart = false
  batch.records = [
    line(at: 1, .info, "opened the cart", contextOf: 2),
    operation(outcome: .failed, reason: "timeout"),
    batch.records[1],
    line(at: 2, .warn, "slow answer", contextOf: 1),
  ]
  let planned = try plan(batch)
  #expect(planned.lines.map(\.weight) == [Estimated(weight: 0), Estimated(weight: 0)])
  #expect(planned.lines.map(\.contextOf) == [.report(0), .operation(0)])
  #expect(planned.launch.sampledAt == nil)
  batch = iosBatch()
  batch.launch.rate = 0.25
  #expect(try plan(batch).lines.map(\.weight) == [Estimated(weight: 4)])
}

/// What a launch outside the sample may send is its problems and their context: a line of its own, or a session, would
/// count where it was never sampled. A sampled launch sends every record of itself, so it names no context.
@Test func aContextIsAProblemOfTheBatchSentByALaunchOutsideTheSample() {
  var batch = iosBatch()
  batch.launch.sampled = false
  #expect(throws: IngestRefusal.sessionOutsideTheSample(parameter: "launchStart")) {
    try plan(batch)
  }
  batch.launchStart = false
  #expect(throws: IngestRefusal.outsideTheSample(parameter: "records[0].line")) {
    try plan(batch)
  }
  let refused: [([API.BatchRecord], IngestRefusal)] = [
    // a line is no problem
    (
      [line(at: 1, .info, "a", contextOf: 1), line(at: 2, .info, "b", contextOf: 0)],
      .contextOfNoProblem(parameter: "records[0].line.contextOf", place: 1)
    ),
    // past the batch's records
    (
      [operation(outcome: .failed), line(at: 2, .info, "b", contextOf: 7)],
      .contextOfNoProblem(parameter: "records[1].line.contextOf", place: 7)
    ),
  ]
  for (records, refusal) in refused {
    batch.records = records
    #expect(throws: refusal) { try plan(batch) }
  }
  batch = iosBatch()
  batch.records = [operation(outcome: .failed), line(at: 1, .info, "a", contextOf: 0)]
  #expect(throws: IngestRefusal.contextFromTheSample(parameter: "records[1].line.contextOf")) {
    try plan(batch)
  }
}

/// A rate is a fraction from the least a service samples at to 1: one outside it would weigh a record nothing, or less than
/// itself, or more than a sum of weights has room for. That the service held it is the store's to say
/// (`everyRateReplacedInTheLastTwoDaysIsStillTaken`).
@Test func aBatchWhoseRateIsNoFractionIsRefused() throws {
  var batch = iosBatch()
  for rate in [0, -0.25, 1e-300, 0.000_000_9, 1.5, Double.nan, Double.infinity] {
    batch.launch.rate = rate
    let thrown = #expect(throws: IngestRefusal.self) { try plan(batch) }
    guard case .notARate(let parameter, let value)? = thrown else {
      Issue.record(
        "a launch at the rate \(rate) is to be refused as no rate (notARate), and is \(String(describing: thrown))"
      )
      continue
    }
    #expect(parameter == "launch.rate")
    #expect(value.isNaN ? rate.isNaN : value == rate)
  }
  // an install outside the sample still says a rate, the one it was decided at
  batch.launch.rate = 0.1
  batch.launch.sampled = false
  batch.launchStart = false
  batch.records = []
  #expect(try plan(batch).rate == SamplingRate(rawValue: 0.1))
}

/// Trace and span ids are the W3C's: 32 and 16 lowercase hex digits, a line's pair sent together or not at all.
@Test func aTraceOrSpanIDOfTheWrongShapeIsRefused() {
  var batch = iosBatch()
  let refused: [(API.BatchRecord, IngestRefusal)] = [
    (
      operation(traceID: "4BF92F3577B34DA6A3CE929D0E0E4736"),
      .notAnID(
        parameter: "records[0].operation.traceID", value: "4BF92F3577B34DA6A3CE929D0E0E4736",
        hexDigits: 32)
    ),
    (
      operation(spanID: "00f067aa0ba902"),
      .notAnID(parameter: "records[0].operation.spanID", value: "00f067aa0ba902", hexDigits: 16)
    ),
    (
      .line(
        API.LogLine(
          at: at(1), severity: .info, message: "a", attributes: [],
          traceID: "4bf92f3577b34da6a3ce929d0e0e4736", spanID: nil, contextOf: nil)),
      .halfASpan(parameter: "records[0].line.spanID")
    ),
    (
      .line(
        API.LogLine(
          at: at(1), severity: .info, message: "a", attributes: [], traceID: nil,
          spanID: "00f067aa0ba902b7", contextOf: nil)),
      .halfASpan(parameter: "records[0].line.traceID")
    ),
  ]
  for (record, refusal) in refused {
    batch.records = [record]
    #expect(throws: refusal) { try plan(batch) }
  }
}

/// An operation is kept as it ended: its duration in microseconds, a reason only beside a failure, and a count of one
/// at least. An outcome this server does not know is refused, as what it would weigh is not known.
@Test func anOperationIsPlannedAsItEnded() throws {
  var batch = iosBatch()
  batch.records = [
    operation(durationMs: 120, reason: "said of an ok one", count: 1),
    operation(
      "pay", outcome: .failed, durationMs: 9, reason: "card declined", count: 4,
      spanID: "00f067aa0ba902b8"),
  ]
  let planned = try plan(batch).operations
  #expect(planned.map(\.durationMicroseconds) == [120_000, 9_000])
  #expect(planned.map(\.outcome) == [.ok, .failed])
  #expect(planned.map(\.reason) == [nil, "card declined"])
  #expect(planned.map(\.count) == [1, 4])
  #expect(
    planned.map(\.attributes) == [[Attribute(key: "screen", value: "cart")]] + [
      [Attribute(key: "screen", value: "cart")]
    ])
  #expect(planned.map(\.span.spanID) == ["00f067aa0ba902b7", "00f067aa0ba902b8"])
  batch.records = [operation(count: 0)]
  #expect(throws: IngestRefusal.under(parameter: "records[0].operation.count", value: 0, least: 1))
  {
    try plan(batch)
  }
  batch.records = [operation(durationMs: -1)]
  #expect(
    throws: IngestRefusal.under(parameter: "records[0].operation.durationMs", value: -1, least: 0)
  ) {
    try plan(batch)
  }
  batch.records = [operation(outcome: API.OperationOutcome(rawValue: "cancelled"))]
  #expect(
    throws: IngestRefusal.unknownWord(
      parameter: "records[0].operation.outcome", value: "cancelled", known: ["ok", "failed"])
  ) {
    try plan(batch)
  }
}

/// A sampled operation that is no problem stands for 1/rate; a failed one and one past its budget are problems, each
/// 1. Every operation an install outside the sample sends is a problem, each 1, though this server's budget find it
/// within: the install judged it by the budget it held, which `service set` may have changed since, and a refusal
/// would drop the batch's reports with it.
@Test func anOperationsWeightIsSetByWhatItIs() throws {
  let quarter = try #require(SamplingRate(rawValue: 0.25))
  var batch = iosBatch()
  batch.records = [
    operation(durationMs: 100), operation(outcome: .failed, durationMs: 100),
    operation(durationMs: 801),
  ]
  let planned = try plan(batch).operations
  let budget = OperationBudget(operation: "checkout", milliseconds: 800)
  func weights(sampled: Bool, budget: OperationBudget?) -> [Double] {
    planned.map { weight(of: $0, sampled: sampled, rate: quarter, budget: budget).weight }
  }
  #expect(weights(sampled: true, budget: budget) == [4, 1, 1])
  #expect(weights(sampled: true, budget: nil) == [4, 1, 4])
  #expect(weights(sampled: false, budget: budget) == [1, 1, 1])
  #expect(weights(sampled: false, budget: nil) == [1, 1, 1])
}

/// A settings call names its install and the release it runs, by its platform's service: a production one counts
/// the install, which a debug build never does. Its platform's ids are still read, so a wrong one is refused.
@Test func aSettingsCallNamesItsInstallAndRelease() throws {
  let call = API.GetSettings.Input(
    installID: "5D1C9E0A-3B2F-4C8D-9E7A-1F2B3C4D5E6F", version: "1.4.0", build: "212",
    environment: .production,
    platform: .ios(
      API.IOSBuild(executableUUID: "1C7F4B6F-7D2E-4F60-8B8C-3D4E5F6A7B8C", appBinaries: [])))
  let planned = try plan(call)
  #expect(planned.instance == "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f")
  #expect(planned.service == .ios)
  #expect(planned.release == ReleaseName(version: "1.4.0", build: "212"))
  #expect(planned.counts)
  var debug = call
  debug.environment = .debug
  #expect(try plan(debug).counts == false)
  var bad = call
  bad.platform = .ios(API.IOSBuild(executableUUID: "x", appBinaries: []))
  #expect(throws: IngestRefusal.notAUUID(parameter: "platform.ios.executableUUID", value: "x")) {
    try plan(bad)
  }
  bad = call
  bad.build = ""
  #expect(throws: IngestRefusal.empty(parameter: "build")) { try plan(bad) }
}

/// An empty version or build names no release, as one left out does: `POST /api/v1/releases` could never register it.
@Test func anExitRecordsEmptyReleaseIsTheLaunchs() throws {
  for (version, build) in [("", ""), ("1.3.9", ""), ("", "211")] {
    var batch = androidBatch()
    try batch.changeExit(1) {
      $0.releaseVersion = version
      $0.releaseBuild = build
    }
    let planned = try plan(batch)
    #expect(
      planned.reports.map(\.release) == [planned.release, planned.release], "\(version) \(build)")
  }
}

@Test func aDiagnosticsEmptyReleaseIsTheLaunchs() throws {
  for (version, build) in [("", ""), ("1.3.9", ""), ("", "200")] {
    var batch = iosBatch()
    let payload =
      #"{"crashDiagnostics":[{"diagnosticMetaData":{"appVersion":"\#(version)","appBuildVersion":"\#(build)"}}]}"#
    batch.records = [.metricKitDiagnostic(API.MetricKitDiagnostic(payloadJSON: payload))]
    let planned = try plan(batch)
    #expect(planned.reports.map(\.release) == [planned.release], "\(version) \(build)")
  }
}

/// A payload is of the release of the diagnostic that is read of it, its first crash, and of no other's: one that cannot be
/// read is stored under the launch's and counted, never in silence, and one that names none is the launch's. Where there is
/// no crash, the first of its other diagnostics that names a release names the payload's.
@Test func aPayloadIsOfTheReleaseOfTheCrashThatIsRead() throws {
  func planned(_ payload: String) throws -> (release: ReleaseName, unread: Int) {
    var batch = iosBatch()
    batch.records = [.metricKitDiagnostic(API.MetricKitDiagnostic(payloadJSON: payload))]
    let plan = try plan(batch)
    let report = try #require(plan.reports.first)
    #expect(report.body == Data(payload.utf8))
    return (report.release, plan.releasesUnread)
  }
  let launched = try plan(iosBatch()).release
  let unread = #"{"diagnosticMetaData":{"appVersion":7,"appBuildVersion":"200"}}"#
  let named = #"{"diagnosticMetaData":{"appVersion":"1.3.9","appBuildVersion":"200"}}"#
  for payload in [
    "no JSON", "[1]", #"{"crashDiagnostics":7}"#, #"{"crashDiagnostics":[7]}"#,
    #"{"crashDiagnostics":[\#(unread)]}"#,
    #"{"crashDiagnostics":[\#(unread),\#(named)]}"#,
    #"{"crashDiagnostics":[\#(unread)],"hangDiagnostics":[\#(named)]}"#,
    #"{"crashDiagnostics":"none","hangDiagnostics":[\#(named)]}"#,
    #"{"hangDiagnostics":[{},\#(unread)]}"#,
  ] {
    #expect(try planned(payload) == (launched, 1), "\(payload)")
  }
  for payload in [
    #"{"crashDiagnostics":[\#(named),\#(unread)]}"#,
    #"{"crashDiagnostics":[\#(named)],"hangDiagnostics":7}"#,
    #"{"crashDiagnostics":[],"hangDiagnostics":[\#(unread),{},\#(named)]}"#,
    #"{"crashDiagnostics":null,"hangDiagnostics":7,"cpuExceptionDiagnostics":[\#(named)]}"#,
  ] {
    #expect(
      try planned(payload) == (ReleaseName(version: "1.3.9", build: "200"), 0), "\(payload)")
  }
  for payload in [
    "{}", #"{"crashDiagnostics":null}"#, #"{"crashDiagnostics":[{}]}"#,
    #"{"crashDiagnostics":[{}],"hangDiagnostics":[\#(named)]}"#,
    #"{"crashDiagnostics":[{},\#(named)],"hangDiagnostics":[\#(unread)]}"#,
  ] {
    #expect(try planned(payload) == (launched, 0), "\(payload)")
  }
}

/// The longest payload that a batch can bring is read for its release, as the worker reads it for its crash.
@Test func thePayloadOfAWholeBatchNamesItsRelease() throws {
  let (head, tail) = (
    #"{"crashDiagnostics":[{"diagnosticMetaData":{"appVersion":"1.3.9","appBuildVersion":"200"}}],"padding":""#,
    #""}"#
  )
  let padding = String(
    repeating: "a", count: batchLimitBytes - head.utf8.count - tail.utf8.count)
  var batch = iosBatch()
  batch.records = [
    .metricKitDiagnostic(API.MetricKitDiagnostic(payloadJSON: head + padding + tail))
  ]
  let planned = try plan(batch)
  #expect(planned.releasesUnread == 0)
  #expect(planned.reports.map(\.release) == [ReleaseName(version: "1.3.9", build: "200")])
}

/// A severity this server does not know is refused as a word it does not know, naming those it does, as the launch's
/// threshold is: whether it is under the threshold is not known.
@Test func aLoggedErrorOfAnUnknownSeverityIsRefusedNamingTheKnownOnes() throws {
  var batch = iosBatch()
  batch.records = [
    loggedError(
      API.LogSeverity(rawValue: "critical"),
      site: .swift(API.SwiftSite(fileID: "Shop/A.swift", function: "f()", line: 1)))
  ]
  #expect(
    throws: IngestRefusal.unknownWord(
      parameter: "records[0].loggedError.severity", value: "critical",
      known: ["info", "warn", "error", "fatal"])
  ) {
    try plan(batch)
  }
}

/// Each report has a file of its own, so a batch holds so many at the most: those past them are left out and counted, with
/// the lines that were sent for them, and what the others hold is stored as it was sent.
@Test func aBatchKeepsItsFirstReportsAndCountsTheOthers() throws {
  var batch = iosBatch()
  batch.launchStart = false
  batch.launch.sampled = false
  let site = API.LogSite.swift(API.SwiftSite(fileID: "Shop/Pay.swift", function: "pay()", line: 1))
  let past = 5
  batch.records =
    (0..<maxReportsPerBatch + past).map { _ in loggedError(site: site) } + [
      line(at: 1_765_400_000_000, .info, "of the last kept", contextOf: maxReportsPerBatch - 1),
      line(at: 1_765_400_000_001, .info, "of the first left out", contextOf: maxReportsPerBatch),
    ]
  let planned = try plan(batch)
  #expect(planned.reports.count == maxReportsPerBatch)
  #expect(planned.reports.last?.dedupeKey.hasSuffix(":\(maxReportsPerBatch - 1)") == true)
  #expect(planned.lines.map(\.line.message) == ["of the last kept"])
  #expect(planned.lines.map(\.contextOf) == [.report(maxReportsPerBatch - 1)])
  #expect(planned.unreadable == past + 1)
}

/// A cut version or build would be another release's, so one past the most is refused, in a batch as in a settings call.
@Test func aVersionOrABuildPastTheMostIsRefused() throws {
  let longest = String(repeating: "7", count: maxReleaseTextBytes)
  var batch = iosBatch()
  (batch.launch.version, batch.launch.build) = (longest, longest)
  #expect(try plan(batch).release == ReleaseName(version: longest, build: longest))
  batch.launch.build += "7"
  #expect(throws: IngestRefusal.tooLong(parameter: "launch.build", bytes: 1_025, most: 1_024)) {
    try plan(batch)
  }
  batch.launch.version += "77"
  #expect(throws: IngestRefusal.tooLong(parameter: "launch.version", bytes: 1_026, most: 1_024)) {
    try plan(batch)
  }
  let call = API.GetSettings.Input(
    installID: batch.launch.installID, version: longest, build: longest + "7",
    environment: .production, platform: batch.launch.platform)
  #expect(throws: IngestRefusal.tooLong(parameter: "build", bytes: 1_025, most: 1_024)) {
    try plan(call)
  }
}

/// It would else be stored as the launch's: it is left out with the lines sent as its context, and the others are kept.
@Test func aReportThatNamesAReleasePastTheMostIsLeftOut() throws {
  let long = String(repeating: "7", count: maxReleaseTextBytes + 1)
  var batch = androidBatch()
  batch.launch.sampled = false
  batch.launchStart = false
  try batch.changeExit(1) { $0.releaseBuild = long }
  batch.records[0] = line(at: 1_765_400_000_001, .fatal, "checkout failed", contextOf: 1)
  batch.records.append(line(at: 1_765_400_000_002, .fatal, "it hung", contextOf: 2))
  batch.records.append(
    .metricKitDiagnostic(
      API.MetricKitDiagnostic(
        payloadJSON:
          #"{"crashDiagnostics":[{"diagnosticMetaData":{"appVersion":"\#(long)","appBuildVersion":"1"}}]}"#
      )))
  let planned = try plan(batch)
  #expect(planned.reports.map(\.dedupeKey) == ["exit:\(planned.instance):4243:1765399990500"])
  #expect(planned.lines.map(\.line.message) == ["it hung"])
  #expect(planned.lines.map(\.contextOf) == [.report(0)])
  #expect(planned.unreadable == 3)
}

/// An R8 map id that has the form of none is left out and said, and the batch is planned as any.
@Test func aMapIDThatIsNoneIsLeftOut() throws {
  for (sent, isID) in [
    ("d4", true), (String(repeating: "f", count: 128), true),
    (String(repeating: "f", count: 129), false), ("", false), ("D4", false), ("d4\n", false),
  ] {
    var batch = androidBatch()
    batch.launch.platform = .android(API.AndroidBuild(r8MapID: sent))
    let planned = try plan(batch)
    #expect(planned.debugIDs == (isID ? [DebugID(kind: .r8Mapping, id: sent)] : []))
    #expect(planned.mapIDLeftOut == !isID)
  }
}

/// Every cause is kept with its type and its message before a frame is, and each exception's innermost frames before any
/// has more: a short one keeps all of its own, and the long ones share what is left.
@Test func everyExceptionOfAReportIsKeptBeforeAnyHasAllItsFrames() {
  func thrown(_ type: String, frames: Int) -> Thrown {
    Thrown(
      type: type, message: String(repeating: "m", count: 1_000),
      frames: (0..<frames).map {
        .source(SourceFrame(fileID: "F.swift", function: type, line: $0))
      })
  }
  var read = Resolved(
    outcome: .crash, unreadTrace: nil,
    exceptions: [
      thrown("Thrown", frames: maxFramesPerException), thrown("Short", frames: 3),
      thrown("Longer", frames: maxFramesPerException), thrown("Root", frames: 600),
    ])
  // what its reader left out
  read.exceptions[1].framesLeftOut = 7
  read.exceptions[3].causesLeftOut = 2
  let stored = kept(read).resolved
  #expect(stored.exceptions.map(\.type) == ["Thrown", "Short", "Longer", "Root"])
  #expect(stored.exceptions[1].framesLeftOut == 7)
  #expect(stored.causesLeftOut == 2)
  #expect(stored.exceptions.map(\.message) == read.exceptions.map(\.message))
  let counts = stored.exceptions.map(\.frames.count)
  #expect(counts[1] == 3)
  #expect(counts[3] == 600)
  #expect(counts[0] - counts[2] <= 1)
  #expect(counts[2] > 600)
  #expect(stored.frameCount == read.frameCount)
  #expect(stored.framesLeftOut == read.frameCount - counts.reduce(0, +))
  #expect(stored.framesLeftOut > 0)
  let innermost = zip(stored.exceptions, read.exceptions).map { $1.frames.starts(with: $0.frames) }
  #expect(innermost == [true, true, true, true])
}

/// Each method that a frame may be is held to the bounds of a frame of its own.
@Test func eachChoiceOfAFrameIsKeptToTheBoundsOfAFrame() throws {
  let long = String(repeating: "n", count: maxSourceNameBytes + 1)
  func read(methods: Int, name: String) -> Resolved {
    Resolved(
      outcome: .crash, unreadTrace: nil,
      exceptions: [
        Thrown(
          type: "E", message: nil,
          frames: Array(
            repeating: .javaChoice(
              JavaChoice(
                methods: Array(
                  repeating: JavaChoice.Method(
                    className: name, method: name, file: name, lines: [1], linesLeftOut: 0),
                  count: methods), methodsLeftOut: 7, mayBeNone: true, naming: .asSent)),
            count: 1_000))
      ])
  }
  let stored = try #require(kept(read(methods: 4, name: long)).resolved.exceptions.first)
  guard case .javaChoice(let choice)? = stored.frames.first else {
    Issue.record("no choice is kept: \(stored.frames.count) frames")
    return
  }
  #expect(choice.methods.count == 4)
  #expect(choice.methodsLeftOut == 7)
  #expect(choice.mayBeNone)
  for method in choice.methods {
    for name in [method.className, method.method, method.file] {
      #expect(name == bounded(long, to: maxSourceNameBytes))
    }
    #expect(method.lines == [1])
  }
  // four methods take the room of four frames
  let counts = [1, 4].map {
    kept(read(methods: $0, name: long)).resolved.exceptions[0].frames.count
  }
  #expect(counts[0] == maxReadReportBytes / (3 * choice.methods[0].file.utf8.count + 256))
  #expect(counts[1] == counts[0] / 4)
  #expect(stored.framesLeftOut == 1_000 - counts[1])
}
