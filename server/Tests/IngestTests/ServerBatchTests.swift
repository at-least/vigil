import Domain
import Foundation
import Reports
import Testing
import VigilServerWire

@testable import Ingest

// What a batch of `SendServerBatch` is planned as.

private let arrival = Timestamp(rawValue: 1_765_400_000_000_000)
private let trace = "0af7651916cd43dd8448eb211c80319c"

private func ago(_ microseconds: Int64) -> Date {
  Date(timeIntervalSince1970: Double(arrival.rawValue - microseconds) / 1_000_000)
}

private func process(_ change: (inout API.ServerProcessRun) -> Void = { _ in })
  -> API.ServerProcessRun
{
  var process = API.ServerProcessRun(
    service: "shop-api", version: "4b5887e", environment: .production,
    instance: "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f", host: "web-1", startedAt: ago(0))
  change(&process)
  return process
}

private func planned(_ records: [API.ServerSent], of process: API.ServerProcessRun = process())
  throws
  -> PlannedBatch
{
  try plan(
    API.SendServerBatch.Input(
      batchID: "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d", sentAt: ago(0), process: process,
      records: records), arrival: arrival)
}

private func operation(_ change: (inout API.ServerOperation) -> Void = { _ in }) -> API.ServerSent {
  var operation = API.ServerOperation(
    kind: .request, name: "GET /orders", traceID: trace, spanID: "b7ad6b7169203331",
    start: ago(0), durationMicroseconds: 100, outcome: .ok, databaseMicroseconds: 0,
    outsideMicroseconds: 0, calls: [], callsLeftOut: 0)
  change(&operation)
  return .operation(operation)
}

/// A server's key makes no service of an app's name, and no run of an app's.
@Test func aServersBatchIsOfNoApp() throws {
  for service in [
    "ios", "android", "", "Shop", "shop api", "shop;rm", String(repeating: "a", count: 65),
  ] {
    #expect(throws: IngestRefusal.notAServersName(parameter: "process.service", value: service)) {
      try planned([], of: process { $0.service = service })
    }
  }
  let batch = try planned([operation { $0.kind = API.OperationKind(rawValue: "app") }, operation()])
  #expect(batch.runs.map(\.kind) == [.request])
  #expect(batch.leftOut.unreadable == 1)
}

/// Each number and word that is none costs its run alone.
@Test func aRunThatIsNoneIsLeftOutAlone() throws {
  let bad = [
    operation { $0.databaseMicroseconds = -1 }, operation { $0.outsideMicroseconds = -1 },
    operation { $0.callsLeftOut = -1 }, operation { $0.durationMicroseconds = -1 },
    operation { $0.spanID = "7" }, operation { $0.parentSpanID = "x" }, operation { $0.name = "" },
    operation { $0.caller = API.Caller(kind: API.CallerKind(rawValue: "mail"), id: "a") },
  ]
  let batch = try planned(bad + [operation()])
  #expect(batch.runs.count == 1)
  #expect(batch.leftOut.unreadable == bad.count)
}

/// The times of a run's parts are held within it, the database's first, and a call that is none is one more left out.
@Test func aRunsPartsAreWithinIt() throws {
  let calls = [
    API.CallsMade(to: API.CallTarget(rawValue: "disk"), name: "a", count: 1, microseconds: 1),
    API.CallsMade(to: .outside, name: "b", count: 2, microseconds: 9),
  ]
  let batch = try planned([
    operation {
      $0.databaseMicroseconds = 70
      $0.outsideMicroseconds = 70
      $0.calls = calls
      $0.callsLeftOut = 4
    }, operation { $0.databaseMicroseconds = 700 },
  ])
  #expect(batch.runs.map(\.databaseMicroseconds) == [70, 100])
  #expect(batch.runs.map(\.outsideMicroseconds) == [30, 0])
  let kept = try #require(batch.runs.first?.calls)
  #expect(kept.rows.map(\.name) == ["b"])
  #expect(kept.count == 6)
}

/// A process that ended while it reached no vigil says so days later: it is of the process and of no hour.
@Test func anEndIsTakenHoweverOld() throws {
  let batch = try planned([.stopped(API.Stopped(at: ago(2 * oldestRecordTaken)))])
  guard case .server(let process) = batch.sender else {
    Issue.record("\(batch.sender) is no server")
    return
  }
  #expect(process.stoppedAt == arrival.adding(-2 * oldestRecordTaken))
  #expect(batch.leftOut == LeftOut())
}

/// A rule names a most of words and flows, and one whose number is none is left out.
@Test func aRuleHasItsBounds() throws {
  func rule(_ name: String, repeatedAfter: Int = 3, faults: Int = 1) -> API.ServerSent {
    .flow(
      API.FlowRule(
        name: name, faults: (0..<faults).map { "w\($0)" }, repeatedAfter: repeatedAfter,
        followedBy: []))
  }
  let batch = try planned([
    rule("a", faults: maxNamedByARule + 2), rule("b", repeatedAfter: 0), rule(""),
  ])
  #expect(batch.rules.map(\.flow) == ["a"])
  #expect(batch.rules.first?.rule.faults.count == maxNamedByARule)
  #expect(batch.leftOut.rules == 2)
  #expect(batch.leftOut.unreadable == 2)
  let many = try planned((0..<maxRulesPerBatch + 3).map { rule("f\($0)") })
  #expect(many.rules.count == maxRulesPerBatch)
  #expect(many.leftOut.rules == 3)
}

/// Further errors are at least one and no more than a row holds.
@Test func furtherErrorsAreANumberOfThem() throws {
  func more(_ count: Int) -> API.ServerSent {
    .moreErrors(
      API.MoreErrors(
        at: ago(0), site: API.ServerSite(fileID: "a/b.swift", function: "f()", line: 1),
        severity: .warn, message: "m", count: count))
  }
  let batch = try planned([more(0), more(maxStoredCount + 1), more(maxStoredCount), more(1)])
  #expect(batch.moreErrors.map(\.count) == [maxStoredCount, 1])
  #expect(batch.leftOut.unreadable == 2)
}

/// An error and further errors are of a severity that the wire has for one: `info` is a line's.
@Test func anErrorOfALinesSeverityIsLeftOut() throws {
  let site = API.ServerSite(fileID: "a/b.swift", function: "f()", line: 1)
  func records(_ severity: String) -> [API.ServerSent] {
    let severity = API.ErrorSeverity(rawValue: severity)
    return [
      .loggedError(
        API.ServerError(
          at: ago(0), severity: severity, message: "m", attributes: [], site: site, before: [])),
      .moreErrors(
        API.MoreErrors(at: ago(0), site: site, severity: severity, message: "m", count: 2)),
    ]
  }
  let batch = try planned(records("info") + records("loud") + records("warn"))
  #expect(batch.reports.count == 1)
  #expect(batch.moreErrors.count == 1)
  #expect(batch.leftOut.unreadable == 4)
}

/// A word is taken where it is among those that its field may have, whatever else vigil has a value for.
@Test func aWordIsOneOfItsFields() throws {
  let taken: Severity = try word("error", of: ["error", "fatal"], parameter: "severity")
  #expect(taken == .error)
  for other in ["info", "loud"] {
    #expect(
      throws: IngestRefusal.unknownWord(
        parameter: "severity", value: other, known: ["error", "fatal"])
    ) {
      let _: Severity = try word(other, of: ["error", "fatal"], parameter: "severity")
    }
  }
}

/// What a server's SDK threw away is a record like any other: one of a word, a count or a time that is none, or of too long
/// ago, is left out and counted, and adds nothing to what was thrown away.
@Test func whatAServerThrewAwayIsReadAsEveryRecord() throws {
  func dropped(_ what: String, _ count: Int, _ time: Date = ago(0)) -> API.ServerSent {
    .dropped(API.Dropped(at: time, what: API.DroppedKind(rawValue: what), count: count))
  }
  let batch = try planned([
    dropped("records", 3), dropped("records", 4, ago(oldestRecordTaken)), dropped("lines", 0),
    dropped("records", -1), dropped("phones", 1),
    dropped("batches", 1, Date(timeIntervalSince1970: .infinity)),
    dropped("batches", 5, ago(oldestRecordTaken + 1_000)),
  ])
  var expected = LeftOut()
  expected.droppedRecords = 7
  expected.unreadable = 3
  expected.tooOld = 1
  #expect(batch.leftOut == expected)
}

private func error(_ message: String) -> API.ServerSent {
  .loggedError(
    API.ServerError(
      at: ago(0), severity: .error, message: message, attributes: [],
      site: API.ServerSite(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41), before: []
    ))
}

/// Unique in its service: by its instance, its batch and its place there.
@Test func aServersErrorIsAReportOfItsSite() throws {
  let batch = try planned([operation(), error("no stock"), error("no stock")])
  #expect(
    batch.reports.map(\.dedupeKey)
      == [1, 2].map {
        "logged:5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f:9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d:\($0)"
      })
  #expect(
    batch.reports.first?.content
      == .logged(
        LoggedError(
          atMilliseconds: arrival.milliseconds, severity: .error, message: "no stock", count: 1,
          site: .swift(SourceFrame(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41)))))
}

/// A server's logged errors past the most of a batch are left out and counted; what else it sent is taken.
@Test func aServersBatchKeepsItsFirstErrorsAndCountsTheOthers() throws {
  let batch = try planned(
    Array(repeating: error("no stock"), count: maxErrorsPerServerBatch + 2) + [operation()])
  #expect(batch.reports.count == maxErrorsPerServerBatch)
  #expect(batch.leftOut.unreadable == 2)
  #expect(batch.runs.count == 1)
}

/// Nothing is counted without a version or a host, and each names something, which a cut one would name another of.
@Test func aServersBatchOfNoVersionOrHostOrOnePastTheMostIsRefused() throws {
  for (parameter, field) in [
    ("process.version", \API.ServerProcessRun.version), ("process.host", \.host),
  ] {
    #expect(throws: IngestRefusal.empty(parameter: parameter)) {
      try planned([], of: process { $0[keyPath: field] = "" })
    }
    let longest = String(repeating: "7", count: maxReleaseTextBytes)
    _ = try planned([], of: process { $0[keyPath: field] = longest })
    #expect(throws: IngestRefusal.tooLong(parameter: parameter, bytes: 1_025, most: 1_024)) {
      try planned([], of: process { $0[keyPath: field] = longest + "7" })
    }
  }
  #expect(throws: IngestRefusal.notAUUID(parameter: "process.instance", value: "web-1")) {
    try planned([], of: process { $0.instance = "web-1" })
  }
}

@Test func onlyAProductionServerCounts() throws {
  #expect(try planned([]).counts)
  for environment in [.debug, API.ServerEnvironment(rawValue: "staging")] {
    #expect(try !planned([], of: process { $0.environment = environment }).counts)
  }
}
