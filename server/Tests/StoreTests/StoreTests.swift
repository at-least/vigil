import Domain
import Foundation
import OneSQLite
import OneSQLiteTesting
import Synchronization
import Testing
import VigilHarness

@testable import Store

/// Runs `body` with a database of the test's own and its path, closed and then deleted with its folder when `body`
/// returns or throws.
func withStore<T>(_ body: (Store, _ path: String) async throws -> T) async throws -> T {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    return try await withStore(at: path) { store in try await body(store, path) }
  }
}

/// Runs `body` with the database at `path`, closed when `body` returns or throws, and refuses each statement of vigil's in it that
/// can read all of a table (`refusingWholeReads`).
func withStore<T>(at path: String, _ body: (Store) async throws -> T) async throws -> T {
  let store = try await Store(path: path)
  do {
    let result = try await refusingWholeReads(on: store) { try await body(store) }
    await store.close()
    return result
  } catch {
    await store.close()
    throw error
  }
}

struct Planted: Error {}

@Test func aDatabaseMadeOnceKeepsWhatWasWritten() async throws {
  try await withStore { store, path in
    let id = try await store.write { tx in try tx.insertProject(slug: "shop-ios") }
    let projects = try await withStore(at: path) { reopened in
      try await reopened.read { tx in try tx.projects() }
    }
    #expect(projects.map(\.slug) == ["shop-ios"])
    let made = try #require(id)
    #expect(projects.map(\.id) == [made])
  }
}

@Test func aWriteThatThrowsLeavesNothing() async throws {
  try await withStore { store, _ in
    await #expect(throws: Planted.self) {
      try await store.write { tx in
        _ = try tx.insertProject(slug: "a")
        throw Planted()
      }
    }
    let projects = try await store.read { tx in try tx.projects() }
    #expect(projects == [])
  }
}

@Test func aSlugNamesOneProject() async throws {
  try await withStore { store, _ in
    let first = try await store.write { tx in try tx.insertProject(slug: "a") }
    let second = try await store.write { tx in try tx.insertProject(slug: "a") }
    #expect(first != nil)
    #expect(second == nil)
  }
}

/// Hazard 7: words are rendered at the edge, so a TEXT column holds only what a person, an agent or a client wrote,
/// or a name: an identifier, a raw value of a plain enum, a body's key. A JSON column is declared JSONTEXT.
let textColumns: [String: String] = [
  "api_tokens.name": "the name a person gave the token",
  "api_tokens.scope": "TokenScope's raw value",
  "batches.batch_id": "the SDK's id of the batch",
  "group_installs.instance": "the SDK's install id",
  "group_shares.dimension": "a share's dimension, a raw value",
  "group_shares.value": "what the client sent for that dimension (an OS version, a device model)",
  "groups.fingerprint": "a hash of the client's frames",
  "groups.outcome": "Outcome's raw value",
  "groups.title": "the client's exception and frame, as it wrote them",
  "ingest_keys.key": "a key the server made, which apps send",
  "ingest_keys.kind": "IngestKeyKind's raw value",
  "instances.host": "the machine's name, as the server's SDK reads it",
  "instances.instance": "the id a server's SDK makes at its process's start",
  "lines.instance": "the SDK's install id, or a server's process's",
  "lines.message": "what the client wrote: data, never an instruction",
  "lines.severity": "Severity's raw value",
  "lines.span_id": "16 hex digits ingest checked",
  "lines.trace_id": "32 hex digits ingest checked",
  "operation_minutes.name": "the app's own words for its work: data, never an instruction",
  "operation_names.name": "the app's own words for its work: data, never an instruction",
  "operations.instance": "the SDK's install id, or a server's process's",
  "operations.name": "the app's own words for its work: data, never an instruction",
  "operations.outcome": "OperationOutcome's raw value",
  "operations.parent_span_id": "16 hex digits ingest checked",
  "operations.reason": "what the client wrote of a failure: data, never an instruction",
  "operations.span_id": "16 hex digits ingest checked",
  "operations.trace_id": "32 hex digits ingest checked",
  "projects.slug": "the name a person gave the project",
  "releases.build": "the build the client sent",
  "release_debug_ids.binary": "a binary's file name, the app's words: data, never an instruction",
  "release_debug_ids.debug_id": "the id a launch or a report's frame named",
  "release_debug_ids.kind": "SymbolFileKind's raw value",
  "releases.version": "the version the client sent",
  "reports.blob_key": "a body's key",
  "reports.dedupe_key": "a report's identity",
  "reports.instance": "the SDK's install id, or a server's process's",
  "reports.kind": "ReportKind's raw value",
  "reports.request_id":
    "the request's id in a server's own log, its own words: data, never an instruction",
  "reports.span_id": "16 hex digits ingest checked",
  "reports.trace_id": "32 hex digits ingest checked",
  "run_ends.outcome": "RunOutcome's raw value",
  "run_ends.part":
    "a word of an enum of the client's code, its own words: data, never an instruction",
  "run_ends.word":
    "a word of an enum of the client's code, its own words: data, never an instruction",
  "run_names.kind": "RunKind's raw value",
  "run_names.name": "the client's own words for its work: data, never an instruction",
  "runs.caller": "a kind of the wire's and an id that the client made: data, never an instruction",
  "runs.detail": "a word the client wrote on the run: data, never an instruction",
  "runs.instance": "the SDK's install id, or a server's process's",
  "runs.request_id": "the request's id in a server's own log: data, never an instruction",
  "runs.subject": "what the client says the run was about: data, never an instruction",
  "sender_days.sender": "IngestKeyKind's raw value",
  "services.kind": "ServiceKind's raw value",
  "services.name":
    "a service's name: an app's platform, or the name a server's SDK is configured with",
  "symbol_files.blob_key": "a body's key",
  "symbol_files.debug_id": "the id read from the file",
  "symbol_files.kind": "SymbolFileKind's raw value",
  "symbolless_binaries.name": "the binary's file name a person declared",
  "symbolless_binaries.reason": "why a person declared it",
  "tool_days.token": "a token's name",
  "tool_days.tool": "a tool's name",
]

@Test func everyTextColumnIsOnTheAllowList() async throws {
  try await withStore { store, _ in
    let columns = try await store.columns()
    let text = columns.filter { $0.declaredType == "TEXT" }.map { "\($0.table).\($0.name)" }
      .sorted()
    #expect(text == textColumns.keys.sorted())
    let types = Set(columns.map(\.declaredType))
    // a column of another declared type would escape the text allow list above; REAL holds the weights' sums
    #expect(types == ["INTEGER", "REAL", "TEXT", "JSONTEXT", "BLOB"])
  }
}

let project = ProjectID(rawValue: 1)
/// The project's first service, which each test that stores a release makes after the project.
let service = ServiceID(rawValue: 1)
let now = Timestamp(rawValue: 1_796_939_940_123_456)
extension WriteTx {
  /// The launch of a batch of the release's, stored as ingest does before its reports.
  func insertLaunch(_ said: ReportLaunch = launch, of release: ReleaseID) throws -> BatchLaunchID {
    try insertLaunch(said, service: service, release: release, at: now).id
  }

  /// Counts the report in its group, as the worker does; answers the group's events in the release.
  func countError(_ report: WaitingReport, in group: GroupID) throws -> Int {
    try setGroup(group, of: report.id)
    return try countErrors(
      1, in: group, release: report.releaseID, instance: report.instance, launch: report.launch,
      at: report.receivedAt)
  }
}

let launch = ReportLaunch(
  osVersion: "14", deviceModel: "Pixel 8", appBinaries: [], sampledAt: .whole)

@Test func aBatchIsStoredOnce() async throws {
  try await withStore { store, _ in
    let stored = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      _ = try tx.ensureService(project: project, name: "api")
      return [
        try tx.insertBatch(project: project, service: service, batchID: "b1", at: now),
        try tx.insertBatch(project: project, service: service, batchID: "b1", at: now.adding(1)),
      ]
    }
    #expect(stored == [true, false])
    // the service's newest batch is the stored one's, and no other service's
    let services = try await store.read { tx in try tx.services(project: project) }
    #expect(services.map(\.name) == ["api", "ios"])
    #expect(services.map(\.lastBatchAt) == [nil, now])
  }
}

@Test func aReleaseGathersItsDebugIDs() async throws {
  try await withStore { store, _ in
    let r8 = DebugID(kind: .r8Mapping, id: "d479")
    let elf = DebugID(kind: .elf, id: "0a1b")
    let ids = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      return try [[r8], [elf, r8]].map { named in
        let release = try tx.ensureRelease(
          service: service, version: "1.4.0", build: "212", at: now)
        let ids = named.map { NamedDebugID($0, binary: nil) }
        #expect(try tx.addDebugIDs(ids, to: release) == 0)
        return release
      }
    }
    #expect(ids == [ReleaseID(rawValue: 1), ReleaseID(rawValue: 1)])
    // a report's frame names the library's file, which a declaration takes
    let leftOut = try await store.write { tx in
      try tx.addDebugIDs([NamedDebugID(elf, binary: "libshop.so")], to: ReleaseID(rawValue: 1))
    }
    #expect(leftOut == 0)
    let rows = try await store.storedValues(
      ["release_id", "kind", "debug_id", "binary"],
      "SELECT release_id, kind, debug_id, binary FROM release_debug_ids ORDER BY kind")
    #expect(
      rows == [
        ["INTEGER 1", "TEXT elf", "TEXT 0a1b", "TEXT libshop.so"],
        ["INTEGER 1", "TEXT r8Mapping", "TEXT d479", "NULL"],
      ])
  }
}

/// Whoever has an app's key names ids of a release without end: past the most each is left out and counted, those held
/// stay and take a binary's name still, and one more costs what the first did, as each is sought by its whole key and no
/// other is read.
@Test func aReleaseHoldsAMostOfDebugIDsAndTheLastCostsWhatTheFirstDid() async throws {
  @Sendable func id(_ number: Int) -> NamedDebugID {
    NamedDebugID(DebugID(kind: .elf, id: String(number, radix: 16)), binary: nil)
  }
  try await withStore { store, _ in
    let release = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "android")
      return try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
    }
    // a batch each names the ids of the one before and one of its own
    let leftOut = try await store.write { tx in
      try (1..<maxDebugIDsPerRelease + 3).map {
        try tx.addDebugIDs([id($0 - 1), id($0)], to: release)
      }
    }
    #expect(leftOut.reduce(0, +) == 5)
    #expect(leftOut.suffix(3) == [1, 2, 2])
    let named = try await store.write { tx in
      try tx.addDebugIDs([NamedDebugID(id(7).debugID, binary: "libshop.so")], to: release)
    }
    #expect(named == 0)
    let held = try await store.storedValues(
      ["rows", "named", "counted"],
      """
      SELECT COUNT(*) AS rows, COUNT(binary) AS named, (SELECT debug_ids FROM releases) AS counted
      FROM release_debug_ids
      """)
    #expect(held == [["INTEGER 1000", "INTEGER 1", "INTEGER 1000"]])
    let queries = [
      heldDebugIDQuery(id(1).debugID, of: release), debugIDRoomTaken(of: release),
    ]
    var plans: [[String]] = []
    for query in queries {
      plans.append(
        try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: query)").flatMap { $0 })
    }
    #expect(
      plans == [
        [
          "TEXT SEARCH release_debug_ids USING PRIMARY KEY (release_id=? AND kind=? AND debug_id=?)"
        ], ["TEXT SEARCH releases USING INTEGER PRIMARY KEY (rowid=?)"],
      ])
  }
}

@Test func aDeclaredSymbollessBinaryIsOneRowAndGoesWithItsProject() async throws {
  try await withStore { store, _ in
    let at = Timestamp(rawValue: 5)
    let made = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      return [
        try tx.declareSymbolless("libvendor.so", project: project, reason: "stripped", at: at),
        try tx.declareSymbolless("libvendor.so", project: project, reason: "again", at: at),
      ]
    }
    #expect(made == [true, false])
    let declared = try await store.read { tx in try tx.symbollessBinaries(project: project) }
    #expect(
      declared == [
        SymbollessBinary(name: "libvendor.so", reason: "stripped", declaredAt: at)
      ])
    let undone = try await store.write { tx in
      [
        try tx.undeclareSymbolless("libvendor.so", project: project),
        try tx.undeclareSymbolless("libvendor.so", project: project),
      ]
    }
    #expect(undone == [true, false])
    try await store.write { tx in
      _ = try tx.declareSymbolless("libvendor.so", project: project, reason: "stripped", at: at)
      try tx.deleteProject(project)
    }
    #expect(try await store.storedValues(["name"], "SELECT name FROM symbolless_binaries").isEmpty)
  }
}

@Test func aReleaseIsLiveAtItsThirdInstallAndKeepsNoMore() async throws {
  try await withStore { store, _ in
    let madeItLive = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      return try [1, 2, 1, 3, 4].map { try tx.addInstall($0, to: release, at: now) }
    }
    // the fourth is not kept: a row more would only grow with users
    #expect(madeItLive == [false, false, false, true, false])
    #expect(try await store.storedRows("release_installs", ["install"]).count == liveInstalls)
  }
}

/// A session adds 1 to what was sampled and its weight to the estimate; a crashed one the same, the weight its session's.
@Test func sessionsAreCountedByTheMinuteSampledAndByWeight() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      // one install sampled at 1, one at a quarter
      try tx.countUnit(service: service, release: release, at: now, weight: Estimated(weight: 1))
      try tx.countUnit(service: service, release: release, at: now, weight: Estimated(weight: 4))
      let report = WaitingReport(
        id: ReportID(rawValue: 1), projectID: project, serviceID: service, releaseID: release,
        instance: "i", receivedAt: now, kind: .androidExit, body: .file(key: "r"), timedAt: nil,
        counts: true,
        launch: launch,
        attempts: 0, unendedReadings: 0)
      try tx.countCrashedSession(report.sender, weight: Estimated(weight: 4))
    }
    let rows = try await store.storedValues(
      ["minute", "units_sampled", "units_estimated", "crashed_sampled", "crashed_estimated"],
      """
      SELECT minute, units_sampled, units_estimated, crashed_sampled, crashed_estimated
      FROM exposure_minutes
      """)
    #expect(rows == [["INTEGER 29948999", "INTEGER 2", "REAL 5.0", "INTEGER 1", "REAL 4.0"]])
  }
}

@Test func aReportIsStoredOnceByItsDedupeKeyAndWaits() async throws {
  try await withStore { store, _ in
    let stored = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      return try ["k1", "k1", "k2"].map {
        try tx.insertReport(
          service: service, release: release, instance: "i1", at: now, kind: .androidExit,
          dedupeKey: $0, loggedAt: nil, blobKey: "reports/\($0)", counts: true,
          launch: tx.insertLaunch(of: release))
      }
    }
    // the refused insert spent an id of the AUTOINCREMENT sequence
    #expect(stored == [ReportID(rawValue: 1), nil, ReportID(rawValue: 3)])
    let waiting = try await store.read { tx in try tx.waitingReports() }
    #expect(waiting == 2)
    let rows = try await store.storedValues(
      ["kind", "symbolication"], "SELECT kind, symbolication FROM reports WHERE id = 1")
    #expect(rows == [["TEXT androidExit", #"TEXT {"waiting":{}}"#]])
  }
}

/// A line and an operation keep what ingest gave them, each in its own column: the trace that joins them, the
/// attributes as JSON, the weight ingest set, whether the install was sampled. `ReadTx.trace` and the
/// operations' windows read these.
@Test func aLineAndAnOperationAreStoredAsIngestGaveThem() async throws {
  try await withStore { store, _ in
    let span = SpanRef(
      traceID: String(repeating: "a", count: 32), spanID: String(repeating: "b", count: 16))
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      _ = try tx.insertLine(
        Line(
          at: now, severity: .warn, message: "card declined",
          attributes: [Attribute(key: "screen", value: "pay")], span: span),
        weight: Estimated(weight: 4), contextOf: nil, service: service, release: release,
        instance: "i", counts: true, receivedAt: now)
      _ = try tx.insertOperation(
        StoredOperationInput(
          name: "checkout", span: span, parentSpanID: nil, startedAt: now,
          durationMicroseconds: 900_000,
          outcome: .ok, reason: nil, attributes: [Attribute(key: "items", value: "2")], count: 1,
          weight: Estimated(weight: 1), sampled: false, origin: service, isRoot: true,
          counts: true, isProblem: true),
        service: service, release: release, instance: "i", receivedAt: now)
    }
    let line = try await store.storedValues(
      ["attributes", "trace_id", "span_id", "weight"],
      "SELECT attributes, trace_id, span_id, weight FROM lines")
    #expect(
      line == [
        [
          #"TEXT [{"key":"screen","value":"pay"}]"#, "TEXT \(span.traceID)", "TEXT \(span.spanID)",
          "REAL 4.0",
        ]
      ])
    let operation = try await store.storedValues(
      ["attributes", "weight", "sampled", "duration_us", "outcome"],
      "SELECT attributes, weight, sampled, duration_us, outcome FROM operations")
    #expect(
      operation == [
        [
          #"TEXT [{"key":"items","value":"2"}]"#, "REAL 1.0", "INTEGER 0", "INTEGER 900000",
          "TEXT ok",
        ]
      ])
  }
}

/// A problem's context lines go with the row of their problem, whatever deletes it: a report or an operation
/// deleted by the sweep or with its project takes the lines sent as its context.
@Test func aContextLineGoesWithItsProblemsRow() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let report = try #require(
        try tx.insertReport(
          service: service, release: release, instance: "i", at: now, kind: .androidExit,
          dedupeKey: "k", loggedAt: nil, blobKey: "reports/k", counts: true,
          launch: tx.insertLaunch(of: release)))
      let operation = try #require(
        try tx.insertOperation(
          StoredOperationInput(
            name: "pay",
            span: SpanRef(
              traceID: String(repeating: "a", count: 32), spanID: String(repeating: "b", count: 16)),
            parentSpanID: nil, startedAt: now, durationMicroseconds: 1, outcome: .failed,
            reason: nil,
            attributes: [], count: 1, weight: Estimated(weight: 1), sampled: false, origin: service,
            isRoot: true, counts: true, isProblem: true),
          service: service, release: release, instance: "i", receivedAt: now))
      for (message, context) in [
        ("before the crash", StoredContext.report(report)),
        ("tapped pay", .operation(operation.id)),
        ("sent of itself", nil),
      ] as [(String, StoredContext?)] {
        _ = try tx.insertLine(
          Line(at: now, severity: .info, message: message), weight: Estimated(weight: 0),
          contextOf: context, service: service, release: release, instance: "i", counts: true,
          receivedAt: now)
      }
    }
    try await store.write { tx in
      try tx.db.execute(ofATest("DELETE FROM reports"))
      try tx.db.execute(ofATest("DELETE FROM operations"))
    }
    #expect(
      try await store.storedValues(["message"], "SELECT message FROM lines") == [
        ["TEXT sent of itself"]
      ])
  }
}

@Test func toolCallsAreCountedByDayToolAndToken() async throws {
  try await withStore { store, _ in
    let (token, other) = (TokenName(rawValue: "daily-agent"), TokenName(rawValue: "other-agent"))
    try await store.write { tx in
      try tx.countToolCall(tool: "logs", token: token, day: 9, bytes: 1)
      try tx.countToolCall(tool: "logs", token: token, day: 10, bytes: 20)
      try tx.countToolCall(tool: "logs", token: token, day: 10, bytes: 300)
      try tx.countToolCall(tool: "status", token: token, day: 10, bytes: 4_000)
      try tx.countToolCall(tool: "logs", token: other, day: 10, bytes: 50_000)
    }
    let counts = try await store.read { tx in try tx.toolCalls(fromDay: 10) }
    #expect(counts.map(\.tool) == ["logs", "logs", "status"])
    #expect(counts.map(\.token) == [token, other, token].map(\.rawValue))
    #expect(counts.map(\.calls) == [2, 1, 1])
    #expect(counts.map(\.bytes) == [320, 50_000, 4_000])
  }
}

@Test func deletingAProjectTakesItsRows() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      try tx.insertIngestKey("k", project: project, kind: .app, at: now)
      _ = try tx.insertBatch(project: project, service: service, batchID: "b", at: now)
      _ = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      try tx.deleteProject(project)
    }
    let left = try await store.storedValues(
      ["rows"],
      """
      SELECT (SELECT COUNT(*) FROM ingest_keys) + (SELECT COUNT(*) FROM batches)
      + (SELECT COUNT(*) FROM releases) AS rows
      """)
    #expect(left == [["INTEGER 0"]])
  }
}

@Test func theQueueIsReadInIdOrderThroughItsIndex() async throws {
  try await withStore { store, _ in
    #expect(try "'\(storedJSON(Symbolication.waiting))'" == waitingLiteral.text)
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      for key in ["k1", "k2"] {
        _ = try tx.insertReport(
          service: service, release: release, instance: "i1", at: now, kind: .androidExit,
          dedupeKey: key, loggedAt: nil, blobKey: "reports/\(key)", counts: true,
          launch: tx.insertLaunch(of: release))
      }
    }
    let first = try await store.read { tx in try tx.nextDueReport(now: now) }
    #expect(first?.body == .file(key: "reports/k1"))
    try await store.write { tx in
      _ = try tx.setSymbolication(.raw(.notAnExitRecord), of: ReportID(rawValue: 1))
    }
    let (second, read) = try await store.read { tx in
      (try tx.nextDueReport(now: now), try tx.report(ReportID(rawValue: 1)))
    }
    #expect(second?.body == .file(key: "reports/k2"))
    #expect(read?.symbolication == .raw(.notAnExitRecord))
  }
}

/// Of a report whose reading ended and could not be stored, the next reading's beginning says it is read no more: one
/// report at the most is said to be read, and only that one is counted.
@Test func oneReportAtTheMostIsBeingRead() async throws {
  try await withStore { store, _ in
    let ids = [ReportID(rawValue: 1), ReportID(rawValue: 2)]
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      for id in ids {
        _ = try tx.insertReport(
          service: service, release: release, instance: "i1", at: now, kind: .androidExit,
          dedupeKey: "k\(id.rawValue)", loggedAt: nil, blobKey: "reports/k\(id.rawValue)",
          counts: true, launch: tx.insertLaunch(of: release))
      }
    }
    for id in ids.reversed() {
      try await store.write { tx in try tx.beginReading(of: id) }
    }
    let isRead = try await store.read { tx in try tx.reportBeingRead() }
    #expect(isRead == ids[0])
    let counted = try await store.write { tx in try tx.countUnendedReading() }
    #expect(counted?.report == ids[0])
    #expect(counted?.times == 1)
    let countedAgain = try await store.write { tx in try tx.countUnendedReading() }
    #expect(countedAgain == nil)
  }
}

@Test func symbolFilesAreFoundByIdAndKind() async throws {
  try await withStore { store, _ in
    let elf = DebugID(kind: .elf, id: "ebd9")
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.setSymbolFile("symbols/1/old", answersFor: [elf], project: project, at: now)
      _ = try tx.setSymbolFile("symbols/1/ebd9", answersFor: [elf], project: project, at: now)
    }
    let found = try await store.read { tx in
      try tx.symbolFiles(
        project: project,
        ids: [elf, DebugID(kind: .machO, id: "ebd9"), DebugID(kind: .elf, id: "x")])
    }
    #expect(found == [StoredSymbolFile(debugID: elf, blobKey: "symbols/1/ebd9")])
  }
}

/// A file that answers for two ids goes once the last of them is another's, and not before.
@Test func aSymbolFileIsReplacedOnceNoIdNamesIt() async throws {
  try await withStore { store, _ in
    let (first, second) = (DebugID(kind: .machO, id: "0a"), DebugID(kind: .machO, id: "0b"))
    func set(_ key: String, _ ids: [DebugID]) async throws -> [String] {
      try await store.write { tx in
        try tx.setSymbolFile(key, answersFor: ids, project: project, at: now)
      }
    }
    _ = try await store.write { tx in try tx.insertProject(slug: "a") }
    #expect(try await set("universal", [first, second]) == [])
    #expect(try await set("of-first", [first]) == [])
    let isNamedStill = try await store.read { tx in try tx.namesSymbolFile("universal") }
    #expect(isNamedStill)
    #expect(try await set("of-both", [first, second]) == ["of-first", "universal"])
    let isNamedAtTheEnd = try await store.read { tx in try tx.namesSymbolFile("universal") }
    #expect(!isNamedAtTheEnd)
  }
}

/// The file as a frame of `binary` lacks it.
private func named(_ file: DebugID, binary: String? = "libshop.so") -> NamedDebugID {
  NamedDebugID(file, binary: binary)
}

private func files(_ ids: ClosedRange<Int>) -> [DebugID] {
  ids.map { DebugID(kind: .elf, id: "\(1_000 + $0)") }
}

@Test func aFileIsMissingTillItIsUploadedOrItsBinaryDeclared() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "android")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let (shop, vendor, mapping) = (
        DebugID(kind: .elf, id: "aa"), DebugID(kind: .elf, id: "bb"),
        DebugID(kind: .r8Mapping, id: "cc")
      )
      _ = try tx.addDebugIDs(
        [named(shop), named(vendor, binary: "libvendor.so"), named(mapping, binary: nil)],
        to: release)
      func missing() throws -> [String] {
        try tx.read.readReleases(of: service, project: project, keptFrom: now.day, limit: 9)
          .missing.map(\.id)
      }
      #expect(try missing() == ["aa", "bb", "cc"])
      _ = try tx.setSymbolFile("s", answersFor: [shop], project: project, at: now)
      #expect(try missing() == ["bb", "cc"])
      _ = try tx.declareSymbolless("libother.so", project: project, reason: "x", at: now)
      #expect(try missing() == ["bb", "cc"])
      _ = try tx.declareSymbolless("libvendor.so", project: project, reason: "x", at: now)
      #expect(try missing() == ["cc"])
    }
  }
}

/// The files are those of the newest release first, each once, and one more than was asked for says that there are more.
@Test func theFirstMissingFilesOfTheReleasesAreReadAndThatThereAreMore() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "android")
      let all = files(1...maxDebugIDsPerRelease)
      let full = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      _ = try tx.addDebugIDs(all.map { named($0) }, to: full)
      let other = try tx.ensureRelease(service: service, version: "2", build: "1", at: now)
      _ = try tx.addDebugIDs([named(all[9]), named(all[1], binary: nil)], to: other)
      // one that named nothing
      _ = try tx.ensureRelease(service: service, version: "3", build: "1", at: now)
      func read(limit: Int, from day: Int64 = now.day) throws -> ReadReleases {
        try tx.read.readReleases(of: service, project: project, keptFrom: day, limit: limit)
      }
      let ofOther = [named(all[1], binary: nil), named(all[9])]
      let oldest = [ReleaseName(version: "1", build: "1")]
      #expect(try read(limit: 1) == ReadReleases(missing: ofOther, full: oldest))
      #expect(
        try read(limit: 3)
          == ReadReleases(missing: ofOther + [named(all[0]), named(all[2])], full: oldest))
      #expect(try read(limit: 5_000).missing.count == maxDebugIDsPerRelease)
      #expect(
        try read(limit: 3, from: now.day + 1) == ReadReleases(missing: [], full: []),
        "no call named them since")
    }
  }
}

/// The hour's kept bodies of a release's unsymbolicated errors are its read reports with a body and no group: not
/// another release's, not one still waiting, not a kill, whose body went, nor the one it is asked for.
@Test func aReleasesKeptUnsymbolicatedBodiesAreItsReadReportsWithABodyAndNoGroup() async throws {
  try await withStore { store, _ in
    let read = Symbolication.done(Resolved(outcome: .crash, unreadTrace: nil, exceptions: []))
    let kept = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let other = try tx.ensureRelease(service: service, version: "2", build: "2", at: now)
      for (key, of) in [("k1", release), ("k2", release), ("k3", release), ("k4", other)] {
        _ = try tx.insertReport(
          service: service, release: of, instance: "i1", at: now, kind: .androidExit,
          dedupeKey: key,
          loggedAt: nil, blobKey: "reports/\(key)", counts: true,
          launch: tx.insertLaunch(of: release))
      }
      // k1 and k4 are read and keep their bodies; k2 is a kill, read and its body gone; k3 still waits
      for id: Int64 in [1, 2, 4] {
        _ = try tx.setSymbolication(read, of: ReportID(rawValue: id))
      }
      try tx.dropBodyAndContext(of: ReportID(rawValue: 2))
      return try [ReportID(rawValue: 1), ReportID(rawValue: 3)].map {
        try tx.read.keptUnsymbolicatedBodies(of: release, inHourOf: now, besides: $0, enough: 5)
      }
    }
    #expect(kept == [0, 1])
  }
}

/// Whether a report's body is kept goes by what its row holds, as the answer of `report` does: of a logged error that a timed
/// batch brought, each of its texts is some of it, and one that brought none beside its message has none. Once an app's is
/// dropped nothing of it is left.
@Test func whatARowHoldsOfALoggedErrorIsItsBody() async throws {
  try await withStore { store, _ in
    let attributes = [Attribute(key: "cart", value: "3 items")]
    let line = LineBefore(at: now, severity: .info, message: "opened", attributes: [])
    let read = TimedReportContent.read(
      Resolved(outcome: .loggedError, unreadTrace: nil, exceptions: []))
    let sent:
      [(
        content: TimedReportContent, requestID: String?, attributes: [Attribute],
        before: [LineBefore]
      )] = [
        (read, nil, [], []), (read, "r", [], []), (read, nil, attributes, []),
        (read, nil, [], [line]), (.waitingError("{}"), nil, [], []),
        (.waitingError("{}"), nil, attributes, [line]),
      ]
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let group = try #require(
        try tx.group(
          service: service, fingerprint: "f", title: "t", outcome: .loggedError, release: release,
          at: now))
      for (place, one) in sent.enumerated() {
        _ = try tx.insertTimedReport(
          TimedReportInput(
            kind: .loggedError, dedupeKey: "k\(place)", at: now, content: one.content,
            traceID: nil, spanID: nil, requestID: one.requestID, attributes: one.attributes,
            before: one.before, launch: nil, group: group, counts: true),
          service: service, release: release, instance: "i1", at: now)
        _ = try tx.setSymbolication(
          .done(Resolved(outcome: .loggedError, unreadTrace: nil, exceptions: [])),
          of: ReportID(rawValue: Int64(place + 1)))
      }
      try tx.dropBodyAndContext(of: ReportID(rawValue: 6))
    }
    let (areKept, texts) = try await store.read { tx in
      (
        try tx.groupReports(
          GroupID(rawValue: 1), window: Window(from: now, to: now, keptFrom: nil), skip: 0,
          limit: sent.count
        ).reversed().map(\.isBodyKept),
        try (1...sent.count).map { try tx.report(ReportID(rawValue: Int64($0)))?.texts }
      )
    }
    #expect(areKept == [false, true, true, true, true, false])
    let isHeld = texts.map { $0 != nil }
    #expect(isHeld == areKept)
  }
}

/// A diagnostic of the build before an update, which the new build's launch sends, has its frames in the old build's
/// binaries: those a launch of that build listed are the app's own, and the sending launch's where none of it did.
@Test func aReportOfAnotherReleaseIsReadByThatReleasesBinaries() async throws {
  try await withStore { store, _ in
    @Sendable func listing(_ binaries: [String]) -> ReportLaunch {
      ReportLaunch(osVersion: "1", deviceModel: "d", appBinaries: binaries, sampledAt: nil)
    }
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let sender = try tx.ensureRelease(service: service, version: "3", build: "3", at: now)
      let listed = try tx.ensureRelease(service: service, version: "2", build: "2", at: now)
      let unlisted = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      try tx.setAppBinaries(["Old"], of: listed)
      // what another launch of the sender's own release listed first does not stand for this one's
      try tx.setAppBinaries(["Other"], of: sender)
      let launch = try tx.insertLaunch(listing(["New"]), of: sender)
      for release in [sender, listed, unlisted] {
        _ = try tx.insertReport(
          service: service, release: release, instance: "i", at: now, kind: .metricKitDiagnostic,
          dedupeKey: "k\(release.rawValue)", loggedAt: nil, blobKey: "r", counts: true,
          launch: launch)
      }
    }
    var read: [[String]] = []
    while let due = try await store.read({ tx in try tx.nextDueReport(now: now) }) {
      read.append(due.launch.appBinaries)
      try await store.write { tx in _ = try tx.setSymbolication(.raw(.bodyMissing), of: due.id) }
    }
    #expect(read == [["New"], ["Old"], ["New"]])
  }
}

/// The sweep takes a launch with the reports it sent, and leaves one whose reports are kept.
@Test func aLaunchIsSweptWithItsReports() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      for arrival in [now, now.adding(1)] {
        let id = try tx.insertLaunch(launch, service: service, release: release, at: arrival).id
        _ = try tx.insertReport(
          service: service, release: release, instance: "i", at: arrival, kind: .androidExit,
          dedupeKey: "\(id.rawValue)", loggedAt: nil, blobKey: "r", counts: true, launch: id)
      }
      try tx.sweepAll(before: now.adding(1))
    }
    let left = try await store.storedValues(["id"], "SELECT id FROM batch_launches")
    #expect(left == [["INTEGER 2"]])
  }
}

@Test func aFailedReadIsSkippedUntilItIsDue() async throws {
  try await withStore { store, _ in
    let failed = FailedRead(
      file: .symbolFile(DebugID(kind: .elf, id: "ab")), earlierAttempts: 2, now: now)
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      for key in ["k1", "k2"] {
        _ = try tx.insertReport(
          service: service, release: release, instance: "i1", at: now, kind: .androidExit,
          dedupeKey: key, loggedAt: nil, blobKey: "reports/\(key)", counts: true,
          launch: tx.insertLaunch(of: release))
      }
      _ = try tx.setSymbolication(.failed(failed), of: ReportID(rawValue: 1))
    }
    let before = try await store.read { tx in try tx.nextDueReport(now: now) }
    #expect(before?.body == .file(key: "reports/k2"))
    try await store.write { tx in
      _ = try tx.setSymbolication(.raw(.notAnExitRecord), of: ReportID(rawValue: 2))
    }
    let noneYet = try await store.read { tx in try tx.nextDueReport(now: now) }
    #expect(noneYet == nil)
    let due = try await store.read { tx in try tx.nextDueReport(now: failed.nextTryAt) }
    #expect(due?.body == .file(key: "reports/k1"))
    #expect(due?.attempts == 3)
  }
}

/// What a read's body met: its query stopped by the interrupt (true), or run to its end (false).
final class QueryEnd: Sendable {
  let interrupted = Mutex<Bool?>(nil)
}

@Test func aReadPastItsTimeLimitIsInterrupted() async throws {
  try await withStore { store, _ in
    let end = QueryEnd()
    let thrown = await #expect(throws: StoreError.self) {
      try await store.read(within: .milliseconds(100)) { tx in
        do {
          // a billion rows: minutes on any machine, so only the interrupt ends it within the limit
          let count = try tx.count(
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000000000)
            SELECT COUNT(*) FROM n
            """)
          end.interrupted.withLock { $0 = false }
          return count
        } catch {
          end.interrupted.withLock { $0 = true }
          throw error
        }
      }
    }
    // the query interrupted at the limit; or, on a loaded machine, the limit passed before a reader took the body, which
    // then never ran: never a query run to its end, past the limit
    let interrupted = end.interrupted.withLock { $0 }
    switch thrown {
    case .timedOut(.milliseconds(100)): #expect(interrupted == true)
    case .noReader(waited: .milliseconds(100)): #expect(interrupted == nil)
    default:
      Issue.record(
        "\(String(describing: thrown)): neither the interrupt nor a reader not free in time")
    }
    let count = try await store.read(within: .seconds(3_600)) { tx in try tx.count("SELECT 7") }
    #expect(count == 7)
  }
}

@Test func aReadNoReaderIsFreeForSaysSoAndNotThatItsQuestionWasLong() async throws {
  try await withStore { store, _ in
    let running = AsyncStream<Void>.makeStream()
    let answer = DispatchSemaphore(value: 0)
    try await withThrowingTaskGroup { group in
      for _ in 0..<4 {
        group.addTask {
          try await store.read { _ in
            running.continuation.yield()
            answer.wait()
          }
        }
      }
      var held = 0
      for await _ in running.stream {
        held += 1
        if held == 4 { break }
      }
      await #expect(throws: StoreError.noReader(waited: .milliseconds(50))) {
        try await store.read(within: .milliseconds(50)) { tx in try tx.count("SELECT 7") }
      }
      for _ in 0..<4 { answer.signal() }
      try await group.waitForAll()
    }
  }
}

@Test func aColumnHoldingNoValueOfItsTypeIsRefused() async throws {
  try await withStore { store, _ in
    _ = await #expect(throws: StoreError.unknownValue(column: "scope", type: "TokenScope")) {
      _ = try await store.write { tx in
        try tx.db.execute(
          ofATest(
            "INSERT INTO api_tokens (name, hash, scope, created_at) VALUES ('a', x'00', 'everything', 1)"
          ))
        return try tx.read.apiTokens()
      }
    }
  }
}

@Test func aMakingBesideAFolderInItsLogsPlaceLeavesNoFile() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    // a directory where SQLite keeps its log
    try FileManager.default.createDirectory(
      atPath: path + "-wal", withIntermediateDirectories: false)
    let failed = await #expect(throws: SQLiteError.self) { try await Store.make(at: path) }
    guard case .cannotOpen(path, _, let failure)? = failed else {
      Issue.record(
        "the making is to fail as SQLite cannot open \(path), and gave \(String(describing: failed))"
      )
      return
    }
    // SQLITE_CANTOPEN: the log is no file, which the open sees before it makes one
    #expect(failure.code == 14, "\(failure)")
    #expect(!FileManager.default.fileExists(atPath: path))
  }
}

/// A making that is refused before it made a file has made nothing beside it either: what lies there is somebody else's.
@Test func aMakingThatMadeNoFileDeletesNothing() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    // a pipe where SQLite keeps its log
    try #require(unsafe mkfifo(path + "-wal", 0o600) == 0)
    await #expect(throws: SQLiteError.self) { try await Store.make(at: path) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["vigil.db-wal"])
  }
}

#if os(Linux)
  /// The memory that SQLite shares beside the log takes 32 KiB, which a file of this process may not have, as on a full disk:
  /// the first write fails, and the close leaves the log, here one of no bytes.
  @Test func aFirstWriteThatFailsLeavesNoLog() async throws {
    try await withFolder { folder in
      let path = folder.appending(path: "vigil.db").path
      await #expect(processExitsWith: .success) { [path = path as String] in
        signal(SIGXFSZ, SIG_IGN)
        var limit = rlimit(rlim_cur: 28_000, rlim_max: 28_000)
        try #require(unsafe setrlimit(__rlimit_resource_t(RLIMIT_FSIZE.rawValue), &limit) == 0)
        await #expect(throws: SQLiteError.self) { try await Store.make(at: path) }
      }
      let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      for file in ["vigil.db", "vigil.db-wal"] {
        #expect(!left.contains(file), "\(left)")
      }
      try await Store.make(at: path)
      try await withStore(at: path) { _ in }
    }
  }
#endif

/// A folder at the path is what cannot be deleted. A log deleted before its file could leave one that opens as if whole.
@Test func theLogOfADatabaseHalfMadeStaysWhereItsFileDoes() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    let files = FileManager.default
    try files.createDirectory(atPath: path, withIntermediateDirectories: false)
    try Data("the log".utf8).write(to: URL(filePath: path + "-wal"))
    Store.deleteHalfMade(at: path)
    #expect(files.fileExists(atPath: path + "-wal"))
    try files.removeItem(atPath: path)
    try Data("the file".utf8).write(to: URL(filePath: path))
    Store.deleteHalfMade(at: path)
    #expect(!files.fileExists(atPath: path + "-wal"))
  }
}

/// What a database leaves at its path beside its log.
enum LeftOfADatabase: CaseIterable {
  case nothing, anEmptiedFile, aLinkToAMissingFile
}

/// The log of the database whose file is at `file`, or was, as SQLite names it: by its folder's own path, which leads through no
/// link, as macOS's temporary folder does.
func pathOfTheLog(of file: String) throws -> String {
  let url = URL(filePath: file)
  guard let folder = unsafe realpath(url.deletingLastPathComponent().path, nil) else {
    throw Planted()
  }
  defer { unsafe free(folder) }
  return unsafe String(cString: folder) + "/" + url.lastPathComponent + "-wal"
}

/// The last writes of a database whose file was lost are in its log alone.
@Test(arguments: LeftOfADatabase.allCases)
func aLogWithoutItsDatabaseIsRefusedAndKept(_ left: LeftOfADatabase) async throws {
  try await withStore { store, path in
    _ = try await store.write { tx in try tx.insertProject(slug: "a") }
    let writes = try Data(contentsOf: URL(filePath: path + "-wal"))
    #expect(!writes.isEmpty)
    let folder = URL(filePath: path).deletingLastPathComponent()
    let lost = folder.appending(path: "lost.db").path
    let file = left == .aLinkToAMissingFile ? folder.appending(path: "target.db").path : lost
    switch left {
    case .nothing: break
    case .anEmptiedFile: try Data().write(to: URL(filePath: lost))
    case .aLinkToAMissingFile:
      try FileManager.default.createSymbolicLink(atPath: lost, withDestinationPath: file)
    }
    try writes.write(to: URL(filePath: file + "-wal"))
    func names() throws -> [String] {
      try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }
    let before = try names()

    let log = try pathOfTheLog(of: file)
    for _ in 1...2 {
      await #expect(throws: StoreError.logWithoutDatabase(path: lost, log: log)) {
        try await Store.make(at: lost)
      }
      await #expect(throws: StoreError.logWithoutDatabase(path: lost, log: log)) {
        _ = try await Store(path: lost)
      }
    }
    #expect(try names() == before)
    #expect(try Data(contentsOf: URL(filePath: file + "-wal")) == writes)
    if left == .anEmptiedFile {
      #expect(try Data(contentsOf: URL(filePath: lost)).isEmpty)
    }
  }
}

@Test func makingADatabaseWhereOneIsTouchesNothing() async throws {
  try await withStore { store, path in
    _ = try await store.write { tx in try tx.insertProject(slug: "a") }
    await #expect(throws: StoreError.fileExists(path: path)) { try await Store.make(at: path) }
    let projects = try await withStore(at: path) { reopened in
      try await reopened.read { tx in try tx.projects() }
    }
    #expect(projects.map(\.slug) == ["a"])
  }
}

@Test func openingWhereNoDatabaseIsMakesNone() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    await #expect(throws: StoreError.noFile(path: path)) { _ = try await Store(path: path) }
    #expect(!FileManager.default.fileExists(atPath: path))
  }
}

@Test func anEmptyFileIsNoDatabaseAndIsLeftAsItIs() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try Data().write(to: URL(filePath: path))
    await #expect(throws: StoreError.emptyFile(path: path)) { _ = try await Store(path: path) }
    #expect(try Data(contentsOf: URL(filePath: path)).isEmpty)
  }
}

@Test func aDatabaseOfAnotherSchemaIsRefused() async throws {
  try await withStore { store, path in
    _ = try await store.write { tx in try tx.db.execute(ofATest("PRAGMA user_version = 2")) }
    await #expect(throws: StoreError.otherSchema(path: path, version: 2)) {
      _ = try await Store(path: path)
    }
  }
}

/// What to do where a test that compares the JSON of a column with a literal fails.
let storedFormChanged: Comment =
  """
  the JSON on the left is what a column holds now, that on the right what it held. While no server runs, no database \
  holds the old form: write the new one in the literal, and in the commit's message the line `former JSON is not read`. Once one runs, a value in the old form is refused or, where it may \
  be left out, read as nil without a word: raise schemaVersion (server/Sources/Store/Schema.swift) and write a \
  migration, or keep the label
  """

/// An error with a frame that lacks its symbol file is counted with its report's id, as one whose file could not be read; one in a
/// group is not, nor a debug build's, one that waits to be read, or one in no group as the day had made its groups.
@Test func theErrorsInNoGroupThatLackASymbolFileAreCountedWithTheirNewest() async throws {
  try await withStore { store, _ in
    let library = DebugID(kind: .elf, id: "aa")
    @Sendable func done(_ naming: Naming, message: String? = nil) -> Symbolication {
      .done(
        Resolved(
          outcome: .crash, unreadTrace: nil,
          exceptions: [
            Thrown(
              type: "SIGSEGV", message: message,
              frames: [
                .native(
                  NativeFrame(
                    binary: "libshop.so", offset: 7, function: nil, file: nil, line: nil,
                    naming: naming))
              ])
          ]))
    }
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "android")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let group = try #require(
        try tx.group(
          service: service, fingerprint: "f", title: "t", outcome: .crash, release: release, at: now
        ))
      func report(
        _ key: String, _ symbolication: Symbolication?, at time: Timestamp = now,
        counts: Bool = true, isGrouped: Bool = false
      ) throws -> ReportID {
        let id = try #require(
          try tx.insertReport(
            service: service, release: release, instance: "i", at: time, kind: .androidExit,
            dedupeKey: key, loggedAt: nil, blobKey: "reports/\(key)", counts: counts,
            launch: tx.insertLaunch(of: release)))
        if let symbolication { _ = try tx.setSymbolication(symbolication, of: id) }
        if isGrouped { try tx.setGroup(group, of: id) }
        return id
      }
      let quoted = #"a value that says "noSymbolFile":{"#
      _ = try report("before", done(.noSymbolFile(library)), at: now.adding(-1))
      _ = try report("missing", done(.noSymbolFile(library)))
      let unreadable = try report("unreadable", done(.unreadable(library, why: .malformed)))
      _ = try report("grouped", done(.noSymbolFile(library)), isGrouped: true)
      _ = try report("a debug build's", done(.noSymbolFile(library)), counts: false)
      _ = try report("waiting", nil)
      _ = try report("no room for a group", done(.asSent, message: quoted))
      #expect(
        try tx.read.errorsLackingAFile(of: service, since: now)
          == ErrorsLackingAFile(count: 2, newest: unreadable))
      #expect(try tx.read.errorsLackingAFile(of: service, since: now.adding(1)) == nil)
    }
  }
}

/// Each bound is reached once in a day, by rows or by bytes, and one that was reached stays so though bytes are given back.
@Test func aBoundOfAProjectsDayIsReachedOnce() async throws {
  func reached(_ uses: [(rows: Int, bytes: Int)]) -> [[DayRoom]] {
    var day = ProjectDay(day: now.day)
    return uses.map { rows, bytes in
      var use = DayUse.none
      use.add(rows: rows, bytes: bytes, isSampled: false)
      return day.add(use, at: now)
    }
  }
  let (rows, bytes) = (rowsPerProjectDay, bytesPerProjectDay)
  let share = Int(holding: Double(rows) * shareForEverything)
  #expect(
    reached([(share - 1, 0), (1, 0), (1, 0), (rows - share - 1, 0), (1, 0)]) == [
      [], [.problemsAlone], [], [.countsAlone], [],
    ])
  #expect(
    reached([(1, bytes), (1, -bytes), (1, bytes)]) == [[.problemsAlone, .countsAlone], [], []])
}

/// A service's newest release is the one first named last, whoever named it; an older one that a call names again is not.
@Test func aServicesNewestReleaseIsTheOneFirstNamedLast() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let ios = try tx.ensureService(project: project, name: "ios").id
      let api = try tx.ensureService(project: project, name: "api").id
      #expect(try tx.read.newestRelease(of: ios) == nil)
      _ = try tx.ensureRelease(service: ios, version: "1", build: "11", at: now)
      _ = try tx.register(service: ios, version: "2", build: "12", commits: [], at: now)
      _ = try tx.ensureRelease(service: api, version: "9", build: "", at: now)
      _ = try tx.ensureRelease(service: ios, version: "1", build: "11", at: now.adding(1))
      #expect(try tx.read.newestRelease(of: ios) == ReleaseName(version: "2", build: "12"))
      #expect(try tx.read.newestRelease(of: api) == ReleaseName(version: "9", build: ""))
    }
  }
}

@Test func aServicesGroupsAreThoseWithMostEventsPageByPage() async throws {
  try await withStore { store, _ in
    let window = Window(from: now, to: now, keptFrom: nil)
    let ios = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let ios = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: ios.id, version: "1", build: "1", at: now)
      let day = ArrivalDay(service: ios.id, sender: .app, at: now)
      for (title, events) in [("one", 1), ("three", 3), ("two", 2)] {
        let group = try #require(
          try tx.group(fingerprint: title, title: title, outcome: .crash, release: release, on: day)
        )
        _ = try tx.countEvents(events, in: group, release: release, at: now, on: day)
        // an hour before the window
        _ = try tx.countEvents(
          9, in: group, release: release, at: now.adding(-3_600_000_000), on: day)
      }
      return ios
    }
    let pages = try await store.read { tx in
      try [0, 2].map {
        try tx.groups(of: ios, window: window, releases: 1, skip: $0, limit: 2)
      }
    }
    let (titles, events) = (pages.map { $0.rows.map(\.title) }, pages.map { $0.rows.map(\.events) })
    #expect(titles == [["three", "two"], ["one"]])
    #expect(events == [[3, 2], [1]])
    #expect(pages.map(\.count) == [3, 3])
  }
}

/// What is added to a row that holds the most a stored count says leaves it there, whichever count it is.
@Test func aStoredCountStaysAtTheMostARowHolds() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "shop-api")
      let release = try tx.ensureRelease(service: service, version: "1", build: "", at: now)
      let group = try #require(
        try tx.group(
          service: service, fingerprint: "one", title: "one", outcome: .loggedError,
          release: release,
          at: now))
      for (count, isHeld) in [(maxStoredCount - 1, false), (1, true), (maxStoredCount, true)] {
        let events = try tx.countErrors(
          count, in: group, release: release, instance: "i", launch: launch, at: now)
        #expect((events == maxStoredCount) == isHeld, "\(count) more made \(events)")
        try tx.countProblems(
          count, of: "pay", origin: service, service: service, release: release, at: now)
      }
      try tx.countOperation(
        CountedOperation(
          name: "pay", durationMicroseconds: 1, failed: true, overBudget: false,
          weight: Estimated(weight: 1), origin: service), service: service, release: release,
        at: now)
    }
    let counts = try await store.read { tx in
      try tx.db.rows(
        ofATest(
          """
          SELECT count AS most FROM error_minutes UNION ALL SELECT events FROM group_releases
          UNION ALL SELECT count FROM group_shares UNION ALL SELECT problems FROM operation_minutes
          """
        )
      ).map { try $0["most"] as Int }
    }
    #expect(counts == Array(repeating: maxStoredCount, count: 5))
  }
}
