import Domain
import Foundation
import Testing
import VigilHarness
import VigilServerWire
import VigilWire

@testable import Ingest

// A word of a closed set, a name, a site and a caller, each of a run of combining marks as long as a batch may hold: Swift sorts such
// a run to compare or hash it. The routes cut each run before a batch is decoded, and this is what the plan takes by itself.

/// Marks whose classes are out of order, half above their letter and half beneath, in the place of the last letter of `word`: one
/// comparison with `word`, which it begins like, took 1.2 s in a release build, as the marks belong to the letter before the first that
/// differs.
private func marked(_ word: String) -> String {
  word.dropLast() + String(repeating: "\u{301}", count: 32_000)
    + String(repeating: "\u{316}", count: 32_000)
}

/// What the plan of a batch may take, far under one comparison of such a run, and far past what its few records take.
private let mostTime: Duration = .milliseconds(100)

private let trace = "4bf92f3577b34da6a3ce929d0e0e4736"
private let ofTheTrace = trace
private let span = "00f067aa0ba902b7"
private let arrival = Timestamp(rawValue: 1_765_400_000_000_000)
private let id = "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"

/// A plan took more than `mostTime`.
private struct TookTooLong: Error {
  var time: Duration
}

/// The refusal of `body`, nil where it refuses nothing; throws where that took longer than a plan may.
private func refusal(_ body: () throws -> Void) throws -> IngestRefusal? {
  var refusal: IngestRefusal?
  let time = processorTime {
    do { try body() } catch { refusal = error as? IngestRefusal }
  }
  guard time < mostTime else { throw TookTooLong(time: time) }
  return refusal
}

/// Whether it is cut to the most that is kept of a name, where no letter is cut in two.
private func isCut(_ name: String) -> Bool {
  (maxNameBytes - 3...maxNameBytes).contains(name.utf8.count) && name.hasSuffix("_bytes")
}

/// Whether it is of an unknown word of `parameter`, and repeats the word cut.
private func isOfAWord(_ refusal: IngestRefusal?, _ parameter: String) -> Bool {
  guard case .unknownWord(parameter, let value, _)? = refusal else { return false }
  return isCut(value)
}

@Test func aLongWordOfAnAppsBatchIsUnknownWithoutAComparison() throws {
  typealias API = VigilWire.API
  let site = API.LogSite.swift(
    API.SwiftSite(fileID: marked("a"), function: marked("f"), line: 1))
  var threshold = androidBatch()
  threshold.launch.threshold = API.LogSeverity(rawValue: marked("error"))
  #expect(isOfAWord(try refusal { _ = try plan(threshold) }, "launch.threshold"))

  var outcome = androidBatch()
  outcome.records = [operation(outcome: API.OperationOutcome(rawValue: marked("ok")))]
  #expect(isOfAWord(try refusal { _ = try plan(outcome) }, "records[0].operation.outcome"))

  var severity = androidBatch()
  severity.records = [loggedError(API.LogSeverity(rawValue: marked("error")), site: site)]
  #expect(isOfAWord(try refusal { _ = try plan(severity) }, "records[0].loggedError.severity"))

  // a line's costs the line alone, and an environment counts nothing; the names and the site are cut
  var taken = androidBatch()
  taken.launch.environment = API.Environment(rawValue: marked("production"))
  taken.records = [
    line(at: 1_765_400_000_000, API.LogSeverity(rawValue: marked("info")), "m"),
    operation(marked("checkout")), loggedError(site: site),
  ]
  var planned: IngestPlan?
  #expect(try refusal { planned = try plan(taken) } == nil)
  #expect(planned?.unreadable == 1)
  #expect(planned?.counts == false)
  #expect(planned?.operations.map { isCut($0.name) } == [true])
}

@Test func aLongWordOfAnAppsTimedBatchIsUnknownWithoutAComparison() throws {
  typealias API = VigilWire.API
  let now = Date(timeIntervalSince1970: 1_765_400_000)
  let info = API.LineBefore(
    at: now, severity: API.LogSeverity(rawValue: marked("info")), message: marked("m"),
    attributes: [])
  func run(_ outcome: API.Outcome, name: String = "checkout") -> API.AppRecord {
    .operation(
      API.AppOperation(
        name: name, traceID: trace, spanID: span, start: now, durationMicroseconds: 1,
        outcome: outcome, word: name, before: [info]))
  }
  func error(_ severity: API.ErrorSeverity) -> API.AppRecord {
    .loggedError(
      API.AppError(
        at: now, severity: severity, message: marked("m"), attributes: [], count: 1,
        site: .swift(API.SwiftSite(fileID: marked("a"), function: marked("f"), line: 1)),
        before: [info]))
  }
  let batch = API.SendBatch.Input(
    batchID: id, sentAt: now,
    launch: API.AppLaunch(
      installID: id, version: "3.1", build: "310",
      environment: API.Environment(rawValue: marked("production")), osVersion: marked("16"),
      deviceModel: marked("P"), platform: .android(API.AndroidBuild()), startedAt: now),
    launchStart: false,
    records: [
      run(API.Outcome(rawValue: marked("ok"))), error(API.ErrorSeverity(rawValue: marked("error"))),
      .dropped(API.Dropped(at: now, what: API.DroppedKind(rawValue: marked("lines")), count: 3)),
      run(.ok, name: marked("checkout")), error(.fatal),
    ])
  var planned: TimedBatch?
  #expect(try refusal { planned = try plan(batch, arrival: arrival) } == nil)
  #expect(planned?.leftOut.unreadable == 3)
  #expect(planned?.leftOut.droppedLines == 0)
  #expect(planned?.leftOut.linesBefore == 2)
  #expect(planned?.counts == false)
  #expect(planned?.runs.map { isCut($0.name) } == [true])
  #expect(planned?.reports.count == 1)
}

@Test func aLongWordOfAServersBatchIsUnknownWithoutAComparison() throws {
  typealias API = VigilServerWire.API
  let site = API.ServerSite(fileID: marked("a"), function: marked("f"), line: 1)
  func line(_ severity: API.ServerSeverity) -> API.ServerLine {
    API.ServerLine(at: at(1_765_400_000_000), severity: severity, message: "m", attributes: [])
  }
  func batch(_ records: [API.ServerRecord], _ environment: API.ServerEnvironment = .production)
    -> API.SendServerRecords.Input
  {
    API.SendServerRecords.Input(
      batchID: id,
      process: API.ServerProcess(
        service: "shop-api", version: "1", environment: environment, instance: id, host: "web-1"),
      records: records)
  }
  func trace(_ outcome: API.SpanOutcome, origin: String = "ios") -> API.ServerRecord {
    .trace(
      API.TracePart(
        traceID: ofTheTrace, origin: origin, sampledAt: 1,
        spans: [
          API.Span(
            spanID: span, parent: nil, name: marked("GET"), start: at(1_765_400_000_000),
            durationMicroseconds: 1, outcome: outcome, reason: nil, isPastBudget: false,
            attributes: [])
        ], lines: []))
  }
  let long = API.ServerSeverity(rawValue: marked("error"))
  let ofAWord = try refusal {
    _ = try plan(batch([trace(API.SpanOutcome(rawValue: marked("ok")))]))
  }
  #expect(isOfAWord(ofAWord, "records[0].trace.spans[0].outcome"))
  let ofALine = try refusal {
    _ = try plan(
      batch([.line(API.LooseLine(line: line(long), errorSite: site, sampledAt: nil, before: []))]))
  }
  #expect(isOfAWord(ofALine, "records[0].line.line.severity"))
  let ofACount = try refusal {
    _ = try plan(
      batch([
        .counted(
          API.CountedProblems(
            of: .loggedError(API.CountedError(site: site, severity: long, message: "m")), count: 1))
      ]))
  }
  #expect(isOfAWord(ofACount, "records[0].counted.of.loggedError.severity"))

  var planned: ServerPlan?
  let taken = try refusal {
    planned = try plan(
      batch(
        [
          trace(.ok, origin: marked("ios")), .own(line(long)),
          .counted(
            API.CountedProblems(
              of: .operation(API.CountedOperation(name: marked("GET"), origin: marked("ios"))),
              count: 1)),
        ], API.ServerEnvironment(rawValue: marked("production"))))
  }
  #expect(taken == nil)
  #expect(planned?.unreadable == 1)
  #expect(planned?.process.counts == false)
  #expect(planned?.parts.map { isCut($0.origin) } == [true])
  guard case .operation(let name, let origin)? = planned?.counted.first?.subject else {
    Issue.record("no operation was counted")
    return
  }
  #expect(isCut(name))
  #expect(isCut(origin))
}

@Test func aLongWordOfAServersTimedBatchIsUnknownWithoutAComparison() throws {
  typealias API = VigilServerWire.API
  let now = Date(timeIntervalSince1970: 1_765_400_000)
  func run(_ change: (inout API.ServerOperation) -> Void) -> API.ServerSent {
    var operation = API.ServerOperation(
      kind: .request, name: "GET /orders", traceID: trace, spanID: span, start: now,
      durationMicroseconds: 100, outcome: .ok, databaseMicroseconds: 0, outsideMicroseconds: 0,
      calls: [], callsLeftOut: 0)
    change(&operation)
    return .operation(operation)
  }
  let site = API.ServerSite(fileID: marked("a"), function: marked("f"), line: 1)
  let info = API.LineBefore(
    at: now, severity: API.ServerSeverity(rawValue: marked("info")), message: "m", attributes: [])
  func error(_ severity: API.ErrorSeverity) -> API.ServerSent {
    .loggedError(
      API.ServerError(
        at: now, severity: severity, message: marked("m"), attributes: [], site: site,
        before: [info]))
  }
  let long = API.ErrorSeverity(rawValue: marked("error"))
  let batch = API.SendServerBatch.Input(
    batchID: id, sentAt: now,
    process: API.ServerProcessRun(
      service: "shop-api", version: "1",
      environment: API.ServerEnvironment(rawValue: marked("production")), instance: id,
      host: "web-1", startedAt: now),
    records: [
      run { $0.kind = API.OperationKind(rawValue: marked("request")) },
      run { $0.outcome = API.Outcome(rawValue: marked("ok")) },
      run {
        $0.caller = API.Caller(kind: API.CallerKind(rawValue: marked("device")), id: "a")
      },
      error(long),
      .moreErrors(API.MoreErrors(at: now, site: site, severity: long, message: "m", count: 1)),
      .dropped(API.Dropped(at: now, what: API.DroppedKind(rawValue: marked("lines")), count: 3)),
      run {
        $0.name = marked("GET")
        $0.caller = API.Caller(kind: .hash, id: marked("ab"))
        $0.calls = [
          API.CallsMade(
            to: API.CallTarget(rawValue: marked("database")), name: marked("q"), count: 1,
            microseconds: 1)
        ]
      },
      error(.fatal),
    ])
  var planned: TimedBatch?
  #expect(try refusal { planned = try plan(batch, arrival: arrival) } == nil)
  #expect(planned?.leftOut.unreadable == 6)
  #expect(planned?.leftOut.linesBefore == 1)
  #expect(planned?.counts == false)
  #expect(planned?.runs.map { isCut($0.name) } == [true])
  #expect(planned?.runs.map(\.calls.rows.isEmpty) == [true])
  #expect(planned?.runs.first?.caller.map { isCut(String($0.dropFirst("hash:".count))) } == true)
}
