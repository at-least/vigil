import Blobs
import Domain
import Foundation
import Reports
import Testing

@testable import Ingest
@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)
private let half = SamplingRate(rawValue: 0.5) ?? .whole
private let quarter = SamplingRate(rawValue: 0.25) ?? .whole

/// A project's app `ios`, its traces sampled at a half, and its server `shop-api`, at a quarter, over a database of the
/// test's own.
private func makeService() async throws -> (Service, app: ServiceID, server: ServiceID) {
  let folder = FileManager.default.temporaryDirectory.appending(
    path: "service-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  let path = folder.appending(path: "vigil.db").path
  try await Store.make(at: path)
  let service = Service(store: try await Store(path: path), blobs: Blobs(root: folder))
  let (app, server) = try await service.store.write { tx in
    _ = try tx.insertProject(slug: "shop")
    let app = try tx.ensureService(project: shop, name: "ios")
    let server = try tx.ensureService(project: shop, name: "shop-api")
    // the rate each replaced has passed the time it is taken for
    let long = now.adding(-2 * rateHeldFor)
    try tx.setSettings(app.settings.settingRate(half, at: long), of: app.id)
    try tx.setSettings(server.settings.settingRate(quarter, at: long), of: server.id)
    return (app.id, server.id)
  }
  return (service, app, server)
}

private func process(
  version: String = "4b5887e", counts: Bool = true, instance: String = "i-1",
  host: String = "web-1"
) -> PlannedProcess {
  PlannedProcess(
    service: "shop-api", release: ReleaseName(version: version, build: ""), counts: counts,
    instance: instance, host: host)
}

private func batch(
  _ id: String = "b-1", process: PlannedProcess = process(), parts: [PlannedPart] = [],
  loose: [PlannedLooseLine] = [], own: [Line] = []
) -> ServerPlan {
  ServerPlan(
    batchID: id, process: process, parts: parts, looseLines: loose, counted: [], ownLines: own,
    unreadable: 0)
}

private func part(
  _ trace: String, origin: String = "shop-api", sampledAt rate: SamplingRate?,
  spans: [PlannedSpan] = [], lines: [PlannedServerLine] = []
) -> PlannedPart {
  PlannedPart(traceID: trace, origin: origin, sampledAt: rate, spans: spans, lines: lines)
}

private func span(
  _ trace: String, _ id: String, name: String = "GET /orders", isRoot: Bool = true,
  failed: Bool = false, isPastBudget: Bool = false
) -> PlannedSpan {
  PlannedSpan(
    operation: PlannedOperation(
      name: name, span: SpanRef(traceID: trace, spanID: id), parentSpanID: isRoot ? nil : "p",
      startedAt: now, durationMicroseconds: 1_500, outcome: failed ? .failed : .ok,
      reason: failed ? "no stock" : nil, attributes: [], count: 1),
    isRoot: isRoot, isPastBudget: isPastBudget)
}

private func line(_ message: String, isError: Bool = false) -> PlannedServerLine {
  let severity: Severity = isError ? .error : .info
  return PlannedServerLine(
    line: Line(at: now, severity: severity, message: message, attributes: [], span: nil),
    error: isError
      ? PlannedLoggedError(
        error: LoggedError(
          atMilliseconds: now.rawValue / 1_000, severity: severity, message: message, count: 1,
          site: .swift(SourceFrame(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41))),
        dedupeKey: message) : nil)
}

private func stored(_ outcome: ServerIngestOutcome) throws -> StoredServerBatch {
  guard case .stored(let stored) = outcome else {
    throw TestFailure(description: "\(outcome), not stored")
  }
  return stored
}

private struct TestFailure: Error, CustomStringConvertible {
  var description: String
}

extension Service {
  fileprivate func send(_ plan: ServerPlan, at time: Timestamp = now) async throws
    -> StoredServerBatch
  {
    let (outcome, _) = try await ingest(plan, project: shop, now: time)
    return try stored(outcome)
  }

  /// The spans by id, each with its weight, whether it was sampled, is a problem and its origin.
  fileprivate func spans() async throws -> [[String]] {
    try await store.storedRows(
      "operations", ["span_id", "weight", "sampled", "problem", "origin_service_id"], by: "span_id")
  }

  fileprivate func lines() async throws -> [[String]] {
    try await store.storedRows("lines", ["message", "weight"])
  }

  /// The minutes' exposure: the units sampled, and what they stand for.
  fileprivate func exposure() async throws -> [[String]] {
    try await store.storedRows("exposure_minutes", ["units_sampled", "units_estimated"])
  }
}

/// A sampled root is exposure at the inverse of its rate whatever its outcome, as it is one of the sample; a problem's
/// own row weighs 1; and what came outside the sample is no exposure, a root of it neither.
@Test func aSpanIsAnOperationAndARootIsExposure() async throws {
  let (service, _, server) = try await makeService()
  let sent = try await service.send(
    batch(parts: [
      part(
        "t-1", sampledAt: quarter,
        spans: [span("t-1", "1-ok"), span("t-1", "2-child", isRoot: false)],
        lines: [line("sampled"), line("sampled error", isError: true)]),
      part("t-2", sampledAt: quarter, spans: [span("t-2", "3-failed", failed: true)]),
      part(
        "t-3", sampledAt: nil,
        spans: [span("t-3", "4-root"), span("t-3", "5-slow", isRoot: false, isPastBudget: true)],
        lines: [line("context")]),
    ]))
  #expect(sent.operations == 5)
  #expect(sent.roots == 2)
  #expect(sent.lines == 3)
  #expect(sent.notHeld == 0)
  #expect(sent.leftOut == 0)
  let own = "INTEGER \(server.rawValue)"
  #expect(
    try await service.spans() == [
      ["TEXT 1-ok", "REAL 4.0", "INTEGER 1", "INTEGER 0", own],
      ["TEXT 2-child", "REAL 4.0", "INTEGER 1", "INTEGER 0", own],
      ["TEXT 3-failed", "REAL 1.0", "INTEGER 1", "INTEGER 1", own],
      ["TEXT 4-root", "REAL 0.0", "INTEGER 0", "INTEGER 0", own],
      ["TEXT 5-slow", "REAL 1.0", "INTEGER 0", "INTEGER 1", own],
    ])
  #expect(
    try await service.lines() == [
      ["TEXT sampled", "REAL 4.0"], ["TEXT sampled error", "REAL 1.0"],
      ["TEXT context", "REAL 0.0"],
    ])
  #expect(try await service.exposure() == [["INTEGER 2", "REAL 8.0"]])
  // three sampled and one problem from outside it; its context is counted nowhere
  #expect(
    try await service.store.storedRows(
      "operation_minutes", ["count", "failed", "over_budget", "problems"])
      == [["INTEGER 3", "INTEGER 1", "INTEGER 0", "INTEGER 2"]])
}

/// The app's rate weighs it, and its name is the app's as its origin: a request is exposure of the server it reached.
@Test func aSpanAnAppsOperationMadeIsStillAServersRoot() async throws {
  let (service, app, server) = try await makeService()
  _ = try await service.send(
    batch(parts: [part("t-1", origin: "ios", sampledAt: half, spans: [span("t-1", "1")])]))
  #expect(
    try await service.spans()
      == [["TEXT 1", "REAL 2.0", "INTEGER 1", "INTEGER 0", "INTEGER \(app.rawValue)"]])
  #expect(
    try await service.store.storedRows("exposure_minutes", ["service_id", "units_estimated"])
      == [["INTEGER \(server.rawValue)", "REAL 2.0"]])
}

/// A forged rate would be a forged weight, and a refusal would drop the batch's other requests: what such a part holds
/// of problems is kept as outside the sample, with its context, and a part of none is left out.
@Test func aPartOfARateNotHeldIsOutsideTheSample() async throws {
  let (service, app, server) = try await makeService()
  let sent = try await service.send(
    batch(
      parts: [
        part(
          "t-1", origin: "ios", sampledAt: quarter,
          spans: [span("t-1", "1-failed", failed: true), span("t-1", "2-context", isRoot: false)]),
        part(
          "t-2", origin: "web", sampledAt: half, spans: [span("t-2", "3-slow", isPastBudget: true)]),
        part("t-3", sampledAt: half, spans: [span("t-3", "4-left-out")], lines: [line("left out")]),
        part("t-4", sampledAt: quarter, spans: [span("t-4", "5-held")]),
        // its process says itself it is outside the sample, and it is the context of nothing
        part("t-5", sampledAt: nil, spans: [span("t-5", "6-left-out")]),
      ],
      loose: [
        PlannedLooseLine(line: line("loose, left out"), sampledAt: half, before: []),
        PlannedLooseLine(
          line: line("loose error", isError: true), sampledAt: half, before: [line("before").line]),
        PlannedLooseLine(line: line("bare error", isError: true), sampledAt: half, before: []),
        PlannedLooseLine(line: line("loose"), sampledAt: quarter, before: []),
      ], own: [line("the SDK's own").line]))
  #expect(sent.notHeld == 6)
  #expect(sent.leftOut == 3)
  #expect(
    try await service.spans() == [
      ["TEXT 1-failed", "REAL 1.0", "INTEGER 0", "INTEGER 1", "INTEGER \(app.rawValue)"],
      ["TEXT 2-context", "REAL 0.0", "INTEGER 0", "INTEGER 0", "INTEGER \(app.rawValue)"],
      // an origin the project does not have is the server itself
      ["TEXT 3-slow", "REAL 1.0", "INTEGER 0", "INTEGER 1", "INTEGER \(server.rawValue)"],
      ["TEXT 5-held", "REAL 4.0", "INTEGER 1", "INTEGER 0", "INTEGER \(server.rawValue)"],
    ])
  #expect(
    try await service.lines() == [
      ["TEXT before", "REAL 0.0"], ["TEXT loose error", "REAL 1.0"],
      ["TEXT bare error", "REAL 1.0"],
      ["TEXT loose", "REAL 4.0"],
      ["TEXT the SDK's own", "REAL 1.0"],
    ])
  #expect(try await service.exposure() == [["INTEGER 1", "REAL 4.0"]])
  // and it made no service: a server's batch would else make an app's
  let names = try await service.store.read { tx in try tx.services(project: shop).map(\.name) }
  #expect(names == ["ios", "shop-api"])
}

/// A name that is counted nowhere takes none of the service's places from one that is.
@Test func aProblemsContextTakesNoNamesPlace() async throws {
  let (service, _, _) = try await makeService()
  _ = try await service.send(
    batch(parts: [
      part(
        "t-1", sampledAt: nil,
        spans: [
          span("t-1", "1", name: "context"), span("t-1", "2", name: "problem", failed: true),
        ])
    ]))
  #expect(
    try await service.store.storedRows("operation_names", ["name"])
      == [["TEXT problem"]])
}

@Test func aBatchOrASpanSentAgainCountsNothingMore() async throws {
  let (service, _, _) = try await makeService()
  let plan = batch(parts: [part("t-1", sampledAt: quarter, spans: [span("t-1", "1")])])
  _ = try await service.send(plan)
  #expect(try await service.ingest(plan, project: shop, now: now).0 == .alreadyStored)
  let again = try await service.send(batch("b-2", parts: plan.parts))
  #expect(again.operations == 0)
  #expect(again.roots == 0)
  #expect(try await service.exposure() == [["INTEGER 1", "REAL 4.0"]])
  #expect(
    try await service.store.storedRows("operation_minutes", ["count"])
      == [["INTEGER 1"]])
}

/// Judged by nothing: no exposure, no count, no deploy, and its rows kept.
@Test func aDebugServersBatchCountsNothing() async throws {
  let (service, _, _) = try await makeService()
  let sent = try await service.send(
    batch(
      process: process(counts: false),
      parts: [part("t-1", sampledAt: quarter, spans: [span("t-1", "1", failed: true)])]))
  #expect(sent.operations == 1)
  #expect(sent.roots == 0)
  #expect(sent.deploy == nil)
  #expect(try await service.exposure().isEmpty)
  #expect(
    try await service.store.storedRows("operation_minutes", ["name"]).isEmpty)
}

@Test func aServersReleaseIsADeployAtItsFirstRecord() async throws {
  let (service, _, _) = try await makeService()
  let first = try await service.send(batch("b-1"))
  #expect(first.deploy != nil)
  // the next process of the release, and the first one's next batch, find it deployed
  #expect(try await service.send(batch("b-2", process: process(instance: "i-2"))).deploy == nil)
  #expect(try await service.send(batch("b-3")).deploy == nil)
  #expect(try await service.settings(for: process(), project: shop, now: now).deploy == nil)
  // a debug process's release waits for a production one, whose settings call is enough
  let debug = process(version: "9c1", counts: false)
  #expect(try await service.settings(for: debug, project: shop, now: now).deploy == nil)
  let next = try await service.settings(
    for: process(version: "9c1"), project: shop, now: now.adding(1))
  #expect(next.deploy != nil)
  // a release rolled back to was deployed before, and its records are taken as any
  #expect(try await service.send(batch("b-4")).deploy == nil)
  #expect(
    try await service.store.storedRows("deploys", ["id", "previous_id"])
      == [["INTEGER 1", "NULL"], ["INTEGER 2", "INTEGER 1"]])
}

@Test func aServersProcessKeepsItsHostOnce() async throws {
  let (service, _, _) = try await makeService()
  _ = try await service.settings(for: process(), project: shop, now: now)
  _ = try await service.send(batch(), at: now.adding(1))
  _ = try await service.send(batch("b-2", process: process(instance: "i-2", host: "web-2")))
  #expect(
    try await service.store.storedRows(
      "instances", ["instance", "host", "first_seen"], by: "instance") == [
        ["TEXT i-1", "TEXT web-1", "INTEGER \(now.rawValue)"],
        ["TEXT i-2", "TEXT web-2", "INTEGER \(now.rawValue)"],
      ])
}

/// A carried rate is followed by what a server is answered with: each service's current rate, then those it replaced
/// that ingest still takes.
@Test func aServerIsAnsweredWithTheRatesOfEveryService() async throws {
  let (service, app, _) = try await makeService()
  try await service.store.write { tx in
    let held = try #require(try tx.read.service(project: shop, name: "ios"))
    try tx.setSettings(held.settings.settingRate(quarter, at: now), of: app)
  }
  let (answer, _) = try await service.settings(for: process(), project: shop, now: now)
  #expect(answer.settings.rate == quarter)
  #expect(
    answer.origins == [
      OriginRates(service: "ios", rates: [quarter, half]),
      OriginRates(service: "shop-api", rates: [quarter]),
    ])
}

/// A process follows a new rate from its next batch, so what it sampled before comes at the one replaced.
@Test func aRateReplacedLatelyIsStillHeld() async throws {
  let (service, app, server) = try await makeService()
  try await service.store.write { tx in
    for held in try tx.read.services(project: shop) {
      try tx.setSettings(held.settings.settingRate(.whole, at: now), of: held.id)
    }
  }
  let sent = try await service.send(
    batch(
      parts: [
        part("t-1", origin: "ios", sampledAt: half, spans: [span("t-1", "1")]),
        part("t-2", sampledAt: quarter, spans: [span("t-2", "2")]),
      ], loose: [PlannedLooseLine(line: line("loose"), sampledAt: quarter, before: [])]))
  #expect(sent.notHeld == 0)
  #expect(
    try await service.spans() == [
      ["TEXT 1", "REAL 2.0", "INTEGER 1", "INTEGER 0", "INTEGER \(app.rawValue)"],
      ["TEXT 2", "REAL 4.0", "INTEGER 1", "INTEGER 0", "INTEGER \(server.rawValue)"],
    ])
  #expect(try await service.lines() == [["TEXT loose", "REAL 4.0"]])
}

@Test func aServersOperationPastTheNamesIsCountedAsOther() async throws {
  let (service, _, _) = try await makeService()
  let spans = (0...maxOperationNames).map { span("t-1", "\($0)", name: "GET /\($0)") }
  _ = try await service.send(batch(parts: [part("t-1", sampledAt: quarter, spans: spans)]))
  let rows = try await service.store.storedRows("operations", ["name", "attributes"])
  #expect(
    rows.last == [
      "TEXT \(otherOperations)",
      #"TEXT [{"key":"\#(ownNameAttribute)","value":"GET /\#(maxOperationNames)"}]"#,
    ])
}

/// A duration's brief shows runs its p95 was read of, and one sent as a problem's context is none.
@Test func aBriefsSampleIsNeverAProblemsContext() async throws {
  let (service, _, server) = try await makeService()
  _ = try await service.send(
    batch(parts: [
      part(
        "t-1", sampledAt: nil,
        spans: [span("t-1", "1"), span("t-1", "2", name: "db", failed: true)]),
      part("t-2", sampledAt: quarter, spans: [span("t-2", "3")]),
      part(
        "t-3", sampledAt: nil,
        spans: [span("t-3", "4"), span("t-3", "5", name: "db", failed: true)]),
    ]))
  let samples = try await service.store.read { tx in
    try tx.sampleOperations(service: server, name: "GET /orders", problemsAlone: false, newest: 2)
  }
  #expect(samples.map(\.traceID) == ["t-2"])
}
