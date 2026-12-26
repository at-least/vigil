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
  #expect(throws: IngestRefusal.self) {
    try plan(batch([], sentAt: Date(timeIntervalSince1970: .infinity)), arrival: arrival)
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
  let error = API.AppRecord.loggedError(
    API.AppError(
      at: ago(0), severity: .error, message: "m", attributes: [], count: 1,
      site: .swift(API.SwiftSite(fileID: "a/b.swift", function: "f()", line: 1)), before: []))
  let sent = Array(repeating: error, count: maxReportsPerBatch + 4) + [run()]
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
          site: .swift(API.SwiftSite(fileID: "a/b.swift", function: "f()", line: 1)), before: []))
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
  var expected = TimedLeftOut()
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
  func diagnostic(_ payload: String) -> API.AppRecord {
    .metricKitDiagnostic(
      API.AppDiagnostic(
        at: ago(0), diagnostic: API.MetricKitDiagnostic(payloadJSON: payload), before: []))
  }
  // the first reads and names none
  var sent = batch([diagnostic("{}"), diagnostic("no JSON"), run()])
  sent.launch.platform = .ios(API.IOSBuild(executableUUID: UUID().uuidString, appBinaries: names))
  sent.launch.osVersion = String(repeating: "1", count: maxDeviceTextBytes)
  sent.launch.deviceModel = String(repeating: "購", count: 100)
  let planned = try plan(sent, arrival: arrival)
  guard case .app(let launch) = planned.sender else {
    Issue.record("\(planned.sender) is no app")
    return
  }
  #expect(launch.launch.appBinaries == Array(names[1...maxAppBinaries]))
  #expect(launch.launch.deviceModel == String(repeating: "購", count: 85))
  #expect(planned.reports.count == 2)
  #expect(planned.runs.count == 1)
  var expected = TimedLeftOut()
  expected.appBinaries = 2
  expected.deviceTextsCut = 1
  expected.releasesUnread = 1
  #expect(planned.leftOut == expected)
}
