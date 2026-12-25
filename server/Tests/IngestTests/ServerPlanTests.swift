import Domain
import Foundation
import Reports
import Testing
import VigilServerWire

@testable import Ingest

private let trace = "0af7651916cd43dd8448eb211c80319c"
private let root = "b7ad6b7169203331"
private let child = "00f067aa0ba902b7"
private let remote = "53995c3f42cd8ad8"
private let instance = "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f"
private let batchID = "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"
private let site = API.ServerSite(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41)

private func written(
  at milliseconds: Int64, _ severity: API.ServerSeverity = .info, _ message: String = "a line"
) -> API.ServerLine {
  API.ServerLine(
    at: at(milliseconds), severity: severity, message: message,
    attributes: [API.ServerAttribute(key: "order", value: "7")])
}

private func span(
  _ id: String = root, parent: API.SpanParent? = nil, name: String = "GET /orders",
  microseconds: Int64 = 1_500, outcome: API.SpanOutcome = .ok, reason: String? = nil,
  isPastBudget: Bool = false
) -> API.Span {
  API.Span(
    spanID: id, parent: parent, name: name, start: at(1_765_400_000_000),
    durationMicroseconds: microseconds, outcome: outcome, reason: reason,
    isPastBudget: isPastBudget, attributes: [API.ServerAttribute(key: "region", value: "tw")])
}

private func process(
  service: String = "shop-api", version: String = "4b5887e", host: String = "web-1",
  instance: String = instance, environment: API.ServerEnvironment = .production
) -> API.ServerProcess {
  API.ServerProcess(
    service: service, version: version, environment: environment, instance: instance, host: host)
}

private func batch(
  _ records: [API.ServerRecord], process: API.ServerProcess = process(), id: String = batchID
) -> API.SendServerRecords.Input {
  API.SendServerRecords.Input(batchID: id, process: process, records: records)
}

private func part(
  traceID: String = trace, origin: String = "ios", sampledAt: Double? = 1,
  spans: [API.Span] = [span()], lines: [API.SpanLine] = []
) -> API.ServerRecord {
  .trace(
    API.TracePart(
      traceID: traceID, origin: origin, sampledAt: sampledAt, spans: spans, lines: lines))
}

private func inSpan(_ id: String, _ line: API.ServerLine, errorSite: API.ServerSite? = nil)
  -> API.SpanLine
{
  API.SpanLine(spanID: id, line: line, errorSite: errorSite)
}

private func loose(
  _ line: API.ServerLine, errorSite: API.ServerSite? = nil, sampledAt: Double? = nil,
  before: [API.ContextLine] = []
) -> API.ServerRecord {
  .line(API.LooseLine(line: line, errorSite: errorSite, sampledAt: sampledAt, before: before))
}

private func counted(_ subject: API.CountedSubject, _ count: Int = 12) -> API.ServerRecord {
  .counted(API.CountedProblems(of: subject, count: count))
}

/// A severity of a later SDK.
private func unknownSeverity() throws -> API.ServerSeverity {
  try JSONDecoder().decode(API.ServerSeverity.self, from: Data(#""notice""#.utf8))
}

/// What the plan refuses the records with, or nil when it takes them.
private func refusal(_ records: API.ServerRecord..., process: API.ServerProcess = process())
  -> IngestRefusal?
{
  do {
    _ = try plan(batch(records, process: process))
    return nil
  } catch {
    return error
  }
}

@Test func aServersBatchIsPlannedByItsTraces() throws {
  let plan = try plan(
    batch(
      [
        part(
          spans: [
            span(
              parent: .remote(API.ParentSpan(spanID: remote)), outcome: .failed,
              reason: "the stock is gone"),
            span(
              child, parent: .local(API.ParentSpan(spanID: root)), name: "db.query",
              reason: "said of no failure", isPastBudget: true),
          ],
          lines: [
            inSpan(child, written(at: 1_765_400_000_020, .info, "second")),
            inSpan(root, written(at: 1_765_400_000_010, .warn, "first")),
          ])
      ], id: batchID.uppercased()))
  #expect(plan.batchID == batchID)
  #expect(
    plan.process
      == PlannedProcess(
        service: "shop-api", release: ReleaseName(version: "4b5887e", build: ""), counts: true,
        instance: instance, host: "web-1"))
  let part = try #require(plan.parts.first)
  #expect(part.origin == "ios")
  #expect(part.sampledAt == .whole)
  let operations = part.spans.map(\.operation)
  #expect(operations.map(\.name) == ["GET /orders", "db.query"])
  #expect(
    operations.map(\.span) == [
      SpanRef(traceID: trace, spanID: root), SpanRef(traceID: trace, spanID: child),
    ])
  #expect(operations.map(\.startedAt.rawValue) == [1_765_400_000_000_000, 1_765_400_000_000_000])
  // microseconds as they came, and a reason of a failure alone
  #expect(operations.map(\.durationMicroseconds) == [1_500, 1_500])
  #expect(operations.map(\.reason) == ["the stock is gone", nil])
  #expect(operations.allSatisfy { $0.attributes == [Attribute(key: "region", value: "tw")] })
  #expect(part.spans.map(\.isPastBudget) == [false, true])
  #expect(part.lines.map(\.line.message) == ["first", "second"])
  #expect(
    part.lines.map(\.line.span) == [
      SpanRef(traceID: trace, spanID: root), SpanRef(traceID: trace, spanID: child),
    ])
  #expect(part.lines.allSatisfy { $0.line.attributes == [Attribute(key: "order", value: "7")] })
  #expect(part.lines.allSatisfy { $0.error == nil })
}

/// A request's root is one whoever called it: what an app's operation asks for is exposure of the server it reached.
@Test func aSpanWithNoParentInItsProcessIsARoot() throws {
  let parent = API.ParentSpan(spanID: remote)
  let spans = try #require(
    try plan(
      batch([
        part(spans: [
          span(), span(child, parent: .remote(parent)), span(remote, parent: .local(parent)),
        ])
      ])
    ).parts.first?.spans)
  #expect(spans.map(\.isRoot) == [true, true, false])
  #expect(spans.map(\.operation.parentSpanID) == [nil, remote, remote])
}

/// Its process holds the threshold, and sends the site of each line at or above it.
@Test func aServersLineSentWithItsSiteIsALoggedErrorThere() throws {
  let line = written(at: 1_765_400_000_010, .error, "no stock")
  let earlier = API.ContextLine(
    line: written(at: 1_765_400_000_000, .info, "before it"),
    span: API.SpanPlace(traceID: trace, spanID: child))
  let next = API.ContextLine(line: written(at: 1_765_400_000_005, .info, "just before"), span: nil)
  let plan = try plan(
    batch([
      part(
        sampledAt: nil,
        lines: [inSpan(root, line, errorSite: site), inSpan(child, line, errorSite: site)]),
      loose(line, errorSite: site, before: [earlier, next]),
      // one that its own hash samples has its context too, as the lines before it were each sampled alone
      loose(line, errorSite: site, sampledAt: 0.1, before: [earlier, next]),
    ]))
  let errors = (plan.parts.flatMap(\.lines) + plan.looseLines.map(\.line)).compactMap(\.error)
  for logged in errors.map(\.error) {
    #expect(
      logged.site
        == .swift(SourceFrame(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41)))
    #expect(logged.severity == .error)
    #expect(logged.message == "no stock")
    #expect(logged.atMilliseconds == 1_765_400_000_010)
  }
  // unique in its service: of its instance, its batch and its place there
  let batch = "logged:\(instance):\(batchID):"
  #expect(errors.map(\.dedupeKey) == ["0:0", "0:1", "1", "2"].map { batch + $0 })
  #expect(plan.parts.first?.sampledAt == nil)
  #expect(plan.looseLines.map(\.sampledAt) == [nil, SamplingRate(rawValue: 0.1)])
  for before in plan.looseLines.map(\.before) {
    #expect(before.map(\.message) == ["before it", "just before"])
    #expect(before.map(\.span) == [SpanRef(traceID: trace, spanID: child), nil])
  }
}

/// A server's key could else write into an app's service, and a name stands in the commands the brief prints.
@Test func aServerIsNamedAsNoAppAndByAName() {
  for name in [
    "ios", "android", "", "Shop", "shop api", "shop;rm", String(repeating: "a", count: 65),
  ] {
    #expect(
      refusal(process: process(service: name))
        == .notAServersName(parameter: "process.service", value: name))
  }
  #expect(refusal(process: process(service: "shop-api")) == nil)
}

@Test func aServerBatchWithoutAVersionIsRefused() {
  #expect(refusal(process: process(version: "")) == .empty(parameter: "process.version"))
  #expect(refusal(process: process(host: "")) == .empty(parameter: "process.host"))
  #expect(
    refusal(process: process(instance: "web-1"))
      == .notAUUID(parameter: "process.instance", value: "web-1"))
}

@Test func onlyAProductionServerCounts() throws {
  let staging = try JSONDecoder().decode(
    API.ServerEnvironment.self, from: Data(#""staging""#.utf8))
  for environment in [.debug, staging] {
    #expect(try !plan(batch([], process: process(environment: environment))).process.counts)
  }
  #expect(try plan(API.GetServerSettings.Input(process: process())).counts)
}

@Test func aServersRecordOfTheWrongShapeIsRefusedAtItsPlace() throws {
  let upper = trace.uppercased()
  let short = API.ParentSpan(spanID: "7")
  let line = written(at: 0)
  func notAnID(_ place: String, _ value: String = "7", hexDigits: Int = 16) -> IngestRefusal {
    .notAnID(parameter: "records[0].\(place)", value: value, hexDigits: hexDigits)
  }
  #expect(refusal(part(traceID: upper)) == notAnID("trace.traceID", upper, hexDigits: 32))
  #expect(refusal(part(spans: [span(), span("7")])) == notAnID("trace.spans[1].spanID"))
  #expect(
    refusal(part(spans: [span(parent: .local(short))]))
      == notAnID("trace.spans[0].parent.local.spanID"))
  #expect(
    refusal(part(spans: [span(parent: .remote(short))]))
      == notAnID("trace.spans[0].parent.remote.spanID"))
  #expect(refusal(part(lines: [inSpan("7", line)])) == notAnID("trace.lines[0].spanID"))
  for (place, field, value, digits) in [
    (API.SpanPlace(traceID: upper, spanID: child), "traceID", upper, 32),
    (API.SpanPlace(traceID: trace, spanID: "7"), "spanID", "7", 16),
  ] {
    #expect(
      refusal(loose(line, errorSite: site, before: [API.ContextLine(line: line, span: place)]))
        == notAnID("line.before[0].span.\(field)", value, hexDigits: digits))
  }
  #expect(
    refusal(part(spans: [span(name: "")])) == .empty(parameter: "records[0].trace.spans[0].name"))
  #expect(
    refusal(part(spans: [span(microseconds: -1)]))
      == .under(
        parameter: "records[0].trace.spans[0].durationMicroseconds", value: -1, least: 0))
  #expect(refusal(part(origin: "")) == .empty(parameter: "records[0].trace.origin"))
  let cancelled = try JSONDecoder().decode(
    API.SpanOutcome.self, from: Data(#""cancelled""#.utf8))
  #expect(
    refusal(part(spans: [span(outcome: cancelled)]))
      == .unknownWord(
        parameter: "records[0].trace.spans[0].outcome", value: "cancelled", known: ["ok", "failed"])
  )
  for rate in [0, -0.5, 1e-300, 0.000_000_9, 1.01, Double.infinity] {
    #expect(
      refusal(part(sampledAt: rate))
        == .notARate(parameter: "records[0].trace.sampledAt", value: rate))
    #expect(
      refusal(loose(line, sampledAt: rate))
        == .notARate(parameter: "records[0].line.sampledAt", value: rate))
    // whether or not the line itself could be read
    #expect(
      refusal(loose(written(at: 0, try unknownSeverity()), sampledAt: rate))
        == .notARate(parameter: "records[0].line.sampledAt", value: rate))
  }
  #expect(throws: IngestRefusal.notAUUID(parameter: "batchID", value: "7")) {
    try plan(batch([], id: "7"))
  }
}

@Test func aLineInNoSpanIsSampledOrALoggedError() {
  let line = written(at: 0)
  let before = [API.ContextLine(line: line, span: nil)]
  #expect(refusal(loose(line, sampledAt: 0.5)) == nil)
  #expect(refusal(loose(line)) == .looseLineOutsideTheSample(parameter: "records[0].line"))
  #expect(
    refusal(loose(line, sampledAt: 0.5, before: before))
      == .contextOfNoError(parameter: "records[0].line.before"))
}

/// What the SDK dropped is said whatever the sampling, so it claims no rate.
@Test func aLineOfTheSDKsOwnIsTakenAsItIs() throws {
  let plan = try plan(batch([.own(written(at: 1, .warn, "vigil.queue status=full"))]))
  #expect(plan.ownLines.map(\.message) == ["vigil.queue status=full"])
  #expect(plan.looseLines.isEmpty)
}

@Test func aServersLineOfAnUnknownSeverityIsCountedAndTheRestKept() throws {
  let unknown = written(at: 0, try unknownSeverity())
  let plan = try plan(
    batch([
      part(lines: [inSpan(root, unknown), inSpan(root, written(at: 1, .info, "kept"))]),
      loose(unknown, sampledAt: 1),
      loose(
        written(at: 1, .error), errorSite: site, before: [API.ContextLine(line: unknown, span: nil)]
      ), .own(unknown),
    ]))
  #expect(plan.unreadable == 4)
  #expect(plan.parts.first?.lines.map(\.line.message) == ["kept"])
  #expect(plan.looseLines.count == 1)
}

/// A problem is never left out in silence: the process hears of one vigil cannot read.
@Test func aServersProblemOfAnUnknownSeverityIsRefused() throws {
  let severity = try unknownSeverity()
  func unknown(_ parameter: String) -> IngestRefusal {
    .unknownWord(
      parameter: "records[0].\(parameter)", value: "notice",
      known: ["info", "warn", "error", "fatal"])
  }
  let line = written(at: 0, severity)
  #expect(
    refusal(part(lines: [inSpan(root, line, errorSite: site)]))
      == unknown("trace.lines[0].line.severity"))
  #expect(refusal(loose(line, errorSite: site)) == unknown("line.line.severity"))
  #expect(
    refusal(
      counted(.loggedError(API.CountedError(site: site, severity: severity, message: "no stock"))))
      == unknown("counted.of.loggedError.severity"))
}

@Test func problemsPastTheCapAreCountedByWhatTheyAreOf() throws {
  let failures = API.CountedSubject.operation(
    API.CountedOperation(name: "GET /orders", origin: "ios"))
  let errors = API.CountedSubject.loggedError(
    API.CountedError(site: site, severity: .error, message: "no stock"))
  let plan = try plan(batch([counted(errors), counted(failures, 1)]))
  #expect(
    plan.counted == [
      PlannedCount(
        subject: .loggedError(
          LoggedError(
            atMilliseconds: 0, severity: .error, message: "no stock", count: 12,
            site: .swift(
              SourceFrame(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41)))),
        count: 12),
      PlannedCount(subject: .operation("GET /orders", origin: "ios"), count: 1),
    ])
  #expect(
    refusal(counted(failures, 0))
      == .under(parameter: "records[0].counted.count", value: 0, least: 1))
  // a row holds no more than this, so a batch that says more is refused and not cut: however many records say it
  #expect(
    refusal(counted(failures, 1_000_000_001))
      == .over(
        parameter: "records[0].counted.count", value: 1_000_000_001, most: 1_000_000_000))
  #expect(refusal(counted(errors, 999_999_999), counted(failures, 1)) == nil)
  #expect(
    refusal(counted(errors, 999_999_999), counted(failures, 2))
      == .tooManyCounted(together: 1_000_000_001, most: 1_000_000_000))
  for (operation, field) in [
    (API.CountedOperation(name: "", origin: "ios"), "name"),
    (API.CountedOperation(name: "GET /orders", origin: ""), "origin"),
  ] {
    #expect(
      refusal(counted(.operation(operation)))
        == .empty(parameter: "records[0].counted.of.operation.\(field)"))
  }
}

/// Every call a project may make, each with a batch's most counted problems, for all the days kept and the one being
/// swept: SQLite's SUM of the minutes' counts fails past an Int64, and with it the daily pass of every project.
@Test func theMostProblemsCountedOverTheDaysKeptFitAnInt64() {
  var sum = Int64(maxCountedProblems)
  for factor in [callsPerProjectPerSecond, 86_400, keptDays + 1] {
    let (product, passes) = sum.multipliedReportingOverflow(by: Int64(factor))
    #expect(!passes, "lower maxStoredCount, or what was raised beside it")
    sum = product
  }
}

/// A server's logged errors past the most of a batch are left out and counted, with the lines before them; its other lines
/// are kept.
@Test func aServersBatchKeepsItsFirstErrorsAndCountsTheOthers() throws {
  let one = loose(written(at: 1, .error, "no stock"), errorSite: site)
  let last = loose(
    written(at: 2, .error, "left out"), errorSite: site,
    before: [API.ContextLine(line: written(at: 1, .info, "before it"), span: nil)])
  let planned = try plan(
    batch(
      Array(repeating: one, count: maxErrorsPerServerBatch) + [
        last, .own(written(at: 3, .warn, "of the SDK")),
      ]))
  #expect(planned.looseLines.count == maxErrorsPerServerBatch)
  #expect(planned.unreadable == 2)
  #expect(planned.ownLines.map(\.message) == ["of the SDK"])
}

/// Each names something, which a cut one would name another of.
@Test func aServersVersionOrHostPastTheMostIsRefused() throws {
  let longest = String(repeating: "7", count: maxReleaseTextBytes)
  let planned = try plan(batch([], process: process(version: longest, host: longest))).process
  #expect(planned.release.version == longest)
  #expect(planned.host == longest)
  #expect(throws: IngestRefusal.tooLong(parameter: "process.host", bytes: 1_025, most: 1_024)) {
    try plan(batch([], process: process(host: longest + "7")))
  }
  #expect(throws: IngestRefusal.tooLong(parameter: "process.version", bytes: 1_025, most: 1_024)) {
    try plan(API.GetServerSettings.Input(process: process(version: longest + "7")))
  }
}
