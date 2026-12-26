import CraftedInputs
import Domain
import Foundation
import Reports
import Testing
import VigilWire

@testable import Ingest

// What a batch of `SendBatch` is planned as: which of it is refused, which left out, and by which time it stands.

private let arrival = Timestamp(rawValue: 1_765_400_000_000_000)
private let day: Int64 = 86_400_000_000
private let install = "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f"

/// So many microseconds before the arrival.
private func ago(_ microseconds: Int64) -> Date {
  Date(timeIntervalSince1970: Double(arrival.rawValue - microseconds) / 1_000_000)
}

private func batch(_ records: [API.AppRecord], sentAt: Date = ago(0)) -> API.SendBatch.Input {
  API.SendBatch.Input(
    batchID: "9A8B7C6D-5e4f-4a3b-8c2d-1e0f9a8b7c6d", sentAt: sentAt,
    launch: API.AppLaunch(
      installID: install, version: "3.1", build: "310", environment: .production, osVersion: "16",
      deviceModel: "Pixel 10", platform: .android(API.AndroidBuild()), startedAt: ago(0)),
    launchStart: false, records: records)
}

private func run(
  _ outcome: API.Outcome = .ok, name: String = "checkout", start: Date = ago(0),
  microseconds: Int64 = 1, before: [API.LineBefore] = []
) -> API.AppRecord {
  .operation(
    API.AppOperation(
      name: name, traceID: "0af7651916cd43dd8448eb211c80319c", spanID: "b7ad6b7169203331",
      start: start, durationMicroseconds: microseconds, outcome: outcome, before: before))
}

private func line(_ message: String, _ severity: API.LogSeverity = .info, attributes: Int = 0)
  -> API.LineBefore
{
  API.LineBefore(
    at: ago(0), severity: severity, message: message,
    attributes: (0..<attributes).map { API.Attribute(key: "\($0)", value: "v") })
}

private let site = API.LogSite.swift(API.SwiftSite(fileID: "a/b.swift", function: "f()", line: 1))

private func error(
  _ site: API.LogSite, _ severity: API.ErrorSeverity = .error, trace: String? = nil
) -> API.AppRecord {
  .loggedError(
    API.AppError(
      at: ago(0), severity: severity, message: "order 41 failed", attributes: [], count: 3,
      site: site, traceID: trace, before: []))
}

private func diagnostic(_ payload: String) -> API.AppRecord {
  .metricKitDiagnostic(
    API.AppDiagnostic(
      at: ago(0), diagnostic: API.MetricKitDiagnostic(payloadJSON: payload), before: []))
}

private func exit(_ change: (inout API.AndroidExit) -> Void = { _ in }) -> API.AppRecord {
  var exit = API.AndroidExit(
    reason: 4, status: 0, importance: 100, pssKB: 1_024, rssKB: 2_048, at: ago(10_000_000),
    processName: "com.example.shop", pid: 4242)
  change(&exit)
  return .androidExit(API.AppExit(exit: exit, before: []))
}

private func exitStored(_ report: PlannedReport) throws -> AndroidExit {
  guard case .file(let body) = report.content else {
    throw NoSuchContent(content: "\(report.content)")
  }
  return try JSONDecoder().decode(AndroidExit.self, from: body)
}

private func launch(of batch: PlannedBatch) throws -> PlannedLaunch {
  guard case .app(let launch) = batch.sender else {
    throw NoSuchContent(content: "\(batch.sender)")
  }
  return launch
}

private struct NoSuchContent: Error {
  var content: String
}

/// Seven days before the arrival is taken and a microsecond more is not, whatever the clock says; one ahead is of the arrival.
@Test func aRecordIsTakenForSevenDaysByTheCorrectedClock() throws {
  // an hour behind
  let hour: Int64 = 3_600_000_000
  let planned = try plan(
    batch(
      [
        run(start: ago(oldestRecordTaken + hour)),
        run(start: ago(oldestRecordTaken + hour + 1_000)),
        run(start: ago(hour - 5_000)),
      ], sentAt: ago(hour)), arrival: arrival)
  #expect(planned.runs.map(\.at) == [arrival.adding(-oldestRecordTaken), arrival])
  #expect(planned.leftOut.tooOld == 1)
  #expect(planned.leftOut.unreadable == 0)
}

/// A clock that says no year of ours is an error of a known size like any other, up to the ends of what a time holds.
@Test(arguments: [-62_135_596_800.0, 0, 253_402_300_799]) func aClockFarOffIsSetRight(
  seconds: Double
) throws {
  let sent = Date(timeIntervalSince1970: seconds)
  let planned = try plan(
    batch([run(start: sent.addingTimeInterval(-60))], sentAt: sent), arrival: arrival)
  #expect(planned.runs.map(\.at) == [arrival.adding(-60_000_000)])
  let never = Date(timeIntervalSince1970: .infinity)
  #expect(throws: IngestRefusal.timeOutOfRange(parameter: "sentAt", date: never)) {
    try plan(batch([], sentAt: never), arrival: arrival)
  }
}

/// The newest 50 lines stand with a problem, each held to its bounds; one of a severity that is none is left out and the
/// others stand.
@Test func theNewestLinesStandWithAProblem() throws {
  let sent =
    (1...60).map { line("line \($0)", attributes: $0 == 60 ? maxAttributes + 3 : 0) }
    + [line("odd", API.LogSeverity(rawValue: "loud"))]
  let planned = try plan(batch([run(.failed, before: sent)]), arrival: arrival)
  let before = try #require(planned.runs.first?.before)
  #expect(before.map(\.message) == (12...60).map { "line \($0)" })
  #expect(before.last?.attributes.count == maxAttributes)
  #expect(planned.leftOut.linesBefore == 12)
  #expect(planned.leftOut.attributes == 3)
}

/// What cannot be counted costs itself alone, and what it had left out goes with it.
@Test func aRecordThatIsNoneIsLeftOutAlone() throws {
  let bad: [API.AppRecord] = [
    run(name: ""), run(microseconds: -1), run(microseconds: maxRunMicroseconds + 1),
    run(API.Outcome(rawValue: "lost"), before: (0...60).map { line("\($0)") }),
  ]
  let planned = try plan(batch(bad + [run(microseconds: maxRunMicroseconds)]), arrival: arrival)
  #expect(planned.runs.map(\.durationMicroseconds) == [maxRunMicroseconds])
  #expect(planned.leftOut.unreadable == bad.count)
  #expect(planned.leftOut.linesBefore == 0)
}

/// An app's run is of its install, as the device that its server hears of says it, so the one is joined to the other.
@Test func anAppsRunIsItsInstalls() throws {
  let planned = try plan(batch([run()]), arrival: arrival)
  #expect(planned.runs.first?.caller == "device:\(install)")
  #expect(planned.runs.first?.kind == .app)
  #expect(planned.batchID == "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d")
}

/// No more reports than a batch is kept with, as each is a row with its lines; what else it sent is taken.
@Test func aBatchHasAMostOfReports() throws {
  let sent = Array(repeating: error(site), count: maxReportsPerBatch + 4) + [run()]
  let planned = try plan(batch(sent), arrival: arrival)
  #expect(planned.reports.count == maxReportsPerBatch)
  #expect(Set(planned.reports.map(\.dedupeKey)).count == maxReportsPerBatch)
  #expect(planned.leftOut.unreadable == 4)
  #expect(planned.runs.count == 1)
}

/// An error's own attributes are held to a line's bounds, as its line, which had them, stays on the phone.
@Test func anErrorsAttributesAreBoundedAsALines() throws {
  let long = String(repeating: "v", count: maxValueBytes + 1)
  let sent = (0..<maxAttributes + 3).map { API.Attribute(key: "\($0)", value: long) }
  let planned = try plan(
    batch([
      .loggedError(
        API.AppError(
          at: ago(0), severity: .error, message: "m", attributes: sent, count: 1,
          site: site, before: []))
    ]), arrival: arrival)
  let kept = try #require(planned.reports.first?.attributes)
  #expect(kept.map(\.key) == (0..<maxAttributes).map { "\($0)" })
  #expect(kept.allSatisfy { $0.value.utf8.count <= maxValueBytes && $0.value.hasSuffix("_bytes") })
  #expect(planned.leftOut.attributes == 3)
}

/// What an app's SDK threw away is a record like any other: one of a word, a count or a time that is none, or of too long ago,
/// is left out and counted, and adds nothing to what was thrown away.
@Test func whatAnAppThrewAwayIsReadAsEveryRecord() throws {
  func dropped(_ what: String, _ count: Int, _ time: Date = ago(0)) -> API.AppRecord {
    .dropped(API.Dropped(at: time, what: API.DroppedKind(rawValue: what), count: count))
  }
  let planned = try plan(
    batch([
      dropped("batches", 2), dropped("lines", 3, ago(oldestRecordTaken)), dropped("records", 0),
      dropped("batches", .max), dropped("lines", -1), dropped("phones", 1),
      dropped("batches", 1, Date(timeIntervalSince1970: .infinity)),
      dropped("batches", 5, ago(oldestRecordTaken + 1_000)),
    ]), arrival: arrival)
  var expected = LeftOut()
  expected.droppedBatches = 2 + maxStoredCount
  expected.droppedLines = 3
  expected.unreadable = 3
  expected.tooOld = 1
  #expect(planned.leftOut == expected)
}

/// The names of its binaries past their bound, the texts of the device that were cut and a diagnostic whose own release does
/// not read are counted, and cost their batch nothing.
@Test func whatIsCutOfALaunchIsCounted() throws {
  let longest = String(repeating: "b", count: maxBinaryNameBytes)
  let names = [longest + "b", longest] + (0..<maxAppBinaries).map { "Kit\($0)" }
  // the first reads and names none
  var sent = batch([diagnostic("{}"), diagnostic("no JSON"), run()])
  sent.launch.platform = .ios(API.IOSBuild(executableUUID: UUID().uuidString, appBinaries: names))
  sent.launch.osVersion = String(repeating: "1", count: maxDeviceTextBytes)
  sent.launch.deviceModel = String(repeating: "購", count: 100)
  let planned = try plan(sent, arrival: arrival)
  let launch = try launch(of: planned)
  #expect(launch.launch.appBinaries == Array(names[1...maxAppBinaries]))
  #expect(launch.launch.deviceModel == String(repeating: "購", count: 85))
  #expect(planned.reports.count == 2)
  #expect(planned.runs.count == 1)
  var expected = LeftOut()
  expected.appBinaries = 2
  expected.deviceTextsCut = 1
  expected.releasesUnread = 1
  #expect(planned.leftOut == expected)
}

/// An app says a word for good: a case renamed in sdk/swift/Schema/v1 keeps its word as its raw value, or the batches of every
/// build before it count nothing or lose their records.
@Test func theWordsInstalledAppsSendStayAsTheyAre() throws {
  #expect(API.Environment.known.map(\.rawValue) == ["debug", "production"])
  #expect(API.LogSeverity.known.map(\.rawValue) == ["info", "warn", "error", "fatal"])
  #expect(API.ErrorSeverity.known.map(\.rawValue) == ["error", "fatal"])
  #expect(API.Outcome.known.map(\.rawValue) == ["ok", "refused", "failed"])
  #expect(API.DroppedKind.known.map(\.rawValue) == ["batches", "records", "lines"])
}

/// A word added to sdk/swift/Schema/v1 alone compiles, and what says it would be left out as unreadable: Domain's types take it too.
@Test func everyWordTheAPINamesIsTaken() throws {
  let lines = API.LogSeverity.known.map { line($0.rawValue, $0) }
  let planned = try plan(
    batch(
      API.Outcome.known.map { run($0, before: lines) }
        + API.ErrorSeverity.known.map { error(site, $0) }), arrival: arrival)
  #expect(planned.runs.map(\.outcome.rawValue) == API.Outcome.known.map(\.rawValue))
  #expect(planned.runs.first?.before.map(\.message) == API.LogSeverity.known.map(\.rawValue))
  #expect(planned.reports.count == API.ErrorSeverity.known.count)
  #expect(planned.leftOut == LeftOut())
}

/// The keys every installed app's batch has, no more. This fails when sdk/swift/Schema/v1 gains a field that is no
/// `T?`: installed apps do not send it, so each of their batches would be answered 400 and deleted. Write the field
/// `T?`; never add its key here.
@Test func aBatchOfTheKeysInstalledAppsSendIsStillTaken() throws {
  let sent = #"""
    {"batchID":"0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b","sentAt":1765400000000,
     "launch":{"installID":"2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b","version":"1.4.0","build":"212",
       "environment":"production","osVersion":"14","deviceModel":"Pixel 8","platform":{"android":{}},
       "startedAt":1765399990000},
     "launchStart":true,
     "records":[
       {"operation":{"name":"checkout","traceID":"4bf92f3577b34da6a3ce929d0e0e4736","spanID":"00f067aa0ba902b7",
         "start":1765399999000,"durationMicroseconds":120,"outcome":"ok","before":[]}},
       {"loggedError":{"at":1765399999000,"severity":"error","message":"m","attributes":[],"count":1,
         "site":{"jvm":{"frames":[{"className":"a.b","method":"c"}]}},"before":[]}},
       {"androidExit":{"exit":{"reason":6,"status":0,"importance":400,"pssKB":0,"rssKB":0,"at":1765399990500,
         "processName":"com.example.shop","pid":4243},"before":[]}},
       {"metricKitDiagnostic":{"at":1765399999000,"diagnostic":{"payloadJSON":"{\"crashDiagnostics\":[]}"},
         "before":[]}},
       {"lines":{"at":1765399999000,"lines":[{"at":1765399999000,"severity":"info","message":"a line",
         "attributes":[]}],"leftOut":0}},
       {"dropped":{"at":1765399999000,"what":"lines","count":3}}]}
    """#
  var batch = try JSONDecoder().decode(API.SendBatch.Input.self, from: Data(sent.utf8))
  let planned = try plan(batch, arrival: arrival)
  #expect(planned.runs.count == 1)
  #expect(
    planned.reports.map(\.kind) == [.loggedError, .androidExit, .metricKitDiagnostic, .lines])
  var expected = LeftOut()
  expected.droppedLines = 3
  #expect(planned.leftOut == expected)
  let ios =
    #"{"ios":{"executableUUID":"1c7f4b6f-7d2e-4f60-8b8c-3d4e5f6a7b8c","appBinaries":["Shop"]}}"#
  batch.launch.platform = try JSONDecoder().decode(API.Platform.self, from: Data(ios.utf8))
  #expect(try launch(of: plan(batch, arrival: arrival)).launch.appBinaries == ["Shop"])
}

/// Its ids are kept in lower case, however they were sent, and a batch that names none is refused.
@Test func whatNamesALaunchIsAnID() throws {
  var sent = batch([])
  sent.launch.installID = install.uppercased()
  sent.launch.platform = .ios(
    API.IOSBuild(
      executableUUID: "1C7F4B6F-7D2E-4F60-8B8C-3D4E5F6A7B8C", appBinaries: ["Shop", "Shop Kit"]))
  let planned = try plan(sent, arrival: arrival)
  #expect(planned.batchID == "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d")
  #expect(planned.instance == install)
  #expect(planned.service == "ios")
  let launch = try launch(of: planned)
  #expect(launch.debugIDs == [DebugID(kind: .machO, id: "1c7f4b6f-7d2e-4f60-8b8c-3d4e5f6a7b8c")])
  #expect(launch.launch.appBinaries == ["Shop", "Shop Kit"])
  sent.launch.platform = .ios(API.IOSBuild(executableUUID: "", appBinaries: []))
  #expect(
    throws: IngestRefusal.notAUUID(parameter: "launch.platform.ios.executableUUID", value: "")
  ) { try plan(sent, arrival: arrival) }
  sent = batch([])
  sent.batchID = "batch-1"
  #expect(throws: IngestRefusal.notAUUID(parameter: "batchID", value: "batch-1")) {
    try plan(sent, arrival: arrival)
  }
  sent = batch([])
  sent.launch.installID = ""
  #expect(throws: IngestRefusal.notAUUID(parameter: "launch.installID", value: "")) {
    try plan(sent, arrival: arrival)
  }
}

/// Nothing is counted without a release, and a cut version or build would be another's, so one past the most is refused.
@Test func aBatchOfNoReleaseOrOfOnePastTheMostIsRefused() throws {
  for (parameter, field) in [
    ("launch.version", \API.SendBatch.Input.launch.version),
    ("launch.build", \API.SendBatch.Input.launch.build),
  ] {
    var sent = batch([])
    sent[keyPath: field] = ""
    #expect(throws: IngestRefusal.empty(parameter: parameter)) { try plan(sent, arrival: arrival) }
    sent[keyPath: field] = String(repeating: "7", count: maxReleaseTextBytes)
    #expect(try !plan(sent, arrival: arrival).release.version.isEmpty)
    sent[keyPath: field] += "7"
    #expect(throws: IngestRefusal.tooLong(parameter: parameter, bytes: 1_025, most: 1_024)) {
      try plan(sent, arrival: arrival)
    }
  }
}

/// What a debug build or one of a later word sends counts nothing, and a launch is counted by its first batch alone.
@Test func onlyAProductionLaunchsFirstBatchCountsItsLaunch() throws {
  var sent = batch([])
  #expect(try plan(sent, arrival: arrival).counts)
  #expect(try launch(of: plan(sent, arrival: arrival)).began == nil)
  sent.launchStart = true
  #expect(try launch(of: plan(sent, arrival: arrival)).began == arrival)
  for environment in [.debug, API.Environment(rawValue: "a word a later SDK sends")] {
    sent.launch.environment = environment
    #expect(try !plan(sent, arrival: arrival).counts)
  }
}

/// An R8 map id that has the form of none is left out and said, and the batch is planned as any; a build that R8 did not process
/// names none.
@Test func aMapIDThatIsNoneIsLeftOut() throws {
  #expect(try launch(of: plan(batch([]), arrival: arrival)).debugIDs == [])
  for (named, isID) in [
    ("d4", true), (String(repeating: "f", count: 128), true),
    (String(repeating: "f", count: 129), false), ("", false), ("D4", false), ("d4\n", false),
  ] {
    var sent = batch([])
    sent.launch.platform = .android(API.AndroidBuild(r8MapID: named))
    let launch = try launch(of: plan(sent, arrival: arrival))
    #expect(launch.debugIDs == (isID ? [DebugID(kind: .r8Mapping, id: named)] : []))
    #expect(launch.mapIDLeftOut == !isID)
  }
}

@Test func anExitRecordIsOfItsPlantedReleaseAndKeyedByInstallPidAndTime() throws {
  let planned = try plan(
    batch([
      exit {
        ($0.releaseVersion, $0.releaseBuild) = ("1.3.9", "211")
        $0.traceBase64 = "AAEC/w=="
        $0.javaStackTrace = "java.lang.IllegalStateException: x\n\tat a.b(C.kt:1)"
      }, exit { $0.pid = 4243 },
    ]), arrival: arrival)
  #expect(planned.reports.map(\.kind) == [.androidExit, .androidExit])
  #expect(
    planned.reports.map(\.release) == [
      ReleaseName(version: "1.3.9", build: "211"), planned.release,
    ])
  #expect(
    planned.reports.map(\.dedupeKey) == [4242, 4243].map { "exit:\(install):\($0):1765399990000" })
  let stored = try exitStored(planned.reports[0])
  #expect(stored.trace == Data([0, 1, 2, 255]))
  #expect(stored.javaStackTrace == "java.lang.IllegalStateException: x\n\tat a.b(C.kt:1)")
}

/// A native crash's tombstone is stored without the process's logcat tail, which debuggerd writes into it and vigil
/// does not keep; an ANR's text dump is stored whole.
@Test func aNativeCrashsTombstoneIsStoredWithoutTheProcesssLogs() throws {
  // a tombstone of a tid and a logcat tail (log_buffers, 18: a buffer's name, 1, and a message, 2, whose text is 7)
  let tid = Protobuf.varint(6, 7)
  let logs = Protobuf.message(
    18,
    Protobuf.message(1, Array("main".utf8))
      + Protobuf.message(2, Protobuf.message(7, Array("password hunter2".utf8))))
  let dump = Data("----- pid 4243 at 2026-01-01 -----\n".utf8)
  let planned = try plan(
    batch([
      exit {
        $0.reason = 5
        $0.traceBase64 = Data(tid + logs).base64EncodedString()
      },
      exit {
        $0.reason = 6
        $0.pid = 4243
        $0.traceBase64 = dump.base64EncodedString()
      },
    ]), arrival: arrival)
  let traces = try planned.reports.map { try exitStored($0).trace }
  #expect(traces == [Data(tid), dump])
}

/// Of a report whose own release has a longer name than one may, whose trace is no base64, or that has a number past Android's 32
/// bits, nothing is kept: under the launch's release it would be another's, and the others stand.
@Test func anExitThatIsNoneIsLeftOutAlone() throws {
  let long = String(repeating: "7", count: maxReleaseTextBytes + 1)
  let bad = [
    exit { $0.releaseBuild = long }, exit { $0.traceBase64 = "not base64!" },
    exit { $0.pid = Int(Int32.max) + 1 }, exit { $0.reason = Int(Int32.min) - 1 },
    diagnostic(
      #"{"crashDiagnostics":[{"diagnosticMetaData":{"appVersion":"\#(long)","appBuildVersion":"1"}}]}"#
    ),
  ]
  let planned = try plan(batch(bad + [exit()]), arrival: arrival)
  #expect(planned.reports.count == 1)
  #expect(planned.leftOut.unreadable == bad.count)
}

/// An empty version or build names no release, as one left out does: `POST /api/v1/releases` could never register it.
@Test func aReportsEmptyReleaseIsTheLaunchs() throws {
  for (version, build) in [("", ""), ("1.3.9", ""), ("", "211")] {
    let payload =
      #"{"crashDiagnostics":[{"diagnosticMetaData":{"appVersion":"\#(version)","appBuildVersion":"\#(build)"}}]}"#
    let planned = try plan(
      batch([exit { ($0.releaseVersion, $0.releaseBuild) = (version, build) }, diagnostic(payload)]
      ),
      arrival: arrival)
    #expect(
      planned.reports.map(\.release) == [planned.release, planned.release], "\(version) \(build)")
  }
}

/// A diagnostic's JSON stands in the batch's as a text, where a mark written as an escape is none.
@Test func aDiagnosticsRunOfEscapedCombiningMarksIsCut() throws {
  func payload(_ marks: Int) -> String {
    #"{"crashDiagnostics":[],"x\#(String(repeating: #"\u0301"#, count: marks))":1}"#
  }
  let report = try #require(
    try plan(batch([diagnostic(payload(31))]), arrival: arrival).reports.first)
  #expect(report.content == .file(Data(payload(30).utf8)))
  #expect(report.dedupeKey.count == "diagnostic:".count + 64)
}

/// A payload is of the release of the diagnostic that is read of it, its first crash, and of no other's: one that cannot be
/// read is stored under the launch's and counted, never in silence, and one that names none is the launch's. Where there is
/// no crash, the first of its other diagnostics that names a release names the payload's.
@Test func aPayloadIsOfTheReleaseOfTheCrashThatIsRead() throws {
  func planned(_ payload: String) throws -> (release: ReleaseName, unread: Int) {
    let plan = try plan(batch([diagnostic(payload)]), arrival: arrival)
    let report = try #require(plan.reports.first)
    #expect(report.content == .file(Data(payload.utf8)))
    return (report.release, plan.leftOut.releasesUnread)
  }
  let launched = ReleaseName(version: "3.1", build: "310")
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
  let planned = try plan(batch([diagnostic(head + padding + tail)]), arrival: arrival)
  #expect(planned.leftOut.releasesUnread == 0)
  #expect(planned.reports.map(\.release) == [ReleaseName(version: "1.3.9", build: "200")])
}

/// The SDK sends no more frames, so what is past them is a crafted call's.
@Test func aLoggedErrorHasItsSiteWithItsInnermostFrames() throws {
  let frames = [
    API.JVMFrame(className: "a.b", method: "c", file: "r8-map-id-d4", line: 3),
    API.JVMFrame(className: "a.d", method: "e", file: nil, line: -2),
  ]
  let many = (1...11).map { API.JVMFrame(className: "a.b", method: "c", file: nil, line: $0) }
  let planned = try plan(
    batch([error(.jvm(API.JVMSite(frames: frames))), error(.jvm(API.JVMSite(frames: many)))]),
    arrival: arrival)
  #expect(planned.reports.map(\.release) == [planned.release, planned.release])
  let errors = planned.reports.compactMap {
    if case .logged(let error) = $0.content { error } else { nil }
  }
  #expect(errors.map(\.count) == [3, 3])
  #expect(errors.first?.atMilliseconds == arrival.milliseconds)
  // Java writes an unknown line as a negative number
  #expect(
    errors.first?.site
      == .jvm([
        LoggedError.JVMFrame(className: "a.b", method: "c", file: "r8-map-id-d4", line: 3),
        LoggedError.JVMFrame(className: "a.d", method: "e", file: nil, line: nil),
      ]))
  guard case .jvm(let kept)? = errors.last?.site else {
    Issue.record("no JVM site")
    return
  }
  #expect(kept.map(\.line) == Array(1...8))
}

/// One with no frame, of a severity that is no error's, or in a trace whose id has no such form, is left out, and the others stand.
@Test func aLoggedErrorThatIsNoneIsLeftOutAlone() throws {
  let bad = [
    error(.jvm(API.JVMSite(frames: []))), error(site, API.ErrorSeverity(rawValue: "warn")),
    error(site, API.ErrorSeverity(rawValue: "critical")), error(site, trace: "4BF9"),
  ]
  let planned = try plan(batch(bad + [error(site)]), arrival: arrival)
  #expect(planned.reports.count == 1)
  #expect(planned.leftOut.unreadable == bad.count)
}
