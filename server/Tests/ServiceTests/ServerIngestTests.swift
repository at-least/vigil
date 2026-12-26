import AgentAnswers
import Blobs
import Budget
import Domain
import Findings
import Foundation
import Reports
import Testing
import VigilHarness

@testable import Ingest
@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)
private let half = SamplingRate(rawValue: 0.5) ?? .whole
private let quarter = SamplingRate(rawValue: 0.25) ?? .whole

/// Runs `body` with a project's app `ios`, its traces sampled at a half, and its server `shop-api`, at a quarter, over a
/// database of the test's own, closed and then deleted with its folder when `body` returns or throws.
func withService<T>(
  _ body: (Service, _ app: ServiceID, _ server: ServiceID) async throws -> T
) async throws -> T {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let service = Service(store: try await Store(path: path), blobs: Blobs(root: folder))
    do {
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
      let result = try await body(service, app, server)
      await service.store.close()
      return result
    } catch {
      await service.store.close()
      throw error
    }
  }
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
  loose: [PlannedLooseLine] = [], counted: [PlannedCount] = [], own: [Line] = []
) -> ServerPlan {
  ServerPlan(
    batchID: id, process: process, parts: parts, looseLines: loose, counted: counted, ownLines: own,
    unreadable: 0, attributesLeftOut: 0)
}

private func part(
  _ trace: String, origin: String = "shop-api", sampledAt rate: SamplingRate?,
  spans: [PlannedSpan] = [], lines: [PlannedServerLine] = []
) -> PlannedPart {
  PlannedPart(traceID: trace, origin: origin, sampledAt: rate, spans: spans, lines: lines)
}

private func span(
  _ trace: String, _ id: String, parent: String? = nil, name: String = "GET /orders",
  isRoot: Bool = true, failed: Bool = false, isPastBudget: Bool = false
) -> PlannedSpan {
  PlannedSpan(
    operation: PlannedOperation(
      name: name, span: SpanRef(traceID: trace, spanID: id),
      parentSpanID: parent ?? (isRoot ? nil : "p"),
      startedAt: now, durationMicroseconds: 1_500, outcome: failed ? .failed : .ok,
      reason: failed ? "no stock" : nil, attributes: [], count: 1),
    isRoot: isRoot, isPastBudget: isPastBudget)
}

private let site = SourceFrame(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41)

/// A line of the message, a logged error of `site` when `isError`: its dedupe key is one of its own, as its place in its
/// batch is.
private func line(_ message: String, isError: Bool = false) -> PlannedServerLine {
  let severity: Severity = isError ? .error : .info
  return PlannedServerLine(
    line: Line(at: now, severity: severity, message: message, attributes: [], span: nil),
    error: isError
      ? PlannedLoggedError(
        error: LoggedError(
          atMilliseconds: now.rawValue / 1_000, severity: severity, message: message, count: 1,
          site: .swift(site)),
        dedupeKey: UUID().uuidString) : nil)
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
  try await withService { service, _, server in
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
        "operation_minutes", ["count", "failed", "over_budget", "problems"], by: "name")
        == [["INTEGER 3", "INTEGER 1", "INTEGER 0", "INTEGER 2"]])
  }
}

/// Its parent is the app's operation, and it is a root of the server it reached all the same, so a request is that server's
/// exposure. The app's rate weighs it, and its origin is the app.
@Test func aSpanAnAppsOperationMadeIsStillAServersRoot() async throws {
  try await withService { service, app, server in
    _ = try await service.send(
      batch(parts: [
        part("t-1", origin: "ios", sampledAt: half, spans: [span("t-1", "1", parent: "app")])
      ]))
    #expect(
      try await service.store.storedRows("operations", ["parent_span_id", "is_root"])
        == [["TEXT app", "INTEGER 1"]])
    #expect(
      try await service.spans()
        == [["TEXT 1", "REAL 2.0", "INTEGER 1", "INTEGER 0", "INTEGER \(app.rawValue)"]])
    #expect(
      try await service.store.storedRows("exposure_minutes", ["service_id", "units_estimated"])
        == [["INTEGER \(server.rawValue)", "REAL 2.0"]])
  }
}

/// A forged rate would be a forged weight, and a refusal would drop the batch's other requests: what such a part holds
/// of problems is kept as outside the sample, with its context, and a part of none is left out.
@Test func aPartOfARateNotHeldIsOutsideTheSample() async throws {
  try await withService { service, app, server in
    let sent = try await service.send(
      batch(
        parts: [
          part(
            "t-1", origin: "ios", sampledAt: quarter,
            spans: [span("t-1", "1-failed", failed: true), span("t-1", "2-context", isRoot: false)]),
          part(
            "t-2", origin: "web", sampledAt: half,
            spans: [span("t-2", "3-slow", isPastBudget: true)]),
          part(
            "t-3", sampledAt: half, spans: [span("t-3", "4-left-out")], lines: [line("left out")]),
          part("t-4", sampledAt: quarter, spans: [span("t-4", "5-held")]),
          // its process says itself it is outside the sample, and it is the context of nothing
          part("t-5", sampledAt: nil, spans: [span("t-5", "6-left-out")]),
        ],
        loose: [
          PlannedLooseLine(line: line("loose, left out"), sampledAt: half, before: []),
          PlannedLooseLine(
            line: line("loose error", isError: true), sampledAt: half, before: [line("before").line]
          ),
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
}

/// A name that is counted nowhere takes none of the service's places from one that is.
@Test func aProblemsContextTakesNoNamesPlace() async throws {
  try await withService { service, _, _ in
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
}

@Test func aBatchOrASpanSentAgainCountsNothingMore() async throws {
  try await withService { service, _, _ in
    let plan = batch(parts: [part("t-1", sampledAt: quarter, spans: [span("t-1", "1")])])
    _ = try await service.send(plan)
    #expect(try await service.ingest(plan, project: shop, now: now).0 == .alreadyStored)
    let again = try await service.send(batch("b-2", parts: plan.parts))
    #expect(again.operations == 0)
    #expect(again.roots == 0)
    #expect(try await service.exposure() == [["INTEGER 1", "REAL 4.0"]])
    #expect(
      try await service.store.storedRows("operation_minutes", ["count"], by: "name")
        == [["INTEGER 1"]])
  }
}

/// Judged by nothing: no exposure, no count, no deploy, and its rows kept.
@Test func aDebugServersBatchCountsNothing() async throws {
  try await withService { service, _, _ in
    let sent = try await service.send(
      batch(
        process: process(counts: false),
        parts: [part("t-1", sampledAt: quarter, spans: [span("t-1", "1", failed: true)])]))
    #expect(sent.operations == 1)
    #expect(sent.roots == 0)
    #expect(sent.deploy == nil)
    #expect(try await service.exposure().isEmpty)
    #expect(
      try await service.store.storedRows("operation_minutes", ["name"], by: "name").isEmpty)
  }
}

@Test func aServersReleaseIsADeployAtItsFirstRecord() async throws {
  try await withService { service, _, _ in
    let first = try await service.send(batch("b-1"))
    #expect(first.deploy != nil)
    // the next process of the release, and the first one's next batch, find it deployed
    #expect(try await service.send(batch("b-2", process: process(instance: "i-2"))).deploy == nil)
    #expect(try await service.send(batch("b-3")).deploy == nil)
    #expect(
      try await service.recordProcess(answeringSettingsFor: process(), project: shop, now: now)
        .deploy == nil)
    // a debug process's release waits for a production one, whose settings call is enough
    let debug = process(version: "9c1", counts: false)
    #expect(
      try await service.recordProcess(answeringSettingsFor: debug, project: shop, now: now).deploy
        == nil)
    let next = try await service.recordProcess(
      answeringSettingsFor: process(version: "9c1"), project: shop, now: now.adding(1))
    #expect(next.deploy != nil)
    // a release rolled back to was deployed before, and its records are taken as any
    #expect(try await service.send(batch("b-4")).deploy == nil)
    #expect(
      try await service.store.storedRows("deploys", ["id", "previous_id"])
        == [["INTEGER 1", "NULL"], ["INTEGER 2", "INTEGER 1"]])
  }
}

/// Its read made to fail, as no error a server sends does: what is said names its site and not its message.
@Test func aServersErrorThatIsNotReadIsNamedByItsSite() throws {
  let error = try #require(line("card 4242 declined", isError: true).error).error
  #expect(try readServerError(error).read.exceptions.map(\.message) == ["card 4242 declined"])
  let refused = #expect(throws: ServerErrorNotGrouped.self) {
    _ = try readServerError(error, budget: WorkBudget(bytes: 0, steps: 0))
  }
  #expect(refused == ServerErrorNotGrouped(site: .swift(site), unread: .tooMuchWork))
  #expect(
    refused?.description
      == "a fault of vigil's: a server's logged error at Shop/Orders.swift:41 was not read (tooMuchWork), so its "
      + "batch is not stored")
}

/// No server's record holds such an error, as its site is a source's place: the frame of a class R8 renamed, read without
/// its mapping, makes no group. Its batch fails whole, and is stored under the same id once each of its errors is grouped.
@Test func aServersErrorThatMakesNoGroupFailsItsBatch() async throws {
  try await withService { service, _, _ in
    let stack = LoggedError.Site.jvm([
      LoggedError.JVMFrame(className: "a.b", method: "c", file: "r8-map-id-0a1b", line: 1)
    ])
    var ungrouped = line("no stock", isError: true)
    ungrouped.error?.error.site = stack
    func errors(_ second: PlannedServerLine) -> ServerPlan {
      batch(
        loose: [line("card declined", isError: true), second].map {
          PlannedLooseLine(line: $0, sampledAt: nil, before: [])
        })
    }
    let failed = await #expect(throws: ServerErrorNotGrouped.self) {
      _ = try await service.send(errors(ungrouped))
    }
    #expect(failed == ServerErrorNotGrouped(site: stack, unread: nil))
    #expect(
      failed?.description
        == "a fault of vigil's: a server's logged error at a.b.c was read and made no group, so its batch is not stored"
    )
    for table in ["batches", "releases", "deploys", "instances", "groups", "reports", "lines"] {
      #expect(try await service.store.storedRows(table, []).isEmpty, "\(table)")
    }
    let sent = try await service.send(errors(line("no stock", isError: true)))
    #expect(sent.reports == 2)
    #expect(sent.lines == 2)
  }
}

@Test func aServersProcessKeepsItsHostOnce() async throws {
  try await withService { service, _, _ in
    _ = try await service.recordProcess(answeringSettingsFor: process(), project: shop, now: now)
    _ = try await service.send(batch(), at: now.adding(1))
    _ = try await service.send(batch("b-2", process: process(instance: "i-2", host: "web-2")))
    #expect(
      try await service.store.storedRows(
        "instances", ["instance", "host", "first_seen"], by: "instance") == [
          ["TEXT i-1", "TEXT web-1", "INTEGER \(now.rawValue)"],
          ["TEXT i-2", "TEXT web-2", "INTEGER \(now.rawValue)"],
        ])
  }
}

/// A carried rate is followed by what a server is answered with: each service's current rate, then those it replaced
/// that ingest still takes.
@Test func aServerIsAnsweredWithTheRatesOfEveryService() async throws {
  try await withService { service, app, _ in
    try await service.store.write { tx in
      let held = try #require(try tx.read.service(project: shop, name: "ios"))
      try tx.setSettings(held.settings.settingRate(quarter, at: now), of: app)
    }
    let (answer, _) = try await service.recordProcess(
      answeringSettingsFor: process(), project: shop, now: now)
    #expect(answer.settings.rate == quarter)
    #expect(
      answer.origins == [
        OriginRates(service: "ios", rates: [quarter, half]),
        OriginRates(service: "shop-api", rates: [quarter]),
      ])
  }
}

/// A process follows a new rate from its next batch, so what it sampled before comes at the one replaced.
@Test func aRateReplacedLatelyIsStillHeld() async throws {
  try await withService { service, app, server in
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
}

@Test func aServersOperationPastTheNamesIsCountedAsOther() async throws {
  try await withService { service, _, _ in
    let spans = (0...maxOperationNames).map { span("t-1", "\($0)", name: "GET /\($0)") }
    _ = try await service.send(batch(parts: [part("t-1", sampledAt: quarter, spans: spans)]))
    let rows = try await service.store.storedRows("operations", ["name", "attributes"])
    #expect(
      rows.last == [
        "TEXT \(otherOperations)",
        #"TEXT [{"key":"\#(ownNameAttribute)","value":"GET /\#(maxOperationNames)"}]"#,
      ])
  }
}

/// A duration's brief shows runs its p95 was read of, and one sent as a problem's context is none.
@Test func aBriefsSampleIsNeverAProblemsContext() async throws {
  try await withService { service, _, server in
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
}

extension Service {
  /// The groups' counts in each release.
  fileprivate func events() async throws -> [[String]] {
    try await store.storedRows("group_releases", ["group_id", "events"], by: "group_id")
  }

  /// Whether each report keeps its body, and its group.
  fileprivate func reports() async throws -> [[String]] {
    try await store.storedRows("reports", ["blob_key", "group_id"]).map { row in
      [row[0] == "NULL" ? "no body" : "body", row[1]]
    }
  }
}

/// A stop may come while it is being stored that a reading begins: what a stop stores waits for that, and takes it back.
@Test func aStopTakesBackAReadingThatIsJustBeginning() async throws {
  try await withService { service, app, _ in
    let id = ReportID(rawValue: 1)
    try await service.store.write { tx in
      let release = try tx.ensureRelease(service: app, version: "1.0", build: "1", at: now)
      _ = try tx.insertReport(
        service: app, release: release, instance: "i-1", at: now, kind: .androidExit,
        dedupeKey: "k", loggedAt: nil, blobKey: "k", counts: true,
        launch: tx.insertLaunch(
          ReportLaunch(osVersion: "14", deviceModel: "Pixel 8", appBinaries: [], sampledAt: .whole),
          service: app, release: release, at: now
        ).id)
    }
    let (begun, begin) = AsyncStream<Void>.makeStream()
    async let beginning: Void = service.store.write { tx in
      try tx.beginReading(of: id)
      begin.finish()
      // the write goes on for longer than a stop that asked first whether a reading is on takes to have its answer
      for _ in 0..<20_000 {
        try tx.beginReading(of: id)
      }
    }
    for await _ in begun {}
    try await service.takeBackReading()
    try await beginning
    let isRead = try await service.store.read { tx in try tx.reportBeingRead() }
    #expect(isRead == nil)
  }
}

/// Grouped by its site, in the transaction that stores it: it lacks no symbol file, so it waits for no worker.
@Test func aServersLoggedErrorIsGroupedAsItIsStored() async throws {
  try await withService { service, _, _ in
    let sent = try await service.send(
      batch(
        parts: [part("t-1", sampledAt: quarter, lines: [line("no stock of 7", isError: true)])],
        loose: [
          PlannedLooseLine(line: line("no stock of 8", isError: true), sampledAt: nil, before: [])
        ]))
    #expect(sent.reports == 2)
    #expect(
      try await service.store.storedRows("groups", ["title", "outcome"]) == [
        ["TEXT Shop/Orders.swift place(_:): no stock of 7", "TEXT loggedError"]
      ])
    #expect(try await service.events() == [["INTEGER 1", "INTEGER 2"]])
    #expect(try await service.reports() == [["body", "INTEGER 1"], ["body", "INTEGER 1"]])
    #expect(try await service.symbolicateNext(now: now) == nil)
    // which the lines that led to it are found by
    #expect(
      try await service.store.storedRows("reports", ["trace_id"]) == [["TEXT t-1"], ["NULL"]])
    // no launch said an OS version or a device model
    #expect(try await service.store.storedRows("group_shares", ["value"]).isEmpty)
    let stored = try await service.report(ReportID(rawValue: 1), skip: 0)
    #expect(
      try JSONDecoder().decode(LoggedError.self, from: try #require(stored?.body)).message
        == "no stock of 7")
  }
}

/// Outside the sample a problem past the keep rule is counted, and neither it nor its trace stored; in it the trace is
/// stored, as its other records count, and the body alone goes.
@Test func aServersErrorPastTheKeepRuleIsCountedAlone() async throws {
  try await withService { service, _, _ in
    func outside(_ n: Int) -> PlannedPart {
      part(
        "t-\(n)", sampledAt: nil, spans: [span("t-\(n)", "\(n)")],
        lines: [line("context \(n)"), line("no stock", isError: true)])
    }
    let first = try await service.send(batch(parts: (1...4).map(outside)))
    #expect(first.reports == 4)
    #expect(first.operations == 3)
    #expect(first.lines == 6)
    #expect(first.pastKeep == 1)
    let sampled = try await service.send(
      batch(
        "b-2",
        parts: [
          part(
            "t-5", sampledAt: quarter, spans: [span("t-5", "5")],
            lines: [line("no stock", isError: true)])
        ]))
    #expect(sampled.operations == 1)
    #expect(sampled.lines == 1)
    #expect(sampled.pastKeep == 0)
    #expect(
      try await service.reports().map(\.[0]) == ["body", "body", "body", "no body", "no body"])
    #expect(try await service.events() == [["INTEGER 1", "INTEGER 5"]])
    // the next hour keeps its own newest
    let later = try await service.send(
      batch("b-3", parts: (6...8).map(outside)), at: now.adding(3_600_000_000))
    #expect(later.operations == 2)
    #expect(later.pastKeep == 1)
    #expect(try await service.events() == [["INTEGER 1", "INTEGER 8"]])
  }
}

/// A problem operation has no body, so its row is what the rule keeps; its count stays whole.
@Test func aServersProblemOperationPastTheKeepRuleIsCountedAlone() async throws {
  try await withService { service, _, _ in
    func outside(_ n: Int, name: String = "GET /orders", lines: [PlannedServerLine] = [])
      -> PlannedPart
    {
      part(
        "t-\(n)", sampledAt: nil,
        spans: [
          span("t-\(n)", "\(n)-root", name: name, failed: true),
          span("t-\(n)", "\(n)-db", name: "db", isRoot: false),
        ], lines: lines)
    }
    let sent = try await service.send(
      batch(
        parts: (1...5).map { outside($0) } + [
          // a problem the rule keeps keeps its whole trace, the problem past the rule with it
          outside(6, lines: [line("no stock", isError: true)]), outside(7, name: "POST /pay"),
        ]))
    #expect(sent.pastKeep == 2)
    #expect(sent.operations == 10)
    let kept = [1, 2, 3, 6, 7].flatMap { ["TEXT \($0)-db", "TEXT \($0)-root"] }
    #expect(try await service.spans().map(\.[0]) == kept)
    #expect(
      try await service.store.storedRows("operation_minutes", ["name", "problems"], by: "name")
        == [["TEXT GET /orders", "INTEGER 6"], ["TEXT POST /pay", "INTEGER 1"]])
    // one stored already is counted once, whether the rule would keep it now or not, and is not said as past the rule
    let again = try await service.send(batch("b-2", parts: [outside(1)]))
    #expect(again.pastKeep == 0)
    #expect(
      try await service.store.storedRows("operation_minutes", ["problems"], by: "name").first
        == ["INTEGER 6"])
    // a part is past it with one problem that is counted here alone, whatever was stored before of its others
    var more = outside(1)
    more.spans.append(span("t-1", "1-more", name: "GET /orders", isRoot: false, failed: true))
    #expect(try await service.send(batch("b-3", parts: [more])).pastKeep == 1)
    #expect(
      try await service.store.storedRows("operation_minutes", ["problems"], by: "name").first
        == ["INTEGER 7"])
    // a logged error is its own in each batch, so a part that is sent again with one is counted again
    for (id, pastKeep) in [("b-4", 0), ("b-5", 0), ("b-6", 1)] {
      let logged = outside(1, lines: [line("no stock", isError: true)])
      #expect(try await service.send(batch(id, parts: [logged])).pastKeep == pastKeep, "\(id)")
    }
  }
}

/// The clock may step back over the start of an hour: what arrived in the later one takes none of the earlier one's room.
@Test func anHoursProblemOperationsAreKeptWhateverCameInALaterHour() async throws {
  try await withService { service, _, _ in
    func sent(_ numbers: ClosedRange<Int>, at time: Timestamp) async throws -> StoredServerBatch {
      try await service.send(
        batch(
          "b-\(numbers.lowerBound)",
          parts: numbers.map { n in
            part("t-\(n)", sampledAt: nil, spans: [span("t-\(n)", "\(n)", failed: true)])
          }), at: time)
    }
    // the release's first, which fill the later hour
    #expect(try await sent(1...4, at: now.adding(3_600_000_000)).pastKeep == 1)
    let earlier = try await sent(5...7, at: now)
    #expect(earlier.operations == 2)
    #expect(earlier.pastKeep == 1)
  }
}

/// The lines before an error in no span are its report's, and go with its body.
@Test func aLooseErrorsLinesBeforeAreItsReports() async throws {
  try await withService { service, _, _ in
    let loose = (1...4).map { n in
      PlannedLooseLine(
        line: line("error \(n)", isError: true), sampledAt: n == 4 ? quarter : nil,
        before: [line("before \(n)").line])
    }
    let sent = try await service.send(batch(loose: loose))
    #expect(sent.reports == 4)
    #expect(sent.pastKeep == 0)
    let none = "NULL"
    #expect(
      try await service.store.storedRows("lines", ["message", "weight", "context_of_report"]) == [
        ["TEXT before 1", "REAL 0.0", "INTEGER 1"], ["TEXT error 1", "REAL 1.0", none],
        ["TEXT before 2", "REAL 0.0", "INTEGER 2"], ["TEXT error 2", "REAL 1.0", none],
        ["TEXT before 3", "REAL 0.0", "INTEGER 3"], ["TEXT error 3", "REAL 1.0", none],
        // in the sample its own line counts, whatever became of its body
        ["TEXT error 4", "REAL 1.0", none],
      ])
    let past = try await service.send(
      batch(
        "b-2",
        loose: [
          PlannedLooseLine(
            line: line("error 5", isError: true), sampledAt: nil, before: [line("before 5").line])
        ]))
    #expect(past.lines == 0)
    #expect(past.pastKeep == 1)
  }
}

/// Problems a process counted past its cap add to the counts every rule reads, and make a group and its title when no
/// error sent whole has.
@Test func aServersCountedProblemsAreCountedWithNoRow() async throws {
  try await withService { service, app, server in
    let errors = PlannedCount(
      subject: .loggedError(
        LoggedError(
          atMilliseconds: 0, severity: .error, message: "no stock", count: 12, site: .swift(site))),
      count: 12)
    let sent = try await service.send(
      batch(
        loose: [
          PlannedLooseLine(line: line("no stock", isError: true), sampledAt: nil, before: [])
        ],
        counted: [
          errors,
          PlannedCount(subject: .operation("GET /orders", origin: "ios"), count: 7),
          PlannedCount(subject: .operation("GET /orders", origin: "web"), count: 2),
          // the server itself, as no service named web is known: added to the minute's
          PlannedCount(subject: .operation("GET /orders", origin: "shop-api"), count: 3),
        ]))
    #expect(sent.counted == 24)
    #expect(sent.reports == 1)
    #expect(
      try await service.store.storedRows("groups", ["title"])
        == [["TEXT Shop/Orders.swift place(_:): no stock"]])
    #expect(try await service.events() == [["INTEGER 1", "INTEGER 13"]])
    #expect(
      try await service.store.storedRows("error_minutes", ["count"]) == [["INTEGER 13"]])
    #expect(
      try await service.store.storedRows(
        "operation_minutes", ["origin_service_id", "count", "problems"], by: "origin_service_id")
        == [
          ["INTEGER \(app.rawValue)", "INTEGER 0", "INTEGER 7"],
          ["INTEGER \(server.rawValue)", "INTEGER 0", "INTEGER 5"],
        ])
    // a count alone makes the group of the next release's first errors
    _ = try await service.send(batch("b-3", process: process(version: "c2"), counted: [errors]))
    #expect(
      try await service.events() == [["INTEGER 1", "INTEGER 13"], ["INTEGER 1", "INTEGER 12"]])
    // a debug process's count toward nothing
    let debug = try await service.send(
      batch("b-2", process: process(counts: false), counted: [errors]))
    #expect(debug.counted == 0)
    #expect(try await service.events().count == 2)
  }
}

/// The servers' SDK counts the operations past those that a minute tells apart as one, by vigil's own name for the rest,
/// which is no operation: it takes none of the service's places, and a deploy judges none by it.
@Test func aServersCountOfItsOtherOperationsIsNoOperations() async throws {
  try await withService { service, _, _ in
    let sent = try await service.send(
      batch(counted: [
        PlannedCount(subject: .operation(otherOperations, origin: "shop-api"), count: 195)
      ]))
    #expect(sent.counted == 195)
    #expect(try await service.store.storedRows("operation_names", ["name"]).isEmpty)
    #expect(
      try await service.store.storedRows("operation_minutes", ["name", "problems"], by: "name")
        == [["TEXT (other)", "INTEGER 195"]])
  }
}

@Test func aCountAloneMakesItsGroupWithItsTitle() async throws {
  try await withService { service, _, _ in
    _ = try await service.send(
      batch(counted: [
        PlannedCount(
          subject: .loggedError(
            LoggedError(
              atMilliseconds: 0, severity: .error, message: "no stock", count: 4, site: .swift(site)
            )),
          count: 4)
      ]))
    #expect(
      try await service.store.storedRows("groups", ["title", "outcome"]) == [
        ["TEXT Shop/Orders.swift place(_:): no stock", "TEXT loggedError"]
      ])
    #expect(try await service.events() == [["INTEGER 1", "INTEGER 4"]])
  }
}

/// Each release keeps a name's first problems, and each hour its newest; those of the sample are among them.
@Test func aNamesProblemsAreKeptByReleaseAndHour() async throws {
  try await withService { service, _, _ in
    func sent(_ n: Int, version: String = "c1", sampled: Bool = false, hours: Int64 = 0)
      async throws -> Int
    {
      try await service.send(
        batch(
          "b-\(n)", process: process(version: version),
          parts: [
            part(
              "t-\(n)", sampledAt: sampled ? quarter : nil,
              spans: [span("t-\(n)", "\(n)", failed: true)])
          ]), at: now.adding(hours * 3_600_000_000)
      ).operations
    }
    for n in 1...3 {
      let kept = try await sent(n, sampled: true)
      #expect(kept == 1)
    }
    #expect(try await sent(4) == 0)
    #expect(try await sent(5, version: "c2") == 1)
    #expect(try await sent(6, hours: 1) == 1)
    #expect(try await sent(7, hours: 1) == 1)
    #expect(try await sent(8, hours: 1) == 0)
  }
}

/// It has no row that says it was counted: a cost stated (server/SPEC.md, hazard 8), as an SDK sends a batch again under
/// its own id.
@Test func aProblemPastTheKeepRuleSentAgainIsCountedAgain() async throws {
  try await withService { service, _, _ in
    func send(_ id: String, _ spans: ClosedRange<Int>) async throws {
      _ = try await service.send(
        batch(
          id,
          parts: spans.map { n in
            part("t-\(n)", sampledAt: nil, spans: [span("t-\(n)", "\(n)", failed: true)])
          }))
    }
    try await send("b-1", 1...4)
    try await send("b-2", 4...4)
    #expect(
      try await service.store.storedRows("operation_minutes", ["problems"], by: "name") == [
        ["INTEGER 5"]
      ])
  }
}

/// A batch is stored once a project, so another project's key may send the same: each has its own report.
@Test func theSameBatchOfTwoProjectsIsStoredInEach() async throws {
  try await withService { service, _, _ in
    try await service.store.write { tx in _ = try tx.insertProject(slug: "notes") }
    let notes = ProjectID(rawValue: 2)
    // whole in each: a span of one project's, stored or only counted past the keep rule, is none of the other's
    let plan = batch(
      parts: (1...4).map { n in
        part("t-\(n)", sampledAt: nil, spans: [span("t-\(n)", "\(n)", failed: true)])
      } + [part("t-5", sampledAt: .whole, spans: [span("t-5", "5")])],
      loose: [PlannedLooseLine(line: line("no stock", isError: true), sampledAt: nil, before: [])])
    try await service.store.write { tx in
      let server = try tx.ensureService(project: shop, name: "shop-api")
      try tx.setSettings(server.settings.settingRate(.whole, at: now), of: server.id)
    }
    for project in [shop, notes] {
      let (outcome, _) = try await service.ingest(plan, project: project, now: now)
      let sent = try stored(outcome)
      #expect(sent.reports == 1)
      #expect(sent.operations == 4)
      #expect(sent.pastKeep == 1)
      #expect(sent.roots == 1)
    }
    #expect(
      try await service.exposure()
        == [["INTEGER 1", "REAL 1.0"], ["INTEGER 1", "REAL 1.0"]])
    #expect(
      try await service.store.storedRows("operation_minutes", ["problems"], by: "name")
        == [["INTEGER 4"], ["INTEGER 4"]])
    #expect(
      try await service.reports() == [["body", "INTEGER 1"], ["body", "INTEGER 2"]])
  }
}

/// An install id is the app's own word, and a copied device or a caller repeats one: each project has its own report, and one
/// sent again to the same is not counted again.
@Test func theSameReportsOfTwoProjectsAppsAreStoredInEach() async throws {
  try await withService { service, _, _ in
    try await service.store.write { tx in _ = try tx.insertProject(slug: "notes") }
    let release = ReleaseName(version: "2.3.0", build: "119")
    let kinds: [ReportKind] = [.loggedError, .androidExit, .metricKitDiagnostic]
    func plan(_ batchID: String) -> IngestPlan {
      IngestPlan(
        batchID: batchID, instance: "install-1", service: .ios, release: release, counts: true,
        startsSession: false, sampled: false, rate: half, debugIDs: [], mapIDLeftOut: false,
        lines: [], operations: [],
        reports: kinds.map {
          PlannedReport(
            kind: $0, release: release, dedupeKey: $0.rawValue, body: Data("{}".utf8), loggedAt: nil
          )
        }, unreadable: 0,
        launch: ReportLaunch(osVersion: "26.1", deviceModel: "x", appBinaries: [], sampledAt: nil),
        appBinariesLeftOut: 0, deviceTextsCut: 0, attributesLeftOut: 0)
    }
    for (project, batchID, reports) in [
      (shop, "b-1", 3), (ProjectID(rawValue: 2), "b-1", 3), (shop, "b-2", 0),
    ] {
      let (outcome, _) = try await service.ingest(plan(batchID), project: project, now: now)
      guard case .stored(let stored) = outcome else {
        throw TestFailure(description: "\(outcome), not stored")
      }
      #expect(stored.reports == reports, "\(batchID) of \(project)")
      #expect(stored.duplicateReports == 3 - reports, "\(batchID) of \(project)")
    }
  }
}

@Test func aDebugServersErrorJoinsNoGroup() async throws {
  try await withService { service, _, _ in
    let sent = try await service.send(
      batch(
        process: process(counts: false),
        parts: (1...5).map { n in
          part("t-\(n)", sampledAt: nil, spans: [span("t-\(n)", "\(n)", failed: true)])
        },
        loose: [
          PlannedLooseLine(line: line("no stock", isError: true), sampledAt: quarter, before: [])
        ]))
    #expect(try await service.reports() == [["no body", "NULL"]])
    // no count could keep them by a rule
    #expect(sent.operations == 5)
    #expect(sent.pastKeep == 0)
    let outside = try await service.send(
      batch(
        "b-2", process: process(counts: false),
        parts: [
          part(
            "t-6", sampledAt: nil, spans: [span("t-6", "6")],
            lines: [line("no stock", isError: true)])
        ],
        loose: [
          PlannedLooseLine(
            line: line("no stock", isError: true), sampledAt: nil, before: [line("asked").line])
        ]))
    #expect(outside.operations == 1)
    #expect(outside.lines == 3, "the trace's, the error's and the one before it")
    #expect(outside.pastKeep == 0)
    #expect(try await service.store.storedRows("groups", ["title"]).isEmpty)
  }
}

/// An app's install outside the sample sends its problems alone, and a fleet of them one name's each: the rule holds them
/// as it does a server's.
@Test func anAppsProblemOperationPastTheKeepRuleIsCountedAlone() async throws {
  try await withService { service, _, _ in
    func sent(_ n: Int, sampled: Bool = false, as batchID: String? = nil) async throws
      -> StoredBatch
    {
      let run = span("t-\(n)", "\(n)", name: "checkout", failed: true).operation
      let plan = IngestPlan(
        batchID: batchID ?? "b-\(n)", instance: "i-\(n)", service: .ios,
        release: ReleaseName(version: "1", build: "1"), counts: true, startsSession: false,
        sampled: sampled, rate: half, debugIDs: [], mapIDLeftOut: false,
        lines: [
          PlannedLine(
            line: line("before").line, contextOf: sampled ? nil : .operation(0),
            weight: Estimated(weight: 0))
        ],
        operations: [run], reports: [], unreadable: 0,
        launch: ReportLaunch(
          osVersion: "18", deviceModel: "iPhone", appBinaries: [], sampledAt: nil),
        appBinariesLeftOut: 0, deviceTextsCut: 0, attributesLeftOut: 0)
      guard case .stored(let stored) = try await ingest(plan, by: service) else {
        throw TestFailure(description: "not stored")
      }
      return stored
    }
    for n in 1...3 {
      #expect(try await sent(n).operations == 1)
    }
    let past = try await sent(4)
    #expect(past.operations == 0)
    #expect(past.lines == 0)
    #expect(past.pastKeep == 1)
    // one stored before was counted then, and is not said as past the rule
    let again = try await sent(1, as: "b-1-again")
    #expect(again.operations == 0)
    #expect(again.pastKeep == 0)
    // one in the sample is stored whatever its outcome
    #expect(try await sent(5, sampled: true).operations == 1)
    #expect(
      try await service.store.storedRows("operation_minutes", ["problems"], by: "name") == [
        ["INTEGER 5"]
      ])
  }
}

private func ingest(_ plan: IngestPlan, by service: Service) async throws -> IngestOutcome {
  let (outcome, _) = try await service.ingest(plan, project: shop, now: now)
  return outcome
}

/// A server's rows are counted under the service whose rate sampled the trace that made them, apart from those a lower
/// rate would not leave out: an error's report, what came from outside the sample, and the process's own lines. A
/// problem's trace in the sample would be left out with it past the keep rule. A counted problem is no row, and a batch
/// sent again adds none.
@Test func aBatchsRowsAreCountedByTheOriginOfTheirTrace() async throws {
  try await withService { service, _, _ in
    let sent = batch(
      parts: [
        part("t-1", sampledAt: quarter, spans: [span("t-1", "1")], lines: [line("one")]),
        part(
          "t-2", sampledAt: quarter, spans: [span("t-2", "2")], lines: [line("two", isError: true)]),
        part(
          "t-3", origin: "ios", sampledAt: half,
          spans: [span("t-3", "3"), span("t-3", "4", isRoot: false)], lines: [line("three")]),
        part("t-4", sampledAt: quarter, spans: [span("t-4", "5", failed: true)]),
        part("t-5", sampledAt: nil, spans: [span("t-5", "6", failed: true)]),
      ],
      loose: [
        PlannedLooseLine(line: line("four"), sampledAt: quarter, before: []),
        PlannedLooseLine(
          line: line("five", isError: true), sampledAt: nil, before: [line("b").line]),
      ],
      counted: [
        PlannedCount(subject: .operation("GET /orders", origin: "shop-api"), count: 7)
      ], own: [line("six").line])
    _ = try await service.send(sent)
    _ = try await service.ingest(sent, project: shop, now: now)
    let days = try await service.store.read { tx in try tx.serviceDays(now.day, of: shop) }
    // the server's of the sample: t-1's span and line, t-2's span and line, four, and t-4's span; the others: t-2's
    // report, five with its report and the line before it, t-5's span, and six
    #expect(days.map(\.service) == ["shop-api", "shop-api"])
    #expect(days.map(\.origin) == ["ios", "shop-api"])
    #expect(days.map(\.rate) == [half, quarter])
    #expect(
      days.map(\.use.rows) == [
        Portion(all: 3, sampled: 3), Portion(all: 12, sampled: 6),
      ])
  }
}

/// An app's rows a lower rate would leave out are its sampled install's lines and operations, a problem's too: past the
/// keep rule one from outside the sample is no row. A report and the lines beside it come from any install.
@Test func anAppsRowsAreCountedApartFromItsReports() async throws {
  try await withService { service, _, _ in
    let release = ReleaseName(version: "1", build: "1")
    func beside(_ context: ContextTarget?) -> PlannedLine {
      PlannedLine(line: line("beside").line, contextOf: context, weight: Estimated(weight: 0))
    }
    func plan(_ id: String, sampled: Bool) -> IngestPlan {
      IngestPlan(
        batchID: id, instance: "i-1", service: .ios, release: release,
        counts: true, startsSession: false, sampled: sampled, rate: half, debugIDs: [],
        mapIDLeftOut: false,
        lines: [beside(.operation(0)), beside(.report(0))] + (sampled ? [beside(nil)] : []),
        operations: [span("t-1", "\(id)1", name: "pay", failed: true).operation]
          + (sampled ? [span("t-1", "\(id)2", name: "pay").operation] : []),
        reports: [
          PlannedReport(
            kind: .loggedError, release: release, dedupeKey: id, body: Data("{}".utf8),
            loggedAt: nil)
        ], unreadable: 0,
        launch: ReportLaunch(
          osVersion: "18", deviceModel: "iPhone", appBinaries: [], sampledAt: nil),
        appBinariesLeftOut: 0, deviceTextsCut: 0, attributesLeftOut: 0)
    }
    _ = try await ingest(plan("a", sampled: true), by: service)
    _ = try await ingest(plan("b", sampled: false), by: service)
    let days = try await service.store.read { tx in try tx.serviceDays(now.day, of: shop) }
    // of the sample: both operations, the line beside the first and the launch's own; then a report, its batch's launch and
    // its line of each, and the operation from outside the sample with its line
    #expect(days.map(\.use.rows) == [Portion(all: 12, sampled: 4)])
  }
}

/// The SDKs sample a debug build at the service's rate as they do production, so a lower one leaves its rows out too.
@Test func aDebugBuildsRowsInTheSampleAreCountedAsSampled() async throws {
  try await withService { service, _, _ in
    _ = try await ingest(
      IngestPlan(
        batchID: "a", instance: "i-1", service: .ios,
        release: ReleaseName(version: "1", build: "1"),
        counts: false, startsSession: false, sampled: true, rate: half, debugIDs: [],
        mapIDLeftOut: false,
        lines: [
          PlannedLine(line: line("one").line, contextOf: nil, weight: Estimated(weight: 0))
        ],
        operations: [span("t-1", "1", name: "pay").operation], reports: [], unreadable: 0,
        launch: ReportLaunch(
          osVersion: "18", deviceModel: "iPhone", appBinaries: [], sampledAt: nil),
        appBinariesLeftOut: 0, deviceTextsCut: 0, attributesLeftOut: 0),
      by: service)
    _ = try await service.ingest(
      batch(
        process: process(counts: false),
        parts: [part("t-2", sampledAt: quarter, spans: [span("t-2", "2")], lines: [line("two")])],
        loose: [PlannedLooseLine(line: line("three"), sampledAt: quarter, before: [])]),
      project: shop, now: now)
    let days = try await service.store.read { tx in try tx.serviceDays(now.day, of: shop) }
    #expect(
      days.map(\.use.rows) == [
        Portion(all: 2, sampled: 2), Portion(all: 3, sampled: 3),
      ])
  }
}

/// An iOS app's frame whose symbol file is missing is known as the app's by the binaries its report listed, so the brief
/// of its finding shows it where it leaves the system's out.
@Test func aBriefShowsAnAppsFrameAmongMoreOfTheSystemsThanItHolds() async throws {
  try await withService { service, app, _ in
    let frames = (0..<40).map { place in
      Frame.native(
        NativeFrame(
          binary: place == 35 ? "Shop" : "UIKitCore", offset: UInt64(place), function: nil,
          file: nil,
          line: nil, naming: .noSymbolFile(DebugID(kind: .machO, id: "3aa44474"))))
    }
    let listed = ReportLaunch(
      osVersion: "26.1", deviceModel: "iPhone17,1", appBinaries: ["Shop"], sampledAt: .whole)
    try await service.store.write { tx in
      let release = try tx.ensureRelease(service: app, version: "1", build: "1", at: now)
      let group = try #require(
        try tx.group(
          service: app, fingerprint: "f", title: "t", outcome: .crash, release: release, at: now))
      let id = try #require(
        try tx.insertReport(
          service: app, release: release, instance: "i-1", at: now, kind: .metricKitDiagnostic,
          dedupeKey: "k", loggedAt: nil, blobKey: "r", counts: true,
          launch: tx.insertLaunch(listed, service: app, release: release, at: now).id))
      _ = try tx.setSymbolication(
        .done(
          Resolved(
            outcome: .crash, unreadTrace: nil,
            exceptions: [
              Thrown(
                type: "SIGABRT", message: nil,
                frames: frames)
            ])), of: id)
      try tx.setGroup(group, of: id)
      _ = try tx.countErrors(
        1, in: group, release: release, instance: "i-1", launch: listed, at: now)
      _ = try tx.openUntracked(
        project: shop,
        Untracked(
          subject: .group(group, installs: GroupInstalls(installs: 1, isAtLeast: false)), events: 1,
          exposure: .whole(1),
          from: now.adding(-untrackedWeek), to: now), by: "vigil", at: now)
    }
    let brief = try await service.brief("1", now: now)
    #expect(brief.contains("\n  \"Shop +0x23\""), "\(brief)")
    #expect(!brief.contains("\"UIKitCore +0x22\""), "\(brief)")
  }
}

/// A server of many services answers its status all the same: past the names one call reads, a service's operations are
/// not compared, and its answer says that they were not.
@Test func theStatusReadsTheOperationsOfAsManyNamesAsItsTimeAllows() async throws {
  try await withService { service, _, _ in
    try await service.store.write { tx in
      for index in 1...5 {
        let id = try tx.ensureService(project: shop, name: "s\(index)").id
        let release = try tx.ensureRelease(service: id, version: "1", build: "", at: now)
        _ = try tx.insertDeploy(
          of: release, at: now, range: .unknown(reason: .baseline),
          verification: .made(firstLookAt: now))
        for name in 1...maxOperationNames {
          _ = try tx.operationName("op\(name)", service: id)
        }
      }
    }
    let status = try await service.status(slug: nil, now: now)
    let deploys = status.projects.flatMap(\.services).compactMap(\.newest)
    #expect(deploys.map(\.comparison?.areOperationsRead) == [true, true, true, true, false])
  }
}

/// A symbol file whose row could not be written replaces nothing and leaves nothing.
@Test func anUploadThatFailsKeepsTheFileItWouldHaveReplaced() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    let lever = folder.appending(path: "database-fails")
    try await Store.make(at: path)
    let blobs = Blobs(root: folder.appending(path: "blobs"))
    let service = Service(
      store: try await Store(path: path, failingWhileFileAt: lever.path), blobs: blobs)
    do {
      _ = try await service.store.write { tx in try tx.insertProject(slug: "shop") }
      try await store(mapping("abc", "# first"), in: service)
      let stored = try symbolFiles(service)
      #expect(stored.count == 1)
      try Data("writes".utf8).write(to: lever)
      await #expect(throws: StoreError.self) {
        try await store(mapping("abc", "# second"), in: service)
      }
      #expect(try symbolFiles(service) == stored)
      #expect(try blobs.read(BlobKey(rawValue: stored[0])) == mapping("abc", "# first"))
    } catch {
      await service.close()
      throw error
    }
    await service.close()
  }
}

/// The time before a deploy holds the one before it where the two are within the hours compared, and then only.
@Test func theStatusSaysThatTheTimeBeforeHoldsAnotherDeploy() async throws {
  try await withService { service, _, _ in
    let hour: Int64 = 3_600_000_000
    try await service.store.write { tx in
      for (name, hoursApart) in [("near", 1), ("far", 30)] {
        let id = try tx.ensureService(project: shop, name: name).id
        for (version, at) in [("1", now), ("2", now.adding(Int64(hoursApart) * hour))] {
          let release = try tx.ensureRelease(service: id, version: version, build: "", at: now)
          _ = try tx.insertDeploy(
            of: release, at: at, range: .unknown(reason: .baseline),
            verification: .made(firstLookAt: at))
        }
      }
    }
    // two hours after the newest of each, so as many before it are compared
    func previous(_ name: String, hours: Int64) async throws -> Timestamp? {
      let status = try await service.status(slug: nil, now: now.adding(hours * hour))
      return status.projects.flatMap(\.services).first { $0.name == name }?.newest?.previousWithin
    }
    #expect(try await previous("near", hours: 3) == now)
    #expect(try await previous("far", hours: 32) == nil)
  }
}
