import Domain
import Foundation
import OneSQLite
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

/// Runs `body` with the database at `path`, closed when `body` returns or throws.
func withStore<T>(at path: String, _ body: (Store) async throws -> T) async throws -> T {
  let store = try await Store(path: path)
  do {
    let result = try await body(store)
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
  "finding_log.author": "the token name of who wrote the entry",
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
  "reports.trace_id": "32 hex digits ingest checked",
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

/// The next deploy ends a server's window, so the one before is looked at then, and not within the hour; an app's
/// release is still on its users' devices, and watches on.
@Test func aServersNextDeployHasTheOneBeforeLookedAtAtOnce() async throws {
  for (name, kind) in [("api", ServiceKind.server), ("ios", .app)] {
    try await withStore { store, _ in
      let later = now.adding(60_000_000)
      let (due, watching) = try await store.write { tx in
        _ = try tx.insertProject(slug: "a")
        let service = try tx.ensureService(project: project, name: name).id
        for (version, at) in [("1", now), ("2", later)] {
          _ = try tx.insertDeploy(
            of: try tx.ensureRelease(service: service, version: version, build: "", at: now),
            at: at,
            range: .unknown(reason: .notRegistered),
            verification: .made(firstLookAt: at.adding(3_600_000_000)))
        }
        return (
          try tx.read.dueDeploys(now: later, limit: 10).map { try tx.read.dueDeploy($0) },
          try tx.read.watchingDeploys()
        )
      }
      let first = WatchedDeploy(at: now, kind: kind, isBaseline: true, replacedAt: later)
      #expect(due.map(\.watched) == (kind == .server ? [first] : []), "\(name)")
      #expect(
        watching == [
          first, WatchedDeploy(at: later, kind: kind, isBaseline: false, replacedAt: nil),
        ],
        "\(name)")
    }
  }
}

@Test func aDeployFollowsItsServicesLatestAndStoresItsJSON() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let first = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let second = try tx.ensureRelease(service: service, version: "2", build: "2", at: now)
      _ = try tx.insertDeploy(
        of: first, at: now, range: .unknown(reason: .baseline),
        verification: .made(firstLookAt: now))
      _ = try tx.insertDeploy(
        of: second, at: now, range: .known(commits: [CommitSHA(rawValue: "4c17")]),
        verification: .made(firstLookAt: now))
    }
    let rows = try await store.storedValues(
      ["id", "release_id", "at", "previous_id", "range", "verification"],
      "SELECT id, release_id, at, previous_id, range, verification FROM deploys ORDER BY id")
    #expect(
      rows == [
        [
          "INTEGER 1", "INTEGER 1", "INTEGER 1796939940123456", "NULL",
          #"TEXT {"unknown":{"reason":"baseline"}}"#,
          #"TEXT {"watching":{"newErrorsLeftOut":{"crashesAndHangs":0,"loggedErrors":0},"nextLookAt":1796939940123456,"waitsFor":[]}}"#,
        ],
        [
          "INTEGER 2", "INTEGER 2", "INTEGER 1796939940123456", "INTEGER 1",
          #"TEXT {"known":{"commits":["4c17"]}}"#,
          #"TEXT {"watching":{"newErrorsLeftOut":{"crashesAndHangs":0,"loggedErrors":0},"nextLookAt":1796939940123456,"waitsFor":[]}}"#,
        ],
      ], storedFormChanged)
  }
}

/// A session adds 1 to what was sampled and its weight to the estimate; a crashed one the same, the weight its session's.
@Test func sessionsAreCountedByTheMinuteSampledAndByWeight() async throws {
  try await withStore { store, _ in
    let exposure = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      // one install sampled at 1, one at a quarter
      try tx.countUnit(service: service, release: release, at: now, weight: Estimated(weight: 1))
      try tx.countUnit(service: service, release: release, at: now, weight: Estimated(weight: 4))
      let report = WaitingReport(
        id: ReportID(rawValue: 1), projectID: project, serviceID: service, releaseID: release,
        instance: "i", receivedAt: now, kind: .androidExit, blobKey: "r", counts: true,
        launch: launch,
        attempts: 0, unendedReadings: 0)
      try tx.countCrashedSession(report.sender, weight: Estimated(weight: 4))
      let minute = now.minute
      return try tx.read.exposures(
        service: service, release: release, before: minute...minute, after: minute...minute
      ).after
    }
    let rows = try await store.storedValues(
      ["minute", "units_sampled", "units_estimated", "crashed_sampled", "crashed_estimated"],
      """
      SELECT minute, units_sampled, units_estimated, crashed_sampled, crashed_estimated
      FROM exposure_minutes
      """)
    #expect(rows == [["INTEGER 29948999", "INTEGER 2", "REAL 5.0", "INTEGER 1", "REAL 4.0"]])
    #expect(
      exposure.units == Counted(sampled: Sampled(records: 2), estimated: Estimated(weight: 5)))
    #expect(
      exposure.crashed == Counted(sampled: Sampled(records: 1), estimated: Estimated(weight: 4)))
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
      try tx.db.execute("DELETE FROM reports")
      try tx.db.execute("DELETE FROM operations")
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
      try tx.countToolCall(tool: "projects", token: token, day: 10, bytes: 4_000)
      try tx.countToolCall(tool: "logs", token: other, day: 10, bytes: 50_000)
    }
    let counts = try await store.read { tx in try tx.toolCalls(fromDay: 10) }
    #expect(counts.map(\.tool) == ["logs", "logs", "projects"])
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
    #expect(first?.blobKey == "reports/k1")
    try await store.write { tx in
      _ = try tx.setSymbolication(.raw(.notAnExitRecord), of: ReportID(rawValue: 1))
    }
    let (second, read) = try await store.read { tx in
      (try tx.nextDueReport(now: now), try tx.report(ReportID(rawValue: 1)))
    }
    #expect(second?.blobKey == "reports/k2")
    #expect(read?.symbolication == .raw(.notAnExitRecord))
    let plan = try await store.storedValues(
      ["detail"], "EXPLAIN QUERY PLAN \(sql: waitingReport)")
    let isSought = plan.flatMap { $0 }.contains { $0.contains("reports_waiting") }
    #expect(isSought, "\(plan)")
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
    for sql in [reportBeingReadQuery, noReportBeingRead, unendedReadingCounted] {
      let plan = try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: sql)")
      let isSought = plan.flatMap { $0 }.contains { $0.contains("reports_being_read") }
      #expect(isSought, "\(plan)")
    }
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
    let plan = try await store.storedValues(
      ["detail"], "EXPLAIN QUERY PLAN \(sql: symbolFileNamedQuery("universal"))")
    let usesTheIndex = plan.joined().contains { $0.contains("symbol_files_by_blob_key") }
    #expect(usesTheIndex, "\(plan)")
  }
}

@Test func aGroupsInstallsAreExactUpToTheirCapAnHour() async throws {
  try await withStore { store, _ in
    @Sendable func report(_ index: Int, _ release: ReleaseID) -> WaitingReport {
      WaitingReport(
        id: ReportID(rawValue: Int64(index + 1)), projectID: project, serviceID: service,
        releaseID: release, instance: "i\(index)", receivedAt: now, kind: .androidExit,
        blobKey: "r\(index)", counts: true, launch: launch, attempts: 0, unendedReadings: 0)
    }
    let counted = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let group = try #require(
        try tx.group(
          service: service, fingerprint: "f", title: "t", outcome: .crash, release: release, at: now
        ))
      #expect(
        try #require(
          try tx.group(
            service: service, fingerprint: "f", title: "t", outcome: .crash, release: release,
            at: now
          ))
          == group)
      return try (0...installsPerHour).map { try tx.countError(report($0, release), in: group) }
    }
    #expect(counted == Array(1...installsPerHour + 1))
    let installs = try await store.read { tx in
      try tx.groupInstalls(GroupID(rawValue: 1), hours: 0...Int64.max)
    }
    #expect(installs == GroupInstalls(installs: installsPerHour, isAtLeast: true))
    // a release's cap is its own: the next one's install is kept in an hour whose cap the first reached
    let ofNext = try await store.write { tx in
      let next = try tx.ensureRelease(service: service, version: "2", build: "2", at: now)
      _ = try tx.countError(report(0, next), in: GroupID(rawValue: 1))
      return try tx.read.groupInstalls(
        GroupID(rawValue: 1), hours: now.hour...now.hour, release: next)
    }
    #expect(ofNext == GroupInstalls(installs: 1, isAtLeast: false))
    let shares = try await store.storedValues(
      ["dimension", "value", "count"],
      "SELECT dimension, value, count FROM group_shares ORDER BY dimension")
    #expect(
      shares == [
        ["TEXT device_model", "TEXT Pixel 8", "INTEGER \(installsPerHour + 2)"],
        ["TEXT os_version", "TEXT 14", "INTEGER \(installsPerHour + 2)"],
      ])
  }
}

@Test func unsymbolicatedErrorsAreCountedByReleaseAndMinuteWithTheFilesTheyLacked() async throws {
  try await withStore { store, _ in
    let library = DebugID(kind: .elf, id: "ab")
    let mapping = DebugID(kind: .r8Mapping, id: "m1")
    let minute: Int64 = 60_000_000
    let counted = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      func report(_ id: Int64, minutesLater: Int64) -> WaitingReport {
        WaitingReport(
          id: ReportID(rawValue: id), projectID: project, serviceID: service, releaseID: release,
          instance: "i1",
          receivedAt: now.adding(minutesLater * minute), kind: .androidExit, blobKey: "r\(id)",
          counts: true, launch: launch, attempts: 0, unendedReadings: 0)
      }
      return [
        try tx.countUnsymbolicated(
          1, of: release, at: report(1, minutesLater: 0).receivedAt, missing: [named(library)],
          enough: 9),
        try tx.countUnsymbolicated(
          1, of: release, at: report(2, minutesLater: 0).receivedAt, missing: [named(library)],
          enough: 9),
        try tx.countUnsymbolicated(
          1, of: release, at: report(3, minutesLater: 5).receivedAt,
          missing: [named(library), named(mapping)], enough: 9),
      ]
    }
    #expect(counted == [1, 2, 3])
    let release = ReleaseID(rawValue: 1)
    let whole = try await store.read { tx in
      try tx.unsymbolicated(release: release, minutes: now.minute...now.minute + 5)
    }
    #expect(whole == Unsymbolicated(errors: 3, missing: [library, mapping]))
    let first = try await store.read { tx in
      try tx.unsymbolicated(release: release, minutes: now.minute - 9...now.minute + 4)
    }
    #expect(first == Unsymbolicated(errors: 2, missing: [library]))
    let none = try await store.read { tx in
      try tx.unsymbolicated(release: ReleaseID(rawValue: 2), minutes: 0...Int64.max)
    }
    #expect(none == .none)
    // swept with the other counts of its minutes
    try await store.write { tx in
      try tx.sweepAll(eventsBefore: now, aggregatesBefore: now.adding(minute))
    }
    let left = try await store.read { tx in
      try tx.unsymbolicated(release: release, minutes: 0...Int64.max)
    }
    #expect(left == Unsymbolicated(errors: 1, missing: [library, mapping]))
  }
}

/// An app's key is enough to send errors that lack any number of files, and each look stores what it compared.
@Test func aLookNamesTheFirstFilesItsErrorsLackedAndCountsTheRest() async throws {
  try await withStore { store, _ in
    // of each kind, as they are sorted by it before their ids
    let files = [SymbolFileKind.elf, .r8Mapping].flatMap { kind in
      (0..<maxMissingListed).map { DebugID(kind: kind, id: "\(100 + $0)") }
    }
    let lacked = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      for (index, file) in files.reversed().enumerated() {
        // the first of all is lacked by two errors, and is one file
        try tx.db.execute(
          """
          INSERT INTO unsymbolicated_minutes (release_id, minute, missing, count)
          VALUES (\(release.rawValue), \(index), \(try storedJSON(Listed([file, files[0]].sorted().map { named($0) }, of: 2))), 3)
          """)
      }
      return try tx.read.unsymbolicated(release: release, minutes: 0...Int64(files.count))
    }
    #expect(lacked.errors == 3 * files.count)
    #expect(
      lacked.missing
        == LackedFiles(
          Array(files.prefix(maxMissingListed)), of: files.count, isAtLeast: false))
  }
}

/// A project with a release of its service `ios` for each of `releases`, and the count of an error that lacked files.
private func withUnsymbolicatedErrors(
  releases: Int64,
  _ body:
    @Sendable (WriteTx, _ count: (_ missing: [DebugID], _ release: Int64) throws -> Void) throws ->
    Void
) async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      for version in 1...releases {
        _ = try tx.ensureRelease(service: service, version: "\(version)", build: "1", at: now)
      }
      try body(tx) { missing, release in
        _ = try tx.countUnsymbolicated(
          1, of: ReleaseID(rawValue: release), at: now, missing: missing.sorted().map { named($0) },
          enough: 9)
      }
    }
  }
}

/// The file as a frame of `binary` lacks it.
private func named(_ file: DebugID, binary: String? = "libshop.so") -> NamedDebugID {
  NamedDebugID(file, binary: binary)
}

private func files(_ ids: ClosedRange<Int>) -> [DebugID] {
  ids.map { DebugID(kind: .elf, id: "\(1_000 + $0)") }
}

/// An app's key is enough to send errors that lack a made-up file each: a project's day names so many lists of files, and
/// counts what lacked another in one row a minute of its release, which says that it names none.
@Test func aDayNamesSoManyListsOfTheFilesThatErrorsLacked() async throws {
  try await withUnsymbolicatedErrors(releases: 3) { tx, count in
    let (one, two) = (ReleaseID(rawValue: 1), ReleaseID(rawValue: 2))
    func rows(_ release: ReleaseID) throws -> [Int] {
      try tx.db.rows(
        "SELECT count FROM unsymbolicated_minutes WHERE release_id = \(release.rawValue) ORDER BY count"
      ).map { try $0["count"] }
    }
    func lacked(_ release: ReleaseID, in minute: Int64) throws -> Unsymbolicated {
      try tx.read.unsymbolicated(release: release, minutes: minute...minute)
    }
    try count([], 1)
    for made in 1..<maxMissingListsPerDay {
      try count([DebugID(kind: .elf, id: "\(made)")], 1)
    }
    let library = DebugID(kind: .elf, id: "ebd996")
    try count([library], 2)
    #expect(try rows(one).count == maxMissingListsPerDay, "one that lacked no file takes no room")
    // the day has named its lists: one that it named is counted on, in whichever release
    try count([library], 2)
    #expect(try rows(two) == [2])
    #expect(try lacked(two, in: now.minute) == Unsymbolicated(errors: 2, missing: [library]))
    for made in 1...3 {
      try count([DebugID(kind: .elf, id: "past\(made)")], 2)
    }
    #expect(try rows(two) == [2, 3])
    #expect(
      try lacked(two, in: now.minute)
        == Unsymbolicated(
          errors: 5, missing: LackedFiles([library], of: 1, isAtLeast: true)))
    // the next day names as many again
    let next = now.adding(86_400_000_000)
    _ = try tx.countUnsymbolicated(1, of: two, at: next, missing: [named(library)], enough: 9)
    #expect(try lacked(two, in: next.minute) == Unsymbolicated(errors: 1, missing: [library]))
    // a later release's group is not said to be older by the errors past the lists: which file they lacked nobody knows, and
    // that they lacked one is known, so the day had room for their group
    let later = ReleaseID(rawValue: 3)
    let pastTheGroups = try tx.read.errorsPastTheDaysGroups(
      before: later, madeAt: next.adding(60_000_000), limit: 9)
    #expect(pastTheGroups.rows.map(\.version) == ["1"])
    #expect(pastTheGroups.rows.map(\.errors) == [1], "the one that lacked no file")
    let hidden = try tx.read.unsymbolicatedBefore(
      later, thatMayHaveHiddenAGroupNamedBy: [library], limit: 9)
    #expect(hidden.rows.map(\.version) == ["2"])
    #expect(hidden.rows.map(\.errors) == [3], "those of the rows that name the file")
  }
}

/// An app's key is enough to send one error that lacks any number of files: its row names the first of them alone and
/// counts them, and a look and the status say that they are so many at the least, though the other rows name as many.
@Test func aRowOfUnsymbolicatedErrorsNamesTheFirstFilesOneLacked() async throws {
  try await withUnsymbolicatedErrors(releases: 1) { tx, count in
    let release = ReleaseID(rawValue: 1)
    let minutes = now.minute...now.minute
    func lookSees(_ missing: LackedFiles) throws {
      #expect(try tx.read.unsymbolicated(release: release, minutes: minutes).missing == missing)
    }
    try count(files(1...30), 1)
    try count(files(1...30), 1)
    let first = files(1...maxMissingListed)
    try lookSees(LackedFiles(first, of: 30, isAtLeast: true))
    let stored: Int? = try tx.db.value(
      "SELECT MAX(length(json(missing))) FROM unsymbolicated_minutes")
    let listed = Listed(first.map { named($0) }, of: 30)
    #expect(try stored == storedJSON(listed).count)
    // ten that an error beside it lacked: some of them may be the ten that the first row counts and does not name
    try count(files(31...40), 1)
    try lookSees(LackedFiles(first, of: 30, isAtLeast: true))
    func upload(_ files: [DebugID]) throws {
      _ = try tx.setSymbolFile("s", answersFor: files, project: project, at: now)
    }
    try upload(files(1...39))
    let week = try #require(
      try tx.read.unsymbolicated(service: service, of: project, minutes: minutes))
    #expect(week.errors == 3)
    #expect(
      week.missing
        == LackedFiles(
          files(40...40) + files(1...maxMissingListed - 1), of: 30, isAtLeast: true),
      "the one still missing first")
    #expect(week.awaited == 1)
    #expect(week.lastMinute == now.minute)
    try upload(files(40...40))
    let uploaded = try tx.read.unsymbolicated(service: service, of: project, minutes: minutes)
    #expect(uploaded?.awaited == 0)
    #expect(uploaded?.missing.isAtLeast == true)
  }
}

/// Rows that name every file their errors lacked leave the count exact, however many more than a look lists there are.
@Test func filesThatErrorsLackedAFewEachAreCountedExactly() async throws {
  try await withUnsymbolicatedErrors(releases: 1) { tx, count in
    for file in stride(from: 1, to: 25, by: 2) { try count(files(file...file + 1), 1) }
    try count(files(25...25), 1)
    let lacked = LackedFiles(files(1...maxMissingListed), of: 25, isAtLeast: false)
    let minutes = now.minute...now.minute
    #expect(
      try tx.read.unsymbolicated(release: ReleaseID(rawValue: 1), minutes: minutes).missing
        == lacked)
    let week = try tx.read.unsymbolicated(service: service, of: project, minutes: minutes)
    #expect(week?.missing == lacked)
    #expect(week?.awaited == 25, "those past the listed ones too")
  }
}

/// A file is missing where the project has none of it and has not declared its binary symbol-less, whether its release had
/// room for its id or not; one that two errors named by two binaries is one file, missing while one of the two is no
/// declared one.
@Test func aLackedFileIsMissingTillItIsUploadedOrItsBinaryDeclared() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "android")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let (shop, vendor, mapping) = (
        DebugID(kind: .elf, id: "aa"), DebugID(kind: .elf, id: "bb"),
        DebugID(kind: .r8Mapping, id: "cc")
      )
      for missing in [
        [named(shop), named(vendor, binary: "libvendor.so")],
        [named(vendor, binary: "libother.so"), named(mapping, binary: nil)],
      ] {
        _ = try tx.countUnsymbolicated(
          1, of: release, at: now, missing: missing, enough: 9)
      }
      func lacked() throws -> String {
        let week = try #require(
          try tx.read.unsymbolicated(
            service: service, of: project, minutes: now.minute...now.minute))
        return
          "\(week.awaited) of \(week.missing.rows.map(\.id).joined(separator: " ")), \(week.missing.count)"
      }
      #expect(try lacked() == "3 of aa bb cc, 3")
      _ = try tx.setSymbolFile("s", answersFor: [shop], project: project, at: now)
      #expect(try lacked() == "2 of bb cc aa, 3")
      _ = try tx.declareSymbolless("libvendor.so", project: project, reason: "x", at: now)
      #expect(try lacked() == "2 of bb cc aa, 3")
      _ = try tx.declareSymbolless("libother.so", project: project, reason: "x", at: now)
      #expect(try lacked() == "1 of cc aa bb, 3")
    }
  }
}

/// Any copy of an app may name as many ids of a release as it is kept with: the first few missing are read, and that there
/// are more, which are not counted.
@Test func aReleasesFirstMissingFilesAreReadAndThatThereAreMore() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "android")
      let all = files(1...maxDebugIDsPerRelease)
      let full = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      _ = try tx.addDebugIDs(all.map { named($0) }, to: full)
      let other = try tx.ensureRelease(
        service: service, version: "2", build: "1", at: now.adding(86_400_000_000))
      _ = try tx.addDebugIDs(
        [named(all[0]), named(all[1], binary: nil), named(all[2], binary: "libvendor.so")],
        to: other)
      // one that no production install ran and that named nothing
      _ = try tx.ensureRelease(service: service, version: "3", build: "1", at: now)
      _ = try tx.setSymbolFile("s", answersFor: [all[0]], project: project, at: now)
      _ = try tx.declareSymbolless("libvendor.so", project: project, reason: "x", at: now)
      func releases(from day: Int64, limit: Int = 3) throws -> [ProductionRelease] {
        try tx.read.productionReleases(
          .newest(9, keptFrom: now.day), of: service, project: project, missing: limit,
          seenFrom: day)
      }
      let found = try releases(from: now.day)
      #expect(found.map(\.version) == ["1", "2"])
      let first = all[1...3].map { named($0) }
      #expect(found.map(\.missing) == [first, [named(all[1], binary: nil)]])
      #expect(found.map(\.lacksMore) == [true, false])
      let whole = try releases(from: now.day, limit: maxDebugIDsPerRelease - 1)
      #expect(whole.map(\.lacksMore) == [false, false])
      #expect(found.map(\.isFull) == [true, false])
      #expect(try releases(from: now.day + 1).map(\.isFull) == [false, false], "no call named it")
    }
  }
}

/// A project's releases are read of the kept days alone, whoever registered or deployed them, and each is told from one that
/// a later deploy replaced though that deploy's own release is not among them.
@Test func aReleaseThatNoCallNamedInTheKeptDaysIsNoneOfTheProjects() async throws {
  try await withStore { store, _ in
    let day: Int64 = 86_400_000_000
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "android")
      for (version, last) in [("1", 0), ("2", -1), ("3", 0)] as [(String, Int64)] {
        let at = now.adding(-9 * day)
        let release = try tx.register(
          service: service, version: version, build: "1", commits: [], at: at)
        _ = try tx.addInstall(1, to: release, at: at)
        // 3 is no deploy yet, and it is live since
        if version != "3" {
          _ = try tx.insertDeploy(
            of: release, at: at.adding(day), range: .unknown(reason: .notRegistered),
            verification: .made(firstLookAt: now))
        }
        _ = try tx.ensureRelease(
          service: service, version: version, build: "1", at: now.adding(last * day))
      }
      try tx.db.execute("UPDATE releases SET live_at = \(now.adding(-9 * day).rawValue)")
      func found(from kept: Int64) throws -> [String] {
        try tx.read.productionReleases(
          .newest(9, keptFrom: kept), of: service, project: project, missing: 3, seenFrom: kept
        ).map { "\($0.version) \($0.isReplaced)" }
      }
      #expect(try found(from: now.day - 1) == ["1 true", "2 true", "3 true"])
      #expect(try found(from: now.day) == ["1 true", "3 true"])
      #expect(try found(from: now.day + 1) == [])
      #expect(try tx.read.releasesUnread(of: service, newest: 1, keptFrom: now.day - 1) == 2)
      #expect(try tx.read.releasesUnread(of: service, newest: 1, keptFrom: now.day) == 1)
    }
  }
}

/// Any copy of an app sends any text as its OS version and its device model, each a row of the group: the first
/// `maxShareValues` of each are counted by themselves, also when they come again, and every other one together.
@Test func aGroupHoldsAMostOfValuesOfADimensionAndCountsTheOthersTogether() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "android")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let group = try #require(
        try tx.group(
          service: service, fingerprint: "f", title: "t", outcome: .crash, release: release, at: now
        ))
      func meet(os: String, model: String) throws {
        _ = try tx.countErrors(
          1, in: group, release: release, instance: "i",
          launch: ReportLaunch(
            osVersion: os, deviceModel: model, appBinaries: [], sampledAt: nil), at: now)
      }
      for place in 0..<maxShareValues + 5 {
        try meet(os: "made up \(place)", model: "Pixel 8")
      }
      try meet(os: "made up 0", model: "Pixel 8")
      try meet(os: "another", model: "Pixel 9")
      let shares = try tx.read.shares(of: group, limit: 1_000)
      func counted(_ dimension: String) -> [String] {
        shares.rows.filter { $0.dimension == dimension }.map { "\($0.value) \($0.count)" }
      }
      let versions = counted("os_version")
      #expect(versions.count == maxShareValues + 1)
      #expect(versions.first == "(other) 6")
      #expect(versions.contains("made up 0 2"))
      #expect(counted("device_model") == ["Pixel 8 \(maxShareValues + 6)", "Pixel 9 1"])
    }
  }
}

/// A stranger may name new releases day after day and keep them all: the newest of those that nobody registered are read,
/// and the newest of the registered beside them, so that no number of either keeps the other out.
@Test func theNewestReleasesOfEachKindAreReadAndTheOthersCounted() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "android")
      let api = try tx.ensureService(project: project, name: "api").id
      func make(_ version: String, day: Int64, registered: Bool) throws {
        let at = now.adding(day * 86_400_000_000)
        let release = try tx.ensureRelease(service: service, version: version, build: "1", at: at)
        _ = try tx.addDebugIDs(files(1...1).map { named($0) }, to: release)
        if registered {
          _ = try tx.register(
            service: service, version: version, build: "1", commits: [], at: at)
        }
      }
      for day in Int64(0)..<4 { try make("r\(day)", day: day, registered: true) }
      for day in Int64(0)..<9 { try make("u\(day)", day: day, registered: false) }
      let deployed = try tx.ensureRelease(service: api, version: "s", build: "", at: now)
      _ = try tx.insertDeploy(
        of: deployed, at: now, range: .unknown(reason: .baseline),
        verification: .made(firstLookAt: now))
      func read(_ asked: ReleasesAsked, of service: ServiceID) throws -> [String] {
        try tx.read.productionReleases(
          asked, of: service, project: project, missing: 3, seenFrom: 0
        ).map(\.version)
      }
      #expect(try read(.newest(2, keptFrom: now.day), of: service) == ["r2", "r3", "u7", "u8"])
      #expect(try tx.read.releasesUnread(of: service, newest: 2, keptFrom: now.day) == 9)
      #expect(try tx.read.releasesUnread(of: service, newest: 9, keptFrom: now.day) == 0)
      #expect(try read(.newest(2, keptFrom: now.day), of: api) == ["s"])
      let releases = ["r0", "u0", "none"].map { ReleaseName(version: $0, build: "1") }
      #expect(try read(.named(releases), of: service) == ["r0", "u0"])
      #expect(try read(.named(releases), of: api) == [])
    }
  }
}

/// Each release before the group's own is one line of its brief, with the errors that lacked a file of the group's frames.
@Test func anEarlierErrorMayBeAGroupOnlyByAFileThatNamesItNow() async throws {
  try await withUnsymbolicatedErrors(releases: 4) { tx, count in
    let library = DebugID(kind: .elf, id: "ebd996")
    let mapping = DebugID(kind: .r8Mapping, id: "aa")
    let earlierMappings = ["bb", "cc"].map { DebugID(kind: .r8Mapping, id: $0) }
    let otherLibrary = DebugID(kind: .elf, id: "c0ffee")
    try count([library, otherLibrary], 1)
    try count([library], 1)
    try count([otherLibrary], 1)
    try count([earlierMappings[0], otherLibrary], 2)
    try count([earlierMappings[1]], 2)
    try count([library], 3)
    // the group's own release
    try count([library, mapping], 4)
    func hid(by named: [DebugID], limit: Int = 9) throws -> [String] {
      let found = try tx.read.unsymbolicatedBefore(
        ReleaseID(rawValue: 4), thatMayHaveHiddenAGroupNamedBy: named, limit: limit)
      return found.rows.map {
        "\($0.version): \($0.errors) \($0.lacked.rows.map(\.id)) of \($0.lacked.count)"
      } + ["of \(found.count)"]
    }
    #expect(
      try hid(by: [library]) == [#"1: 2 ["ebd996"] of 1"#, #"3: 1 ["ebd996"] of 1"#, "of 2"])
    // each build's mapping has an id of its own: an earlier build's crash lacked another
    #expect(try hid(by: [mapping]) == [#"2: 2 ["bb", "cc"] of 2"#, "of 1"])
    #expect(try hid(by: []) == ["of 0"])
    // such an error joins no group, so one that came after the group was made may be of it too
    _ = try tx.countUnsymbolicated(
      1, of: ReleaseID(rawValue: 3), at: now.adding(86_400_000_000), missing: [named(library)],
      enough: 9)
    #expect(
      try hid(by: [library]) == [#"1: 2 ["ebd996"] of 1"#, #"3: 2 ["ebd996"] of 1"#, "of 2"])
    #expect(try hid(by: [library], limit: 1) == [#"3: 2 ["ebd996"] of 1"#, "of 2"], "the newest")
    try count((10...39).map { DebugID(kind: .r8Mapping, id: "\($0)") }, 1)
    let ofMappings = try tx.read.unsymbolicatedBefore(
      ReleaseID(rawValue: 4), thatMayHaveHiddenAGroupNamedBy: [mapping], limit: 9)
    #expect(ofMappings.rows.map(\.lacked.count) == [maxMissingListed, 2])
    #expect(ofMappings.rows.map(\.lacked.isAtLeast) == [true, false], "one row lacked 30")
  }
}

/// A finding's log grows with every deploy that sees its subject again. A brief reads its newest entries, and by a read of
/// each what may stand before them: the newest look that found the subject risen, of any deploy or of one, and how many
/// deploys' looks saw it again.
@Test func aBriefReadsTheNewestOfAFindingsLogAndTheLooksItNeeds() async throws {
  try await withStore { store, _ in
    let (evidence, _) = storedLook
    let group = GroupID(rawValue: 1)
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let deploy = try tx.insertDeploy(
        of: release, at: now, range: .unknown(reason: .baseline),
        verification: .made(firstLookAt: now))
      _ = try tx.group(
        service: service, fingerprint: "f", title: "t", outcome: .crash, release: release, at: now)
      let finding = try tx.openFinding(
        project: project, regression: newError(group), deploy: deploy, look: evidence, by: "vigil",
        at: now)
      let id = DeployID.init(rawValue:)
      let entries: [FindingLogEntry] = [
        .recurred(evidence, found: newError(group), deploy: id(2)),
        .recurred(evidence, found: newError(GroupID(rawValue: 9)), deploy: id(3)),
        .recurred(evidence, found: nil, deploy: id(4)),
        .recurred(evidence, found: nil, deploy: id(4)),
      ]
      for entry in entries { try tx.log(entry, on: finding, by: "vigil", at: now) }
      #expect(try tx.read.newestRecurrence(inLogOf: finding)?.deploy == id(4))
      #expect(try tx.read.newestRecurrence(inLogOf: finding)?.lookedAt == evidence.lookedAt)
      #expect(try tx.read.newestRecurrence(inLogOf: finding)?.otherDeploys == 2)
      for note in 0..<40 { try tx.log(.note("\(note)"), on: finding, by: "a", at: now) }
      let log = try tx.read.findingLog(finding, newest: 3)
      #expect(log.count == 45)
      #expect(log.rows.map(\.entry) == [.note("37"), .note("38"), .note("39")])
      func look(of deploy: DeployID?) throws -> DeployID? {
        try tx.read.newestLook(inLogOf: finding, of: deploy) { $0 == newError(group).subject }?
          .deploy
      }
      #expect(try look(of: nil) == id(2))
      #expect(try look(of: deploy) == deploy)
      #expect(try look(of: id(4)) == nil)
      let unseen = try tx.openUntracked(
        project: project,
        Untracked(
          subject: .group(group, installs: GroupInstalls(installs: 1, isAtLeast: false)), events: 1,
          exposure: .whole(1), from: now, to: now), by: "vigil", at: now)
      #expect(try tx.read.newestRecurrence(inLogOf: unseen) == nil)
      let looked = try tx.read.newestLook(inLogOf: unseen, of: nil) { _ in true }
      #expect(looked == nil)
    }
  }
}

/// What a look has no use for stays in the database: of the groups new in the release that no finding names, a kind's most
/// met are read and the others counted, and an older group is read once it may have risen.
@Test func aLookReadsTheMostMetNewGroupsOfAKindAndTheOlderThatMayHaveRisen() async throws {
  try await withStore { store, _ in
    // by id: what each group is, and its events in the window after
    let made: [(of: String, outcome: Outcome, events: Int)] =
      [("old", .crash, roseMinCount - 1), ("old", .crash, roseMinCount), ("old, named", .crash, 1)]
      + (1...4).map { ("new", .crash, $0) } + [("new, named", .hang, 1), ("new", .hang, 4)]
      + (1...3).map { ("new", .loggedError, 100 * $0) }
    let groups = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let releases = try ["1", "2"].map {
        try tx.ensureRelease(service: service, version: $0, build: "", at: now)
      }
      let deploy = try tx.insertDeploy(
        of: releases[1], at: now, range: .unknown(reason: .baseline),
        verification: .made(firstLookAt: now))
      for (index, one) in made.enumerated() {
        let group = try #require(
          try tx.group(
            service: service, fingerprint: "\(index)", title: "t", outcome: one.outcome,
            release: releases[one.of.hasPrefix("old") ? 0 : 1], at: now))
        try tx.db.execute(
          """
          INSERT INTO error_minutes (group_id, release_id, minute, count)
          VALUES (\(group.rawValue), \(releases[1].rawValue), 15, \(one.events))
          """)
        if one.of.hasSuffix("named") {
          _ = try tx.openUntracked(
            project: project,
            Untracked(
              subject: .group(group, installs: GroupInstalls(installs: 1, isAtLeast: false)),
              events: 1, exposure: .whole(4),
              from: now, to: now), by: "vigil", at: now)
        }
      }
      return try [2, 1].map {
        try tx.read.windowGroups(
          deploy: deploy, release: releases[1], before: 0...10, after: 11...20, newOfAKind: $0)
      }
    }
    #expect(groups[0].read.map(\.group.rawValue) == [2, 3, 7, 8, 9, 11, 12])
    #expect(groups[0].unread == NewErrorsLeftOut(crashesAndHangs: 3, loggedErrors: 1))
    // 7 and 9 have four events each: of as many the first made has the last place, as `Settling` gives it
    #expect(groups[1].read.map(\.group.rawValue) == [2, 3, 7, 8, 12])
    #expect(groups[1].unread == NewErrorsLeftOut(crashesAndHangs: 4, loggedErrors: 2))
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

/// A brief names a sample's body where one is kept, and tells its app's frames by the binaries its grouping read.
@Test func aBriefsSampleSaysWhetherItsBodyIsKeptAndWhatBinariesAreItsApps() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let group = try #require(
        try tx.group(
          service: service, fingerprint: "f", title: "t", outcome: .crash, release: release, at: now
        ))
      for id: Int64 in [1, 2] {
        _ = try tx.insertReport(
          service: service, release: release, instance: "i1", at: now, kind: .androidExit,
          dedupeKey: "k\(id)", loggedAt: nil, blobKey: "reports/\(id)", counts: true,
          launch: tx.insertLaunch(
            ReportLaunch(
              osVersion: "26.1", deviceModel: "iPhone17,1", appBinaries: ["Shop"], sampledAt: .whole
            ),
            of: release))
        _ = try tx.setSymbolication(
          .done(Resolved(outcome: .crash, unreadTrace: nil, exceptions: [])),
          of: ReportID(rawValue: id))
        try tx.db.execute("UPDATE reports SET group_id = \(group.rawValue) WHERE id = \(id)")
      }
      try tx.dropBodyAndContext(of: ReportID(rawValue: 2))
    }
    let samples = try await store.read { tx in
      try tx.sampleReports(of: GroupID(rawValue: 1), newest: 2)
    }
    #expect(samples.map(\.id.rawValue) == [1, 2])
    #expect(samples.map(\.isBodyKept) == [true, false])
    #expect(samples.map(\.appBinaries) == [["Shop"], ["Shop"]])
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
      try tx.sweepAll(eventsBefore: now.adding(1), aggregatesBefore: now)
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
    #expect(before?.blobKey == "reports/k2")
    try await store.write { tx in
      _ = try tx.setSymbolication(.raw(.notAnExitRecord), of: ReportID(rawValue: 2))
    }
    let noneYet = try await store.read { tx in try tx.nextDueReport(now: now) }
    #expect(noneYet == nil)
    let due = try await store.read { tx in try tx.nextDueReport(now: failed.nextTryAt) }
    #expect(due?.blobKey == "reports/k1")
    #expect(due?.attempts == 3)
    let plan = try await store.storedValues(
      ["detail"], "EXPLAIN QUERY PLAN \(sql: failedReport(dueAt: now))")
    let isSought = plan.flatMap { $0 }.contains { $0.contains("reports_failed") }
    #expect(isSought, "\(plan)")
  }
}

/// A brief's sample reads its instance's last lines in its window, oldest first, two of one millisecond in the order
/// they came: none of another instance's, none before the window or after it.
@Test func anInstancesLastLinesAreReadInTheirWindowOldestFirst() async throws {
  try await withStore { store, _ in
    @Sendable func at(_ seconds: Int64) -> Timestamp { Timestamp(rawValue: seconds * 1_000_000) }
    let lines = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let mine = [
        Line(at: at(99), severity: .info, message: "before the window"),
        Line(at: at(101), severity: .info, message: "first"),
        Line(at: at(102), severity: .info, message: "second"),
        Line(at: at(103), severity: .info, message: "third"),
        Line(at: at(103), severity: .warn, message: "fourth"),
        Line(at: at(111), severity: .info, message: "after the window"),
      ]
      for line in mine {
        _ = try tx.insertLine(
          line, weight: Estimated(weight: 1), contextOf: nil, service: service, release: release,
          instance: "i", counts: true,
          receivedAt: now)
      }
      _ = try tx.insertLine(
        Line(at: at(102), severity: .info, message: "another instance's"),
        weight: Estimated(weight: 1),
        contextOf: nil, service: service, release: release, instance: "j", counts: true,
        receivedAt: now)
      return try [3, 10].map {
        try tx.read.lastLines(
          project: project, instance: "i", from: at(100), to: at(110), limit: $0)
      }
    }
    let messages = lines.map { $0.map(\.message) }
    #expect(
      messages == [
        ["second", "third", "fourth"], ["first", "second", "third", "fourth"],
      ])
  }
}

/// The reads here, of the agents' queries, of a deploy's look and of the daily pass, seek the rows that grow with a
/// service's days in an index of SPEC section 4 by what each was asked: the table's step in SQLite's plan names the index
/// and each column the seek holds to. A read is one of them only where it is in this list. Of some, each table's step is
/// held: of a look's read of its groups (`windowGroupsQuery`) and of the daily pass's of the operations no finding names
/// (`unnamedOperationsQuery`, `isOperationLeftQuery`), which go through the findings in one list for all they ask of, of
/// its reads of the groups none names (`unnamedGroupsQuery`, `isGroupLeftQuery`), and of the two of the reports in no group (`keptUngroupedReportsQuery`,
/// `newestReportOfAnUnreadableFileQuery`).
@Test func eachQueryReadsItsRowsThroughAnIndex() async throws {
  try await withStore { store, _ in
    let window = Window(from: now, to: now.adding(3_600_000_000), keptFrom: nil)
    let shop = ServiceID(rawValue: 1)
    func lines(_ severities: [Severity]?) -> SQL {
      linePageQuery(
        service: shop,
        LineFilter(
          severities: severities, instance: "a", attribute: Attribute(key: "k", value: "v"),
          text: "x"
        ),
        window: window, skip: 0, limit: 10)
    }
    let trace = traceQueries(service: shop, "0a")
    let (group, checkout) = (GroupID(rawValue: 1), "checkout")
    let ofGroup =
      "error_minutes USING INDEX sqlite_autoindex_error_minutes_1 (group_id=? AND release_id=? AND minute>? AND minute<?)"
    let ofInstalls =
      "group_installs USING COVERING INDEX sqlite_autoindex_group_installs_1 (group_id=? AND hour>? AND hour<?)"
    let ofOperation =
      "operation_minutes USING PRIMARY KEY (service_id=? AND name=? AND minute>? AND minute<?)"
    let installs = groupInstallsQueries(group, hours: window.hours, release: nil)
    let ofItsRelease = groupInstallsQueries(
      group, hours: window.hours, release: ReleaseID(rawValue: 1))
    let byHour = operationPartsQueries(
      service: shop, name: checkout, window: window, by: .hour, limit: 10)
    let byRelease = operationPartsQueries(
      service: shop, name: checkout, window: window, by: .release, limit: 10)
    func linesBefore(_ severities: [Severity]?) -> SQL {
      linesBeforeQuery(
        service: shop,
        LineFilter(severities: severities, instance: nil, attribute: nil, text: nil), at: now,
        before: 9)
    }
    let kept = now.minute - 1_440...now.minute
    let ofItsWeek: SQL = """
      release_id IN (SELECT id FROM releases WHERE service_id = \(shop.rawValue))
      AND minute BETWEEN \(kept.lowerBound) AND \(kept.upperBound)
      """
    let one = ReleaseID(rawValue: 1)
    let ofOperationsRelease =
      "operation_minutes USING INDEX operation_minutes_by_release (release_id=? AND service_id=? AND name=?"
    // a look's sides: the other releases' minutes, then the release's own
    let sides = operationSides(
      service: shop, name: checkout, release: one, before: kept, after: kept)
    let compared = zip(
      sides, [ofOperation, "\(ofOperationsRelease) AND minute>? AND minute<?)"]
    ).flatMap { rows, seek in
      [
        operationSumsQuery(where: rows), operationDurationsQuery(where: rows),
        originRunsQuery(where: rows),
      ].map { ($0, [seek]) }
    }
    let samples = [true, false].flatMap { problemsAlone in
      let read = sampleOperationsQueries(
        service: shop, name: checkout, problemsAlone: problemsAlone, newest: 2)
      return [read.first, read.newest].map {
        ($0, ["operations USING INDEX operations_by_name (service_id=? AND name=?)"])
      }
    }
    let ofExposure = "exposure_minutes USING INDEX sqlite_autoindex_exposure_minutes_1"
    let sampled = sampleReportsQueries(of: group, newest: 2)
    let cases: [(query: SQL, seeks: [String])] =
      [
        (
          exposureQuery(
            service: shop, releases: otherReleases(of: shop, than: ReleaseID(rawValue: 1)),
            minutes: kept),
          ["\(ofExposure) (service_id=? AND release_id=? AND minute>? AND minute<?)"]
        ),
        (
          exposureQuery(service: shop, releases: "1", minutes: kept),
          ["\(ofExposure) (service_id=? AND release_id=? AND minute>? AND minute<?)"]
        ),
        (
          groupsQuery(service: shop, window: window, skip: 0, limit: 10),
          [
            "error_minutes USING INDEX error_minutes_by_time (release_id=? AND minute>? AND minute<?)"
          ]
        ),
        (groupQuery(group, service: shop, window: window), [ofGroup]),
        (eventsByReleaseQuery(of: group, window: window, limit: 10), [ofGroup]),
        (groupHoursQuery(group, window: window, limit: 10), [ofGroup]),
        (installs.perHour, [ofInstalls]), (installs.distinct, [ofInstalls]),
        (ofItsRelease.perHour, [ofInstalls]), (ofItsRelease.distinct, [ofInstalls]),
        (byHour.problems, [ofOperation]), (byHour.runs(1), [ofOperation]),
        (byHour.weights(1), [ofOperation]),
        (byRelease.problems, [ofOperation]), (byRelease.runs(1), [ofOperation]),
        (byRelease.weights(1), [ofOperation]),
        (
          failureReasonsQuery(service: shop, name: checkout, limit: 10),
          ["operations USING INDEX operations_problems (service_id=? AND name=?)"]
        ),
        (linesBefore(nil), ["lines USING INDEX lines_by_time (service_id=? AND at=? AND rowid<?)"]),
        (
          linesBefore([.warn, .error]),
          Array(
            repeating:
              "lines USING INDEX lines_by_severity (service_id=? AND severity=? AND at=? AND rowid<?)",
            count: 2)
        ),
        (
          groupReportsQuery(group, window: window, skip: 0, limit: 10),
          ["reports USING INDEX reports_by_group (group_id=? AND received_at>? AND received_at<?)"]
        ),
        (
          operationNamesQuery(service: shop, window: window, skip: 0, limit: 10),
          [
            "operation_minutes USING PRIMARY KEY (service_id=? AND name=? AND minute>? AND minute<?)"
          ]
        ),
        (
          problemReasonsQuery(service: shop, name: "checkout", window: window, limit: 10),
          [
            "operations USING INDEX operations_problems (service_id=? AND name=? AND release_id=? AND received_at>? AND received_at<?)"
          ]
        ),
        (lines(nil), ["lines USING INDEX lines_by_time (service_id=? AND at>? AND at<?)"]),
        (
          lines([.warn, .error]),
          Array(
            repeating:
              "lines USING INDEX lines_by_severity (service_id=? AND severity=? AND at>? AND at<?)",
            count: 2)
        ),
        (
          trace.operations,
          ["operations USING INDEX operations_by_trace (trace_id=? AND service_id=?)"]
        ),
        (trace.lines, ["lines USING INDEX lines_by_trace (trace_id=? AND service_id=?)"]),
        (trace.errors, ["reports USING INDEX reports_by_trace (trace_id=? AND service_id=?)"]),
        (
          lastLinesQuery(project: project, instance: "a", from: now, to: now.adding(10), limit: 10),
          ["lines USING INDEX lines_by_time (service_id=? AND at>? AND at<?)"]
        ),
        (
          unsymbolicatedQuery(ofItsWeek),
          [
            "unsymbolicated_minutes USING INDEX sqlite_autoindex_unsymbolicated_minutes_1 (release_id=? AND minute>? AND minute<?)"
          ]
        ),
        (
          errorsLackingAFileQuery(of: shop, minutes: 1...2),
          [
            "unsymbolicated_minutes USING INDEX sqlite_autoindex_unsymbolicated_minutes_1 (release_id=? AND minute>? AND minute<?)"
          ]
        ),
        (
          lackedFilesQuery(by: ofItsWeek, limit: maxMissingListed),
          [
            "unsymbolicated_minutes USING COVERING INDEX sqlite_autoindex_unsymbolicated_minutes_1 (release_id=? AND minute>? AND minute<?)"
          ]
        ),
        (isPastTheOperationNamesQuery(service: shop, minutes: kept), [ofOperation]),
        (sampled.first, ["reports USING INDEX reports_by_group (group_id=?)"]),
        (sampled.newest, ["reports USING INDEX reports_by_group (group_id=?)"]),
        (
          unsymbolicatedBeforeQuery(one, lacking: "TRUE", limit: 10),
          [
            "unsymbolicated_minutes USING INDEX sqlite_autoindex_unsymbolicated_minutes_1 (release_id=?)"
          ]
        ),
        (
          errorsPastTheDaysGroupsQuery(before: one, madeAt: now, limit: 10),
          [
            "unsymbolicated_minutes USING INDEX sqlite_autoindex_unsymbolicated_minutes_1 (release_id=? AND minute<?)"
          ]
        ),
        (
          newestPastTheOperationNamesQuery(service: shop),
          ["operations USING INDEX operations_by_name (service_id=? AND name=?)"]
        ),
        (
          operationReleasesQuery(service: shop, name: checkout, limit: 10),
          ["operation_minutes USING PRIMARY KEY (service_id=? AND name=?)"]
        ),
        (
          operationSumsQuery(where: ofRelease(one, service: shop, name: checkout)),
          ["\(ofOperationsRelease))"]
        ),
        // no finding is sought: the index holds those that are fixed alone, and each of them is read
        (everyFixedFindingQuery, ["findings USING INDEX findings_fixed"]),
        (
          fixedFindingsQuery(service: shop, heldBy: one), ["findings USING INDEX findings_fixed"]
        ),
        (
          dueDeploysQuery(now: now, limit: 10),
          ["deploys USING COVERING INDEX deploys_watching (<expr><?)"]
        ),
        (watchingDeploysQuery, ["deploys USING INDEX deploys_watching"]),
        (
          deploysRangedByQuery(one),
          [
            "deploys USING COVERING INDEX sqlite_autoindex_deploys_1 (release_id=?)",
            "deploys USING COVERING INDEX deploys_by_previous (previous_id=?)",
            "deploys USING COVERING INDEX sqlite_autoindex_deploys_1 (release_id=?)",
          ]
        ),
        (
          try latestFindingQuery(project: project, subject: .group(id: group, rule: .newError)),
          ["findings USING INDEX findings_by_group (<expr>=?)"]
        ),
        (
          findingLogQuery(FindingID(rawValue: 1), newest: 30),
          [
            "finding_log USING INDEX finding_log_by_finding (finding_id=?)",
            "finding_log USING COVERING INDEX finding_log_by_finding (finding_id=?)",
          ]
        ),
        (
          newestRecurrenceQuery(inLogOf: FindingID(rawValue: 1)),
          Array(
            repeating: "finding_log USING INDEX finding_log_by_finding (finding_id=?)", count: 2)
        ),
        (oldestWaitingReportQuery, ["reports USING INDEX reports_waiting"]),
        (
          newestLookQuery(inLogOf: FindingID(rawValue: 1), of: DeployID(rawValue: 1), before: 9),
          ["finding_log USING INDEX finding_log_by_finding (finding_id=? AND rowid<?)"]
        ),
      ] + compared + samples
    for (query, seeks) in cases {
      let plan = try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: query)")
        .flatMap { $0 }
      let first = seeks.first?.prefix { $0 != " " }
      let table = try #require(first)
      // a row a seek found is then read by its id
      let steps = plan.filter {
        $0.contains(" \(table) ") && !$0.hasSuffix("USING INTEGER PRIMARY KEY (rowid=?)")
      }
      let sought = steps.map {
        $0.replacing("TEXT SEARCH ", with: "").replacing("TEXT SCAN ", with: "")
      }
      #expect(sought == seeks, "\(plan)")
    }

    let ofServices =
      "SEARCH services USING COVERING INDEX sqlite_autoindex_services_1 (project_id=?)"
    let ofWindow =
      "SEARCH error_minutes USING INDEX error_minutes_by_time (release_id=? AND minute>? AND minute<?)"
    let ofGroups = "SEARCH groups USING INTEGER PRIMARY KEY (rowid=?)"
    let ofYetToJudge = [
      "MATERIALIZE", "SCAN deploys USING INDEX deploys_watching", "SCAN yet_to_judge",
    ]
    // a step under CORRELATED is run for each row of the read, and is a seek; one under LIST or MATERIALIZE once
    let ofNamedOperations =
      [
        "LIST", "SCAN findings", "LIST", "SCAN json_each VIRTUAL TABLE INDEX 1:",
        "CORRELATED",
      ] + ofYetToJudge + [
        "SEARCH judged USING INDEX operation_minutes_by_release (release_id=? AND service_id=? AND name=? AND minute>?)"
      ]
    let ofNamedGroups =
      [
        ofGroups, "CORRELATED",
        "SEARCH findings USING COVERING INDEX findings_by_group (<expr>=?)", "CORRELATED",
      ] + ofYetToJudge + [
        "SEARCH error_minutes USING COVERING INDEX sqlite_autoindex_error_minutes_1 (group_id=? AND release_id=? AND minute>?)"
      ]
    let ofMissingFiles = [
      "CORRELATED",
      "SEARCH symbol_files USING COVERING INDEX sqlite_autoindex_symbol_files_1 (project_id=? AND kind=? AND debug_id=?)",
      "CORRELATED",
      "SEARCH symbolless_binaries USING COVERING INDEX sqlite_autoindex_symbolless_binaries_1 (project_id=? AND name=?)",
    ]
    let ofDebugIDs =
      ["CORRELATED", "SEARCH ids USING PRIMARY KEY (release_id=?)"] + ofMissingFiles
    let whole: [(query: SQL, plan: [String])] = [
      (
        lackedFilesQuery(
          by: ofItsWeek, first: isMissingLackedFile(of: project), limit: maxMissingListed),
        [
          "MATERIALIZE",
          "SEARCH unsymbolicated_minutes USING COVERING INDEX sqlite_autoindex_unsymbolicated_minutes_1 (release_id=? AND minute>? AND minute<?)",
          "LIST",
          "SEARCH releases USING COVERING INDEX sqlite_autoindex_releases_1 (service_id=?)",
          "SCAN file VIRTUAL TABLE INDEX 3:", "SCAN lacked",
        ] + ofMissingFiles + ["SCAN told", "SCAN (subquery-7)"]
      ),
      (
        productionReleasesQuery(
          try releasesAsked(.newest(2, keptFrom: 1), of: shop), of: shop, project: project,
          missing: 20,
          seenFrom: 1),
        [
          "MATERIALIZE",
          "SEARCH releases USING COVERING INDEX releases_registered (service_id=? AND seen_day>?)",
          "SCAN (subquery-1)",
          "SEARCH releases USING INDEX releases_unregistered_by_day (service_id=?)",
          "SCAN (subquery-3)", "SCAN asked",
          "SEARCH releases USING INTEGER PRIMARY KEY (rowid=?)",
          "SEARCH services USING INTEGER PRIMARY KEY (rowid=?)",
          "SEARCH deploys USING COVERING INDEX sqlite_autoindex_deploys_1 (release_id=?) LEFT-JOIN",
          "CORRELATED",
          "SEARCH release_installs USING COVERING INDEX sqlite_autoindex_release_installs_1 (release_id=?)",
          "MATERIALIZE",
          "SEARCH releases USING COVERING INDEX releases_registered (service_id=?)",
          "SEARCH deploys USING INDEX sqlite_autoindex_deploys_1 (release_id=?)", "SCAN newest",
          // in the order of their key, so the read ends at the first that is one too many
        ] + ofDebugIDs + ["SCAN (subquery-9)"]
      ),
      (
        releasesUnreadQuery(of: shop, newest: 2, keptFrom: 1),
        [
          "SCAN CONSTANT ROW",
          "SEARCH releases USING INDEX releases_registered (service_id=? AND seen_day>?)",
          "SCAN (subquery-1)",
          "SEARCH releases USING COVERING INDEX releases_registered (service_id=?)",
          "SEARCH deploys USING INDEX sqlite_autoindex_deploys_1 (release_id=?)",
          "SEARCH releases USING INDEX releases_unregistered_by_day (service_id=?)",
        ]
      ),
      (
        dueDeployQuery(DeployID(rawValue: 1)),
        ["deploys", "releases", "services"].map {
          "SEARCH \($0) USING INTEGER PRIMARY KEY (rowid=?)"
        }
          + ["CORRELATED", "SEARCH next USING INDEX deploys_by_previous (previous_id=?)"]
      ),
      (
        keptUngroupedReportsQuery(service: shop, limit: 10),
        ["SEARCH reports USING INDEX reports_ungrouped (service_id=?)"]
      ),
      (
        newestReportOfAnUnreadableFileQuery(service: shop, since: 1),
        ["SEARCH reports USING INDEX reports_unreadable (service_id=?)"]
      ),
      (
        windowGroupsQuery(
          deploy: DeployID(rawValue: 1), release: one, before: kept, after: kept, newOfAKind: 9),
        [
          "MATERIALIZE", ofWindow, "SCAN met", ofGroups,
          "LIST", "SCAN findings USING COVERING INDEX findings_by_group",
          // what is ranked, and what is counted, are read as they were found
          "SCAN (subquery-12)", "SCAN (subquery-11)", "SCAN ranked",
          "LIST", "SEARCH findings USING INTEGER PRIMARY KEY (rowid=?)",
          "LIST", "SCAN findings USING INDEX findings_by_group",
          "LIST", "SEARCH releases USING INTEGER PRIMARY KEY (rowid=?)",
          "SCAN registered VIRTUAL TABLE INDEX 1:",
          "CORRELATED", "SEARCH finding_log USING INDEX finding_log_by_finding (finding_id=?)",
          "CORRELATED",
          "SEARCH error_minutes USING INDEX sqlite_autoindex_error_minutes_1 (group_id=?)",
        ]
      ),
      (
        try unnamedOperationsQuery(project: project, minutes: kept, limit: 3),
        [
          "MATERIALIZE", "SEARCH \(ofOperation)", "LIST", ofServices,
          "LIST",
          "SEARCH operation_names USING COVERING INDEX sqlite_autoindex_operation_names_1 (service_id=?)",
          "LIST", ofServices, "SCAN CONSTANT ROW", "SCAN week",
        ] + ofNamedOperations
      ),
      (
        unnamedGroupsQuery(project: project, minutes: kept, limit: 3),
        [
          "MATERIALIZE", ofWindow, "LIST",
          "SEARCH releases USING COVERING INDEX sqlite_autoindex_releases_1 (service_id=?)",
          "LIST", ofServices, "SCAN week",
        ] + ofNamedGroups
      ),
      (
        isGroupLeftQuery(group),
        ofNamedGroups
      ),
      (
        try isOperationLeftQuery(OperationName(service: shop, name: checkout)),
        ["SEARCH services USING INTEGER PRIMARY KEY (rowid=?)"] + ofNamedOperations
      ),
    ]
    for (query, expected) in whole {
      let plan = try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: query)")
        .flatMap { $0 }.map { String($0.dropFirst("TEXT ".count)) }
      let steps = plan.compactMap { step -> String? in
        let kind = step.prefix { $0 != " " }
        return switch kind {
        case "SEARCH", "SCAN": step
        case "MATERIALIZE", "LIST", "CORRELATED": String(kind)
        // how a step's rows are sorted, grouped or put together
        default: nil
        }
      }
      #expect(steps == expected, "\(plan)")
    }
  }
}

/// A setup item's brief searches them for those that lacked a symbol file, whichever of the project's services sent them.
@Test func theKeptReportsInNoGroupAreTheNewestOfAllTheProjectsServices() async throws {
  try await withStore { store, _ in
    let read = try await store.write { tx in
      var services: [(id: ServiceID, release: ReleaseID)] = []
      for (slug, name) in [("a", "ios"), ("a", "android"), ("b", "ios")] {
        _ = try tx.insertProject(slug: slug)
        let of = ProjectID(rawValue: slug == "a" ? 1 : 2)
        let id = try tx.ensureService(project: of, name: name).id
        services.append((id, try tx.ensureRelease(service: id, version: "1", build: "1", at: now)))
      }
      let group = try #require(
        try tx.group(
          service: services[0].id, fingerprint: "f", title: "t", outcome: .crash,
          release: services[0].release, at: now))
      let done = try storedJSON(
        Symbolication.done(Resolved(outcome: .crash, unreadTrace: nil, exceptions: [])))
      func add(_ service: Int, _ symbolication: SQL, blob: String? = "k", group: GroupID? = nil)
        throws -> Int64
      {
        try tx.db.insert(
          """
          INSERT INTO reports (service_id, release_id, instance, received_at, kind, dedupe_key, blob_key, symbolication,
          counts, group_id) VALUES (\(services[service].id.rawValue), \(services[service].release.rawValue), 'i', 1,
          'androidExit', (SELECT COUNT(*) FROM reports), \(blob), \(sql: symbolication), 1, \(group?.rawValue))
          """)
      }
      let kept = try [0, 1, 1, 0].map { try add($0, "\(done)") }
      _ = try add(2, "\(done)")
      _ = try add(0, "\(done)", group: group)
      _ = try add(0, "\(done)", blob: nil)
      _ = try add(1, waitingLiteral)
      func newest(_ limit: Int) throws -> [Int64] {
        try tx.read.keptUngroupedReports(project: project, limit: limit).map(\.id.rawValue)
      }
      return (kept: kept, all: try newest(10), three: try newest(3))
    }
    #expect(read.all == read.kept.reversed())
    #expect(read.three == read.kept.suffix(3).reversed())
  }
}

/// `status` leads to it, so it is one whose frame says that its file could not be read: not one whose file was missing,
/// whatever words an app sent with it, the stored JSON's own among them, nor one from before the errors it tells of.
@Test func theNewestReportOfAnUnreadableFileIsFoundByItsFramesNaming() async throws {
  try await withStore { store, _ in
    let found = try await store.write { tx -> (all: [Int64?], ids: [Int64]) in
      _ = try tx.insertProject(slug: "shop")
      let service = try tx.ensureService(project: ProjectID(rawValue: 1), name: "ios").id
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let file = DebugID(kind: .elf, id: "c0ffee")
      func add(_ naming: Naming, minute: Int64) throws -> Int64 {
        let words = #""unreadable":{"_0":1}"#
        let frame = NativeFrame(
          binary: "unreadable", offset: 1, function: words, file: "{\(words)}", line: nil,
          naming: naming)
        let read = Symbolication.done(
          Resolved(
            outcome: .crash, unreadTrace: nil,
            exceptions: [
              Thrown(type: "unreadable", message: words, frames: [.native(frame)])
            ]))
        return try tx.db.insert(
          """
          INSERT INTO reports (service_id, release_id, instance, received_at, kind, dedupe_key, blob_key, symbolication,
          counts) VALUES (\(service.rawValue), \(release.rawValue), 'i', \(minute * 60_000_000), 'androidExit',
          (SELECT COUNT(*) FROM reports), 'k', \(try storedJSON(read)), 1)
          """)
      }
      let ids = try [
        add(.unreadable(file, why: .malformed), minute: 1),
        add(.unreadable(file, why: .pastItsBudget), minute: 5),
        add(.noSymbolFile(file), minute: 6),
      ]
      let all = try [0, 5, 6].map {
        try tx.read.newestReportOfAnUnreadableFile(service: service, since: $0)?.rawValue
      }
      return (all, ids)
    }
    #expect(found.all == [found.ids[1], found.ids[1], nil])
  }
}

/// A brief reads three of a group's reports, or a setup item's a few of a service's in no group, of what may be a million,
/// each with its JSON: the index gives their order, and none is sorted.
@Test func theReportsABriefReadsAreReadInTheirIndexsOrder() async throws {
  try await withStore { store, _ in
    let read = sampleReportsQueries(of: GroupID(rawValue: 1), newest: 2)
    let ungrouped = keptUngroupedReportsQuery(service: ServiceID(rawValue: 1), limit: 10)
    let unreadable = newestReportOfAnUnreadableFileQuery(
      service: ServiceID(rawValue: 1), since: 1)
    for query in [read.first, read.newest, ungrouped, unreadable] {
      let plan = try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: query)")
        .flatMap { $0 }
      let sorts = plan.contains { $0.contains("TEMP B-TREE") }
      #expect(!sorts, "\(plan)")
    }
  }
}

@Test func aGroupsReportsAreFoundThroughAnIndex() async throws {
  try await withStore { store, _ in
    let query = keptBodiesQuery(
      of: GroupID(rawValue: 1), inHourOf: now, besides: ReportID(rawValue: 1), enough: 2)
    let plan = try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: query)")
    let isSought = plan.flatMap { $0 }.contains { $0.contains("reports_by_group") }
    #expect(isSought, "\(plan)")
  }
}

/// The sweep deletes the launches while every other write waits, and SQLite looks for a report of each by its foreign key,
/// a look that the plan of the deletion names beside its own.
@Test func aLaunchsReportsAreFoundThroughTheirOwnIndex() async throws {
  try await withStore { store, _ in
    let plan = try await store.storedValues(
      ["detail"], "EXPLAIN QUERY PLAN \(sql: arrivalsSwept("batch_launches", before: now))")
    #expect(
      plan.contains(["TEXT SEARCH reports USING COVERING INDEX reports_by_launch (launch_id=?)"]),
      "\(plan)")
  }
}

/// The worker asks it for each error it settles that made no group, in the transaction every other write waits for.
@Test func aReleasesKeptBodiesAreFoundThroughTheirOwnIndex() async throws {
  try await withStore { store, _ in
    let query = keptUnsymbolicatedBodiesQuery(
      of: ReleaseID(rawValue: 1), inHourOf: now, besides: ReportID(rawValue: 1), enough: 2)
    let plan = try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: query)")
    let isSought = plan.flatMap { $0 }.contains {
      $0.contains("reports_ungrouped_by_release (release_id=? AND received_at>? AND received_at<?)")
    }
    #expect(isSought, "\(plan)")
  }
}

/// Ingest asks it for each problem from outside the sample, in the transaction every other write waits for.
@Test func aNamesKeptProblemsAreFoundThroughTheirOwnIndex() async throws {
  try await withStore { store, _ in
    let query = keptProblemsQuery(
      service: ServiceID(rawValue: 1), name: "checkout", release: ReleaseID(rawValue: 1), from: 0,
      enough: 3)
    let plan = try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: query)")
    let isSought = plan.flatMap { $0 }.contains { $0.contains("operations_problems") }
    #expect(isSought, "\(plan)")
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
          "INSERT INTO api_tokens (name, hash, scope, created_at) VALUES ('a', x'00', 'everything', 1)"
        )
        return try tx.read.apiTokens()
      }
    }
  }
}

@Test func aDatabaseHalfMadeLeavesNoFile() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    // a directory where SQLite keeps its log: the file is made, and the tables are not
    try FileManager.default.createDirectory(
      atPath: path + "-wal", withIntermediateDirectories: false)
    let failed = await #expect(throws: SQLiteError.self) { try await Store.make(at: path) }
    guard case .cannotOpen(path, _, let failure)? = failed else {
      Issue.record(
        "the making is to fail as SQLite cannot open \(path), and gave \(String(describing: failed))"
      )
      return
    }
    // SQLITE_IOERR: the log is no file
    #expect(failure.code == 10, "\(failure)")
    #expect(!FileManager.default.fileExists(atPath: path))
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
    await #expect(throws: StoreError.notADatabase(path: path)) { _ = try await Store(path: path) }
    #expect(try Data(contentsOf: URL(filePath: path)).isEmpty)
  }
}

@Test func aDatabaseOfAnotherSchemaIsRefused() async throws {
  try await withStore { store, path in
    _ = try await store.write { tx in try tx.db.execute("PRAGMA user_version = 2") }
    await #expect(throws: StoreError.otherSchema(path: path, version: 2)) {
      _ = try await Store(path: path)
    }
  }
}

/// A group's one event, as the rule of a release new to it finds it.
func newError(_ group: GroupID) -> Regression {
  .newError(group: group, events: WholeCount(problems: 3), over: Estimated(weight: 4))
}

func errorReturned(_ group: GroupID) -> Regression {
  .errorReturned(
    group: group, before: WholeCount(problems: 2), events: WholeCount(problems: 3),
    over: Estimated(weight: 4))
}

func errorRate(_ group: GroupID) -> Regression {
  .errorRate(
    group: group,
    risen: Risen(
      before: WholeCount(problems: 3), after: WholeCount(problems: 30),
      expected: Expected(count: 2),
      unsmoothed: Expected(count: 1.5), over: Estimated(weight: 100.5)))
}

func crashRate(_ service: ServiceID) -> Regression {
  .crashRate(
    service: service,
    risen: Risen(
      before: Sampled(records: 3), after: Sampled(records: 20), expected: Expected(count: 4.4),
      unsmoothed: Expected(count: 3.3), over: Sampled(records: 110)))
}

/// What to do where a test that compares the JSON of a column with a literal fails.
let storedFormChanged: Comment =
  """
  the JSON on the left is what a column holds now, that on the right what it held. While no server runs, no database \
  holds the old form: write the new one in the literal, and in the commit's message the line `former JSON is not read`. Once one runs, a value in the old form is refused or, where it may \
  be left out, read as nil without a word: raise schemaVersion (server/Sources/Store/Schema.swift) and write a \
  migration, or keep the label
  """

/// What a look compared, no two of its numbers alike, so that two labels taken for each other show; and its JSON.
private let storedLook = (
  evidence: Evidence(
    service: .app, lookedAt: now,
    before: Exposure(
      units: Counted(sampled: Sampled(records: 80), estimated: Estimated(weight: 320)),
      crashed: Counted(sampled: Sampled(records: 5), estimated: Estimated(weight: 20))),
    after: Exposure(
      units: Counted(sampled: Sampled(records: 60), estimated: Estimated(weight: 240)),
      crashed: Counted(sampled: Sampled(records: 9), estimated: Estimated(weight: 36))),
    unitsToDecide: Sampled(records: 100),
    unsymbolicated: Unsymbolicated(
      errors: 7,
      missing: LackedFiles([DebugID(kind: .r8Mapping, id: "4c17")], of: 2, isAtLeast: true)),
    pendingReports: 4),
  json:
    #"{"after":{"crashed":{"estimated":36,"sampled":9},"units":{"estimated":240,"sampled":60}},"before":{"crashed":{"estimated":20,"sampled":5},"units":{"estimated":320,"sampled":80}},"lookedAt":1796939940123456,"pendingReports":4,"service":{"app":{}},"unitsToDecide":100,"unsymbolicated":{"errors":7,"missing":{"count":2,"isAtLeast":true,"rows":[{"id":"4c17","kind":"r8Mapping"}]}}}"#
)

/// What each rule finds is in a finding's evidence, in its log and in its deploy's verdict: three columns of JSON. The
/// code that writes a label reads it too, so the JSON itself is compared with what a database already holds.
@Test func eachOfTheEightRegressionsIsReadBackFromItsThreeColumnsAsItWasWritten() async throws {
  let group = GroupID(rawValue: 1)
  let pay = OperationName(service: service, name: "pay")
  let origins = [
    OriginWindow(
      before: OriginRuns(
        count: Counted(sampled: Sampled(records: 25), estimated: Estimated(weight: 100)),
        failed: Sampled(records: 2)),
      after: OriginSeen(
        origin: ServiceID(rawValue: 2),
        runs: OriginRuns(
          count: Counted(sampled: Sampled(records: 30), estimated: Estimated(weight: 120)),
          failed: Sampled(records: 9)),
        leastRate: try #require(SamplingRate(rawValue: 0.25))))
  ]
  let written: [(Regression, json: String)] = [
    (newError(group), #"{"newError":{"events":3,"group":1,"over":4}}"#),
    (errorReturned(group), #"{"errorReturned":{"before":2,"events":3,"group":1,"over":4}}"#),
    (
      errorRate(group),
      #"{"errorRate":{"group":1,"risen":{"after":30,"before":3,"expected":2,"over":100.5,"unsmoothed":1.5}}}"#
    ),
    (
      crashRate(service),
      #"{"crashRate":{"risen":{"after":20,"before":3,"expected":4.4,"over":110,"unsmoothed":3.3},"service":1}}"#
    ),
    (
      .failureRate(
        operation: pay,
        risen: Risen(
          before: Sampled(records: 2), after: Sampled(records: 9), expected: Expected(count: 0.9),
          unsmoothed: Expected(count: 0.6), over: Sampled(records: 30)), origins: origins),
      #"{"failureRate":{"operation":{"name":"pay","service":1},"origins":[{"after":{"leastRate":0.25,"origin":2,"runs":{"count":{"estimated":120,"sampled":30},"failed":9}},"before":{"count":{"estimated":100,"sampled":25},"failed":2}}],"risen":{"after":9,"before":2,"expected":0.9,"over":30,"unsmoothed":0.6}}}"#
    ),
    (
      .duration(
        operation: pay, p95BeforeMicroseconds: 412_300, p95AfterMicroseconds: 1_380_000,
        runs: Sampled(records: 500)),
      #"{"duration":{"operation":{"name":"pay","service":1},"p95AfterMicroseconds":1380000,"p95BeforeMicroseconds":412300,"runs":500}}"#
    ),
    (
      .volume(
        operation: pay, before: Sampled(records: 900), after: Sampled(records: 12),
        expected: Expected(count: 358.6), sessions: Sampled(records: 412)),
      #"{"volume":{"after":12,"before":900,"expected":358.6,"operation":{"name":"pay","service":1},"sessions":412}}"#
    ),
    (
      .dailyVolume(
        operation: pay, before: Sampled(records: 100), after: Sampled(records: 7),
        expected: Expected(count: 25), days: origins),
      #"{"dailyVolume":{"after":7,"before":100,"days":[{"after":{"leastRate":0.25,"origin":2,"runs":{"count":{"estimated":120,"sampled":30},"failed":9}},"before":{"count":{"estimated":100,"sampled":25},"failed":2}}],"expected":25,"operation":{"name":"pay","service":1}}}"#
    ),
  ]
  // every rule, by the word it is stored as
  let counted: [(LookRule, json: String)] = [
    (.newError, #"{"found":21,"leftOut":1,"rule":"newError"}"#),
    (.errorReturned, #"{"found":22,"leftOut":2,"rule":"errorReturned"}"#),
    (.errorRate, #"{"found":23,"leftOut":3,"rule":"errorRate"}"#),
    (.crashRate, #"{"found":24,"leftOut":4,"rule":"crashRate"}"#),
    (.failureRate, #"{"found":25,"leftOut":5,"rule":"failureRate"}"#),
    (.duration, #"{"found":26,"leftOut":6,"rule":"duration"}"#),
    (.volume, #"{"found":27,"leftOut":7,"rule":"volume"}"#),
  ]
  #expect(counted.map(\.0) == LookRule.allCases, "a rule has no literal of its word here")
  try await withStore { store, _ in
    let (evidence, look) = storedLook
    let verification = Verification.decided(
      verdict: .regressed, evidence: evidence,
      found: Found(
        regressions: written.map(\.0),
        counts: zip(1..., counted).map { RuleCount(rule: $1.0, found: 20 + $0, leftOut: $0) }))
    let (findings, release) = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let deploy = try tx.insertDeploy(
        of: release, at: now, range: .unknown(reason: .baseline),
        verification: .made(firstLookAt: now))
      // whose service is a group's finding's
      let made = try #require(
        try tx.group(
          service: service, fingerprint: "f", title: "t", outcome: .crash, release: release, at: now
        ))
      #expect(made == group)
      try tx.setVerification(verification, of: deploy)
      let findings = try written.map {
        try tx.openFinding(
          project: project, regression: $0.0, deploy: deploy, look: evidence, by: "vigil", at: now)
      }
      return (findings, release)
    }
    let deploy = try await store.read { tx in try tx.newestDeploy(of: service) }
    #expect(deploy?.release == release)
    #expect(deploy?.verification == verification)
    let verdict = try await store.storedValues(
      ["verification"], "SELECT json(verification) AS verification FROM deploys")
    let listed = written.map(\.json).joined(separator: ",")
    #expect(
      verdict == [
        [
          #"TEXT {"decided":{"evidence":\#(look),"found":{"counts":[\#(counted.map(\.json).joined(separator: ","))],"#
            + #""regressions":[\#(listed)]},"verdict":{"regressed":{}}}}"#
        ]
      ], storedFormChanged)
    for ((regression, json), id) in zip(written, findings) {
      let stored = try await store.storedValues(
        ["evidence"], "SELECT json(evidence) AS evidence FROM findings WHERE id = \(id.rawValue)")
      #expect(
        stored == [[#"TEXT {"regression":{"_0":\#(json),"deploy":1}}"#]], storedFormChanged)
      let entries = try await store.storedValues(
        ["entry"], "SELECT json(entry) AS entry FROM finding_log WHERE finding_id = \(id.rawValue)")
      #expect(
        entries == [[#"TEXT {"opened":{"_0":\#(look),"deploy":1,"found":\#(json)}}"#]],
        storedFormChanged)
      let (finding, log) = try await store.read { tx in
        (try tx.finding(id), try tx.findingLog(id, newest: 99).rows.map(\.entry))
      }
      #expect(finding?.evidence == .regression(regression, deploy: DeployID(rawValue: 1)))
      #expect(log == [.opened(evidence, found: regression, deploy: DeployID(rawValue: 1))])
    }
  }
}

/// Of the two, what may be left out (`lastLook`, `found`) is read as nil where its label is another.
@Test func aWatchingDeploysLastLookAndAReturnAreReadBackAsTheyWereWritten() async throws {
  try await withStore { store, _ in
    let (evidence, look) = storedLook
    let later = Timestamp(rawValue: 1_796_939_940_123_457)
    let verification = Verification.watching(
      nextLookAt: later, waitsFor: [FindingID(rawValue: 1)],
      newErrorsLeftOut: NewErrorsLeftOut(crashesAndHangs: 2, loggedErrors: 3), lastLook: evidence)
    let found = newError(GroupID(rawValue: 1))
    let entry = FindingLogEntry.recurred(evidence, found: found, deploy: DeployID(rawValue: 1))
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let deploy = try tx.insertDeploy(
        of: release, at: now, range: .unknown(reason: .baseline),
        verification: .made(firstLookAt: now))
      _ = try tx.group(
        service: service, fingerprint: "f", title: "t", outcome: .crash, release: release, at: now)
      try tx.setVerification(verification, of: deploy)
      let finding = try tx.openFinding(
        project: project, regression: found, deploy: deploy, look: evidence, by: "vigil", at: now)
      try tx.log(entry, on: finding, by: "vigil", at: later)
    }
    let watching = try await store.storedValues(
      ["verification"], "SELECT json(verification) AS verification FROM deploys")
    #expect(
      watching == [
        [
          #"TEXT {"watching":{"lastLook":\#(look),"newErrorsLeftOut":{"crashesAndHangs":2,"loggedErrors":3},"#
            + #""nextLookAt":1796939940123457,"waitsFor":[1]}}"#
        ]
      ], storedFormChanged)
    let logged = try await store.storedValues(
      ["entry"], "SELECT json(entry) AS entry FROM finding_log ORDER BY id DESC LIMIT 1")
    #expect(
      logged == [
        [
          #"TEXT {"recurred":{"_0":\#(look),"deploy":1,"found":{"newError":{"events":3,"group":1,"over":4}}}}"#
        ]
      ], storedFormChanged)
    let (deploy, log) = try await store.read { tx in
      (
        try tx.newestDeploy(of: service),
        try tx.findingLog(FindingID(rawValue: 1), newest: 99).rows.map(\.entry)
      )
    }
    #expect(deploy?.verification == verification)
    #expect(log.last == entry)
  }
}

/// error_returned reads the newest finding of each group: verified, not by error_rate, whose fix leaves the group's
/// background rate, and by a fix the release's own registered commits hold.
@Test func aGroupIsReturnedOnlyWhileItsNewestFindingIsAVerifiedError() async throws {
  try await withStore { store, _ in
    let evidence = Evidence(
      service: .app, lookedAt: now, before: Exposure(units: .whole(0), crashed: .whole(0)),
      after: Exposure(units: .whole(0), crashed: .whole(0)),
      unitsToDecide: Sampled(records: 100), unsymbolicated: .none,
      pendingReports: 0)
    let fix = CommitSHA(rawValue: "c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9")
    // the look's groups, each as `<id> <whether it was verified>`, where these findings are the only ones, oldest first
    func groups(
      _ findings: [(found: Regression, state: FindingState)],
      registered: [CommitSHA] = [fix]
    ) async throws -> [String] {
      try await store.write { tx in
        try tx.db.execute("DELETE FROM findings")
        try tx.db.execute(
          "UPDATE releases SET commits = \(try storedJSON(registered)) WHERE id = 2")
        for (found, state) in findings {
          let finding = try tx.openFinding(
            project: project, regression: found, deploy: DeployID(rawValue: 1), look: evidence,
            by: "vigil", at: now)
          if state == .open { continue }
          try tx.move(
            finding, to: .fixed(commit: fix, declaredAt: now, by: TokenName(rawValue: "a")),
            by: "a", at: now)
          try tx.move(finding, to: state, by: "vigil", at: now)
        }
        return try tx.read.windowGroups(
          deploy: DeployID(rawValue: 2), release: ReleaseID(rawValue: 2),
          before: 0...10, after: 11...20, newOfAKind: 9
        ).read.map { "\($0.group.rawValue) \($0.wasVerified)" }
      }
    }
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let first = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let second = try tx.ensureRelease(service: service, version: "2", build: "2", at: now)
      for fingerprint in ["f", "g"] {
        let group = try #require(
          try tx.group(
            service: service, fingerprint: fingerprint, title: "t", outcome: .crash, release: first,
            at: now))
        try tx.db.execute(
          """
          INSERT INTO error_minutes (group_id, release_id, minute, count)
          VALUES (\(group.rawValue), \(second.rawValue), 15, \(roseMinCount))
          """)
      }
    }
    let verified = FindingState.verified(byDeploy: DeployID(rawValue: 1), at: now)
    let dismissed = FindingState.dismissed(reason: "x", by: TokenName(rawValue: "a"), at: now)
    let (first, second) = (GroupID(rawValue: 1), GroupID(rawValue: 2))
    #expect(try await groups([(newError(first), verified)]) == ["1 true", "2 false"])
    #expect(
      try await groups([(newError(first), verified)], registered: []) == ["1 false", "2 false"])
    #expect(try await groups([(errorRate(first), verified)]) == ["1 false", "2 false"])
    #expect(
      try await groups([(newError(first), verified), (errorReturned(first), dismissed)])
        == ["1 false", "2 false"])
    // the newest of all is another group's, whichever of the two is verified
    #expect(
      try await groups([(newError(first), verified), (newError(second), .open)]) == [
        "1 true", "2 false",
      ])
    #expect(
      try await groups([(newError(first), .open), (newError(second), verified)]) == [
        "1 false", "2 true",
      ])
    #expect(
      try await groups([
        (newError(first), verified), (newError(second), verified), (errorReturned(second), .open),
      ]) == ["1 true", "2 false"])
  }
}

@Test func theFixedFindingsAreReadByIdWithTheirCommits() async throws {
  try await withStore { store, _ in
    let agent = TokenName(rawValue: "a")
    let commit = try #require(CommitSHA(sha: String(repeating: "c9", count: 20)))
    let read = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let group = try #require(
        try tx.group(
          service: service, fingerprint: "f", title: "t", outcome: .crash, release: release, at: now
        ))
      let ids = try (0..<3).map { _ in
        try tx.openUntracked(
          project: project,
          Untracked(
            subject: .group(group, installs: GroupInstalls(installs: 3, isAtLeast: false)),
            events: 10, exposure: .whole(9), from: now, to: now),
          by: "vigil", at: now)
      }
      // fixed out of id order; the one between them stays open
      for finding in [ids[2], ids[0]] {
        try tx.move(
          finding, to: .fixed(commit: commit, declaredAt: now, by: agent), by: "a", at: now)
      }
      return (fixed: try tx.read.fixedFindings(), ids: ids)
    }
    #expect(read.fixed.map(\.id) == [read.ids[0], read.ids[2]])
    #expect(read.fixed.map(\.commit) == [commit, commit])
    #expect(read.fixed.map(\.declaredAt) == [now, now])
    let haveNoDeploy = read.fixed.allSatisfy { $0.deploys.isEmpty }
    #expect(haveNoDeploy)
  }
}

/// A project's apps are one codebase and register the same commits, so a deploy reads its own service's sessions and
/// fixes, never another service's.
@Test func aServicesWindowsAndFixesAreItsOwn() async throws {
  try await withStore { store, _ in
    let agent = TokenName(rawValue: "a")
    let commit = try #require(CommitSHA(sha: String(repeating: "c9", count: 20)))
    let other = try #require(CommitSHA(sha: String(repeating: "d8", count: 20)))
    let evidence = Evidence(
      service: .app, lookedAt: now, before: Exposure(units: .whole(0), crashed: .whole(0)),
      after: Exposure(units: .whole(0), crashed: .whole(0)),
      unitsToDecide: Sampled(records: 100), unsymbolicated: .none,
      pendingReports: 0)
    let read = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let ios = try tx.ensureService(project: project, name: "ios").id
      let android = try tx.ensureService(project: project, name: "android").id
      #expect(try tx.ensureService(project: project, name: "ios").id == ios)
      var fixed: [ServiceID: [FindingID]] = [:]
      var releases: [ServiceID: ReleaseID] = [:]
      for service in [ios, android] {
        let release = try tx.register(
          service: service, version: "1", build: "1", commits: [commit], at: now)
        releases[service] = release
        try tx.countUnit(service: service, release: release, at: now, weight: Estimated(weight: 1))
        let group = try #require(
          try tx.group(
            service: service, fingerprint: "f", title: "t", outcome: .crash, release: release,
            at: now
          ))
        let report = WaitingReport(
          id: ReportID(rawValue: service.rawValue), projectID: project, serviceID: service,
          releaseID: release, instance: "i", receivedAt: now, kind: .androidExit,
          blobKey: "r\(service.rawValue)", counts: true, launch: launch, attempts: 0,
          unendedReadings: 0)
        _ = try tx.countError(report, in: group)
        let byGroup = try tx.openUntracked(
          project: project,
          Untracked(
            subject: .group(group, installs: GroupInstalls(installs: 1, isAtLeast: false)),
            events: 1, exposure: .whole(9), from: now, to: now),
          by: "vigil", at: now)
        let byRate = try tx.openFinding(
          project: project,
          regression: crashRate(service), deploy: DeployID(rawValue: 1), look: evidence,
          by: "vigil", at: now)
        for finding in [byGroup, byRate] {
          try tx.move(
            finding, to: .fixed(commit: commit, declaredAt: now, by: agent), by: "a", at: now)
        }
        fixed[service] = [byGroup, byRate]
      }
      let minute = now.rawValue / 60_000_000
      let window = minute...minute
      return (
        fixed: try [ios, android].map {
          try tx.read.fixedFindings(service: $0, heldBy: try #require(releases[$0])).map(
            \.finding.id)
        },
        // a release that registered other commits, or none, holds no fix
        others: try [
          tx.register(service: ios, version: "2", build: "2", commits: [other], at: now),
          tx.ensureRelease(service: ios, version: "3", build: "3", at: now),
        ].map { try tx.read.fixedFindings(service: ios, heldBy: $0).map(\.finding.id) },
        expected: [fixed[ios] ?? [], fixed[android] ?? []],
        // another release of the same service would count before the deploy; the other service's does not
        before: try tx.read.exposures(
          service: ios, release: ReleaseID(rawValue: 99), before: window, after: window
        ).before.units
      )
    }
    #expect(read.fixed == read.expected)
    #expect(read.others == [[], []])
    #expect(read.before == .whole(1))
  }
}

/// A crash rate's brief lists the release's crash and hang groups: a logged error ends no session, and an app that
/// logs many would push the crashes out of the list.
@Test func aCrashRateBriefListsCrashesAlone() async throws {
  try await withStore { store, _ in
    let listed = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let outcomes: [Outcome] = [.loggedError, .crash, .hang]
      for (index, outcome) in outcomes.enumerated() {
        let group = try #require(
          try tx.group(
            service: service, fingerprint: "f\(index)", title: outcome.rawValue, outcome: outcome,
            release: release, at: now))
        let report = WaitingReport(
          id: ReportID(rawValue: Int64(index + 1)), projectID: project, serviceID: service,
          releaseID: release,
          instance: "i", receivedAt: now, kind: .androidExit, blobKey: "r\(index)", counts: true,
          launch: launch,
          attempts: 0, unendedReadings: 0)
        _ = try tx.countError(report, in: group)
      }
      let deploy = try tx.insertDeploy(
        of: release, at: now, range: .unknown(reason: .baseline),
        verification: .made(firstLookAt: now))
      return try tx.read.crashGroups(ofReleaseOf: deploy, limit: 10).map(\.title)
    }
    #expect(listed == ["crash", "hang"])
  }
}

/// The deploy that opened a finding still settled it after another deploy's rate reopened it, which changed its
/// evidence: its looks see the finding as theirs.
@Test func aDeployThatOpenedAFindingStillSettledItAfterAnotherReopenedIt() async throws {
  try await withStore { store, _ in
    let evidence = Evidence(
      service: .app, lookedAt: now, before: Exposure(units: .whole(0), crashed: .whole(0)),
      after: Exposure(units: .whole(0), crashed: .whole(0)),
      unitsToDecide: Sampled(records: 100), unsymbolicated: .none,
      pendingReports: 0)
    let settled = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let group = GroupID(rawValue: 1)
      let finding = try tx.openFinding(
        project: project, regression: newError(group), deploy: DeployID(rawValue: 1),
        look: evidence, by: "vigil", at: now)
      try tx.standFor(
        .regression(errorRate(group), deploy: DeployID(rawValue: 2)), finding: finding)
      return try (1...3).map { try tx.read.hasSettled(finding, by: DeployID(rawValue: $0)) }
    }
    // the reopening deploy logs its recurrence where it reopens, which settles it then
    #expect(settled == [true, false, false])
  }
}

/// A debug launch's report, still waiting for the worker, holds no production deploy's verdict back: it counts toward
/// no rule, and only a production sender's waiting report is counted.
@Test func aWaitingDebugReportIsNoPendingReportOfItsRelease() async throws {
  try await withStore { store, _ in
    let pending = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      for (key, counts) in [("debug", false), ("production", true)] {
        _ = try tx.insertReport(
          service: service, release: release, instance: "i", at: now, kind: .androidExit,
          dedupeKey: key, loggedAt: nil, blobKey: "reports/\(key)", counts: counts,
          launch: tx.insertLaunch(of: release))
      }
      return try tx.read.pendingReports(release: release, minutes: now.minute - 1...now.minute)
    }
    #expect(pending == 1)
  }
}

/// A verdict a stopped server made late says the reports of its window still to be read, not those received after the
/// window ended.
@Test func aPendingReportReceivedPastTheWindowIsNotTheWindows() async throws {
  try await withStore { store, _ in
    let pending = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      for minute in now.minute - 2...now.minute + 1 {
        _ = try tx.insertReport(
          service: service, release: release, instance: "i",
          at: Timestamp(rawValue: minute * 60_000_000), kind: .androidExit, dedupeKey: "\(minute)",
          loggedAt: nil, blobKey: "reports/\(minute)", counts: true,
          launch: tx.insertLaunch(of: release))
      }
      return try tx.read.pendingReports(release: release, minutes: now.minute - 1...now.minute)
    }
    #expect(pending == 2)
  }
}

/// A minute's row sums its runs by release and origin: what was sampled in `count`, `failed` and the histogram, every
/// problem in `problems`, and a run that both failed and passed its budget once. A window reads the other releases
/// before and the deployed one after; a name no run came under for the kept days gives up its place.
@Test func anOperationsMinutesAreReadByWindowAndSwept() async throws {
  try await withStore { store, _ in
    let minute: Int64 = 60_000_000
    let later = now.adding(10 * minute)
    let windows = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let first = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let second = try tx.ensureRelease(service: service, version: "2", build: "2", at: now)
      func count(
        _ name: String, _ release: ReleaseID, at time: Timestamp, failed: Bool = false,
        overBudget: Bool = false, weight: Double? = 4
      ) throws {
        #expect(try tx.operationName(name, service: service) == name)
        try tx.countOperation(
          CountedOperation(
            name: name, durationMicroseconds: 100_000, failed: failed, overBudget: overBudget,
            weight: weight.map(Estimated.init(weight:)), origin: service),
          service: service, release: release, at: time)
      }
      try count("gone", first, at: now)
      try count("pay", first, at: now)
      try count("pay", first, at: now, overBudget: true)
      try count("pay", second, at: later, failed: true, overBudget: true)
      try count("pay", second, at: later, failed: true, weight: nil)
      try count("pay", second, at: later)
      // another release's in the window after is in neither window
      try count("pay", first, at: later, failed: true)
      return try tx.read.operationWindows(
        service: service, release: second, before: now.minute...now.minute + 9,
        after: later.minute...later.minute + 9)
    }
    #expect(windows.map(\.name) == ["gone", "pay"])
    #expect(windows.first?.after == OperationCounts.none)
    let pay = try #require(windows.last)
    let two = Counted(sampled: Sampled(records: 2), estimated: Estimated(weight: 8))
    #expect(pay.before.count == two)
    #expect(pay.before.failed == Sampled(records: 1))
    #expect(pay.before.problems == WholeCount(problems: 1))
    #expect(pay.after.count == two)
    #expect(pay.after.failed == Sampled(records: 1))
    #expect(pay.after.problems == WholeCount(problems: 2))
    #expect(pay.after.durations.weights[durationBucket(of: 100_000)] == 8)
    #expect(
      pay.origins == [
        OriginWindow(
          before: OriginRuns(count: two, failed: Sampled(records: 1)),
          after: OriginSeen(
            origin: service, runs: OriginRuns(count: two, failed: Sampled(records: 1)),
            leastRate: .whole))
      ])
    try await store.write { tx in
      try tx.sweepAll(eventsBefore: now, aggregatesBefore: later)
    }
    let names = try await store.storedValues(["name"], "SELECT name FROM operation_names")
    #expect(names == [["TEXT pay"]])
    let minutes = try await store.storedValues(
      ["minute"], "SELECT DISTINCT minute FROM operation_minutes")
    #expect(minutes == [["INTEGER \(later.minute)"]])
  }
}

/// An untracked group's rate is over its own service's sessions of its week: not another service's, nor a minute's
/// outside it.
@Test func anUntrackedGroupsSessionsAreItsServicesInTheWeek() async throws {
  try await withStore { store, _ in
    let sessions = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let ios = try tx.ensureService(project: project, name: "ios").id
      let android = try tx.ensureService(project: project, name: "android").id
      for (service, minutes) in [(ios, [0, 5, 10]), (android, [5])] as [(ServiceID, [Int64])] {
        let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
        for minute in minutes {
          try tx.countUnit(
            service: service, release: release, at: now.adding(minute * 60_000_000),
            weight: Estimated(weight: 4))
        }
      }
      return try tx.read.exposedUnits(service: ios, minutes: now.minute...now.minute + 9)
    }
    #expect(sessions == Counted(sampled: Sampled(records: 2), estimated: Estimated(weight: 8)))
  }
}

/// The deploy made last is the one a new one follows, though a clock set back since gave it the earlier time: by times, the
/// second here would have no next deploy and watch a window its release no longer served.
@Test func aDeployFollowsTheOneMadeLastThoughTheClockWasSetBack() async throws {
  try await withStore { store, _ in
    let replaced = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let service = try tx.ensureService(project: project, name: "api").id
      let made = try [10, 9, 12].map { minute in
        try tx.insertDeploy(
          of: try tx.ensureRelease(service: service, version: "\(minute)", build: "", at: now),
          at: now.adding(minute * 60_000_000), range: .unknown(reason: .notRegistered),
          verification: .made(firstLookAt: now))
      }
      return try made.map { try tx.read.dueDeploy($0).watched.replacedAt }
    }
    #expect(replaced == [now.adding(9 * 60_000_000), now.adding(12 * 60_000_000), nil])
  }
}

/// A server's runs are read apart by the service whose rate sampled them, and one that sent none in the window is
/// answered all the same, with the least rate it held there.
@Test func anOperationsRunsAreReadByOrigin() async throws {
  try await withStore { store, _ in
    let tenth = try #require(SamplingRate(rawValue: 0.1))
    let (windows, seen) = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let api = try tx.ensureService(project: project, name: "api").id
      let ios = try tx.ensureService(project: project, name: "ios").id
      let lowered = try storedJSON(ServiceSettings.initial.settingRate(tenth, at: now))
      try tx.db.execute("UPDATE services SET settings = \(lowered) WHERE id = \(ios.rawValue)")
      let releases = try ["1", "2"].map {
        try tx.ensureRelease(service: api, version: $0, build: "", at: now)
      }
      let later = now.adding(600_000_000)
      #expect(try tx.operationName("pay", service: api) == "pay")
      for (origin, weight, failed, release, time) in [
        (api, 1.0, true, releases[0], now), (ios, 10.0, false, releases[0], now),
        (ios, 10.0, true, releases[0], now), (api, 1.0, false, releases[1], later),
      ] {
        try tx.countOperation(
          CountedOperation(
            name: "pay", durationMicroseconds: 100_000, failed: failed, overBudget: false,
            weight: Estimated(weight: weight), origin: origin),
          service: api, release: release, at: time)
      }
      let after = later.minute...later.minute
      return (
        try tx.read.operationWindows(
          service: api, release: releases[1], before: now.minute...now.minute, after: after),
        try tx.read.operationOrigins(
          service: api, name: "pay", release: releases[1], minutes: after, origins: [ios])
      )
    }
    func runs(_ sampled: Int, _ estimated: Double, failed: Int) -> OriginRuns {
      OriginRuns(
        count: Counted(
          sampled: Sampled(records: sampled), estimated: Estimated(weight: estimated)),
        failed: Sampled(records: failed))
    }
    let (api, ios) = (ServiceID(rawValue: 1), ServiceID(rawValue: 2))
    let expected = [
      OriginSeen(origin: api, runs: runs(1, 1, failed: 0), leastRate: .whole),
      OriginSeen(origin: ios, runs: .none, leastRate: tenth),
    ]
    #expect(
      windows.first?.origins.map(\.before) == [runs(1, 1, failed: 1), runs(2, 20, failed: 1)])
    #expect(windows.first?.origins.map(\.after) == expected)
    #expect(seen == expected)
  }
}

/// A rate raised while a window runs: its first runs came at the lower one, so the whole window is read at that. One that
/// began once the lower was taken no more is read at the rate that replaced it.
@Test func anOriginsLeastRateIsOfItsWindowsBeginning() async throws {
  try await withStore { store, _ in
    let tenth = try #require(SamplingRate(rawValue: 0.1))
    let hour: Int64 = 3_600_000_000
    let raised = now.adding(hour)
    let rates = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let api = try tx.ensureService(project: project, name: "api").id
      let settings = ServiceSettings.initial.settingRate(tenth, at: now.adding(-2 * rateHeldFor))
        .settingRate(.whole, at: raised)
      try tx.setSettings(settings, of: api)
      let release = try tx.ensureRelease(service: api, version: "1", build: "", at: now)
      return try [now, raised.adding(rateHeldFor + hour)].flatMap { began in
        try tx.read.operationOrigins(
          service: api, name: "pay", release: release,
          minutes: began.minute...began.adding(24 * hour).minute, origins: [api]
        ).map(\.leastRate)
      }
    }
    #expect(rates == [tenth, .whole])
  }
}

/// Two services may run an operation of one name, and a finding is of one of them.
@Test func aFindingOfAnotherServicesOperationHidesNothingAtTheDailyPass() async throws {
  try await withStore { store, _ in
    let (named, unnamed) = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let services = try ["ios", "android"].map {
        try tx.ensureService(project: project, name: $0).id
      }
      for service in services {
        let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
        let name = try tx.operationName("pay", service: service)
        try tx.countOperation(
          CountedOperation(
            name: name, durationMicroseconds: 100_000, failed: true, overBudget: false, weight: nil,
            origin: service), service: service, release: release, at: now)
      }
      func weeks() throws -> [ServiceID] {
        try tx.read.unnamedOperations(
          project: project, minutes: now.minute...now.minute, limit: 9
        ).map(\.service)
      }
      let before = try weeks()
      _ = try tx.openUntracked(
        project: project,
        Untracked(
          subject: .operation(service: services[0], name: "pay"), events: 1, exposure: .whole(1),
          from: now, to: now), by: "vigil", at: now)
      return (before == services, try weeks() == [services[1]])
    }
    #expect(named, "each has a week no finding names")
    #expect(unnamed, "the other's alone, once one has a finding")
  }
}

/// The daily pass leaves a problem to the deploy that has yet to judge it. One that holds its verdict back for a fix
/// alone has found nothing of an older group and may wait past the week read, and `(other)` no verdict judges. An operation's failures are
/// named by a finding of its failures alone.
@Test func aProblemIsHeldBackOnlyByADeployYetToJudgeIt() async throws {
  try await withStore { store, _ in
    let evidence = Evidence(
      service: .app, lookedAt: now, before: Exposure(units: .whole(0), crashed: .whole(0)),
      after: Exposure(units: .whole(0), crashed: .whole(0)),
      unitsToDecide: Sampled(records: 100), unsymbolicated: .none,
      pendingReports: 0)
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let first = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let second = try tx.ensureRelease(service: service, version: "2", build: "2", at: now)
      _ = try tx.insertDeploy(
        of: first, at: now, range: .unknown(reason: .baseline),
        verification: .made(firstLookAt: now))
      _ = try tx.insertDeploy(
        of: second, at: now, range: .unknown(reason: .notRegistered),
        verification: .made(firstLookAt: now))
      let group = try #require(
        try tx.group(
          service: service, fingerprint: "f", title: "t", outcome: .crash, release: first, at: now))
      let new = try #require(
        try tx.group(
          service: service, fingerprint: "n", title: "t", outcome: .crash, release: second, at: now)
      )
      for group in [group, new] {
        _ = try tx.countErrors(
          1, in: group, release: second, instance: "i", launch: nil, at: now)
      }
      for name in ["pay", otherOperations] {
        #expect(try tx.operationName(name, service: service) == name)
        try tx.countOperation(
          CountedOperation(
            name: name, durationMicroseconds: 100_000, failed: true, overBudget: false, weight: nil,
            origin: service), service: service, release: second, at: now)
      }
      let operations = ["pay", otherOperations]
      /// What no deploy holds back and no finding names: each as the project's list has it and as it is by itself.
      func open() throws -> [String] {
        let minutes = now.minute...now.minute + 9
        let listed =
          try tx.read.unnamedGroups(project: project, minutes: minutes, limit: 9).map {
            "group \($0.group.rawValue)"
          } + tx.read.unnamedOperations(project: project, minutes: minutes, limit: 9).map(\.name)
        let alone =
          try [group, new].filter {
            try tx.read.isLeftToTheDailyPass(
              .group($0, installs: GroupInstalls(installs: 1, isAtLeast: false)))
          }.map { "group \($0.rawValue)" }
          + operations.filter {
            try tx.read.isLeftToTheDailyPass(.operation(service: service, name: $0))
          }
        #expect(alone.sorted() == listed.sorted())
        return listed.sorted()
      }
      #expect(try open() == [otherOperations])
      try tx.setVerification(
        .watching(
          nextLookAt: now, waitsFor: [FindingID(rawValue: 1)], newErrorsLeftOut: .none,
          lastLook: nil),
        of: DeployID(rawValue: 2))
      // a group new in its release is opened by its next look, with the commits that may have brought it
      #expect(try open() == [otherOperations, "group 1", "pay"])
      // but by none where its last look had no room for all of its kind, whatever else it is yet to judge
      for (leftOut, isHeld) in [
        (NewErrorsLeftOut(crashesAndHangs: 1, loggedErrors: 0), false),
        (NewErrorsLeftOut(crashesAndHangs: 0, loggedErrors: 1), true),
      ] {
        try tx.setVerification(
          .watching(nextLookAt: now, waitsFor: [], newErrorsLeftOut: leftOut, lastLook: nil),
          of: DeployID(rawValue: 2))
        #expect(try open() == [otherOperations] + (isHeld ? [] : ["group 2"]))
      }
      try tx.setVerification(
        .watching(
          nextLookAt: now, waitsFor: [FindingID(rawValue: 1)], newErrorsLeftOut: .none,
          lastLook: nil),
        of: DeployID(rawValue: 2))

      _ = try tx.openFinding(
        project: project,
        regression: .duration(
          operation: OperationName(service: service, name: "pay"), p95BeforeMicroseconds: 100_000,
          p95AfterMicroseconds: 400_000, runs: Sampled(records: 500)),
        deploy: DeployID(rawValue: 1), look: evidence, by: "vigil", at: now)
      #expect(try open() == [otherOperations, "group 1", "pay"])
      // what came before its deploy's minute is in none of its windows, so no verdict is left to judge it
      try tx.db.execute("UPDATE deploys SET at = \(now.adding(60_000_000).rawValue) WHERE id = 2")
      #expect(try open().contains("group 2"))
      try tx.setVerification(.made(firstLookAt: now), of: DeployID(rawValue: 2))
      let all = [otherOperations, "group 1", "group 2", "pay"]
      #expect(try open() == all)
      // nor is one judged by a deploy that has decided
      try tx.db.execute("UPDATE deploys SET at = \(now.rawValue) WHERE id = 2")
      #expect(try !open().contains("group 2"))
      try tx.setVerification(
        .decided(verdict: .pass, evidence: evidence, found: .nothing), of: DeployID(rawValue: 2))
      #expect(try open() == all)
      let failures = FindingSubject.operation(service: service, name: "pay", rule: .failureRate)
      #expect(try tx.read.latestFinding(project: project, subject: failures) == nil)
      // the failures a week found and those a verdict finds are one fault, so one finding
      _ = try tx.openUntracked(
        project: project,
        Untracked(
          subject: .operation(service: service, name: "pay"), events: 1, exposure: .whole(4),
          from: now, to: now), by: "vigil", at: now)
      #expect(try !open().contains("pay"))
      #expect(
        try tx.read.latestFinding(project: project, subject: failures)?.id == FindingID(rawValue: 2)
      )

      func past(from: Int64) throws -> [String]? {
        try tx.read.newestPastTheOperationNames(of: service, minutes: from...from + 9, limit: 3)
      }
      #expect(try past(from: now.minute) != nil)
      #expect(try past(from: now.minute + 1) == nil)
    }
  }
}

/// A project's day is one row, its services' together, beside what each stored by the service whose rate sampled it; each goes
/// with the days that the sweep takes.
@Test func aProjectsDayIsCountedWholeAndByServiceAndOrigin() async throws {
  try await withStore { store, _ in
    let day: Int64 = 86_400_000_000
    @Sendable func use(_ rows: Int, sampled: Int = 0) -> DayUse {
      var use = DayUse.none
      use.add(rows: sampled, bytes: 10 * sampled, isSampled: true)
      use.add(rows: rows - sampled, bytes: 0, isSampled: false)
      return use
    }
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let api = try tx.ensureService(project: project, name: "api").id
      let ios = try tx.ensureService(project: project, name: "ios").id
      func add(
        _ uses: [(origin: ServiceID, use: DayUse)], of service: ServiceID, at time: Timestamp
      ) throws {
        _ = try tx.addToDay(
          uses, of: service, project: project, tx.read.projectDay(time.day, of: project), at: time)
      }
      try add([(api, use(50, sampled: 3)), (ios, use(20, sampled: 20))], of: api, at: now)
      try add([(api, use(7, sampled: 2))], of: api, at: now)
      try add([(ios, use(100))], of: ios, at: now)
      try add([(ios, use(1))], of: api, at: now.adding(-day))
      try add([(api, .none)], of: api, at: now.adding(-2 * day))
      let today = try tx.read.serviceDays(now.day, of: project)
      #expect(today.map(\.service) == ["api", "api", "ios"])
      #expect(today.map(\.origin) == ["api", "ios", "ios"])
      #expect(today.map(\.use) == [use(57, sampled: 5), use(20, sampled: 20), use(100)])
      #expect(try tx.read.projectDay(now.day, of: project).rows == 177)
      #expect(try tx.read.projectDay(now.day, of: project).bytes == 250)
      #expect(try tx.read.projectDay(now.day - 1, of: project).rows == 1)
      try tx.sweepAll(eventsBefore: now, aggregatesBefore: now)
      #expect(try tx.read.projectDay(now.day - 1, of: project).rows == 0)
      #expect(try tx.read.serviceDays(now.day - 1, of: project).isEmpty)
      #expect(try tx.read.serviceDays(now.day, of: project) == today)
    }
  }
}

/// Any copy of an app can make a group with every crash it sends, and each group is kept for as long as its counts are.
@Test func aProjectsDayMakesAMostOfNewGroups() async throws {
  try await withStore { store, _ in
    let day: Int64 = 86_400_000_000
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let other = try #require(try tx.insertProject(slug: "b"))
      func group(
        _ fingerprint: String, of name: String = "ios", in project: ProjectID = project,
        at time: Timestamp = now
      ) throws -> GroupID? {
        let service = try tx.ensureService(project: project, name: name).id
        return try tx.group(
          service: service, fingerprint: fingerprint, title: fingerprint, outcome: .crash,
          release: try tx.ensureRelease(service: service, version: "1", build: "1", at: time),
          at: time)
      }
      let first = try #require(try group("1"))
      for number in 2..<maxNewGroupsPerDay { _ = try #require(try group("\(number)")) }
      _ = try #require(try group("the last", of: "api"))
      #expect(try tx.read.newGroups(on: now.day, of: project) == maxNewGroupsPerDay)
      #expect(try group("one more") == nil)
      #expect(try group("one more", of: "api") == nil, "the day is the project's")
      #expect(try group("1") == first, "one that is there is no new one")
      #expect(try group("one more", in: other) != nil)
      // what is stored of the day changes nothing of it
      let api = try tx.ensureService(project: project, name: "api").id
      var use = DayUse.none
      use.add(rows: 1, bytes: 1, isSampled: false)
      _ = try tx.addToDay(
        [(api, use)], of: api, project: project, tx.read.projectDay(now.day, of: project), at: now)
      #expect(try tx.read.newGroups(on: now.day, of: project) == maxNewGroupsPerDay)
      #expect(try tx.read.projectDay(now.day, of: project).rows == 1)
      #expect(try group("one more", at: now.adding(day)) != nil)
    }
  }
}

/// Of the errors in no group those that lacked a file may be of a group that is there, and one that the day had no room for
/// a group of is of none.
@Test func theErrorsThatLackedAFileAreCountedApartFromThoseWithNoRoomForAGroup() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let service = try tx.ensureService(project: project, name: "ios").id
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      let file = NamedDebugID(DebugID(kind: .machO, id: "aa"), binary: "Shop")
      _ = try tx.countUnsymbolicated(2, of: release, at: now, missing: [file], enough: 9)
      _ = try tx.countUnsymbolicated(5, of: release, at: now, missing: [], enough: 9)
      let minutes = now.minute...now.minute
      #expect(try tx.read.errorsLackingAFile(of: service, minutes: minutes) == 2)
      let all = try tx.read.unsymbolicated(release: release, minutes: minutes)
      #expect(all.errors == 7)
      #expect(all.missing.count == 1)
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

/// What the status sets beside a service's newest deploy is that service's alone: the events of its other releases
/// before, of the deployed one after, and its open findings.
@Test func theStatusReadsOneServicesDeployErrorsAndFindings() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      let api = try tx.ensureService(project: project, name: "api").id
      let ios = try tx.ensureService(project: project, name: "ios").id
      #expect(try tx.read.newestDeploy(of: ios) == nil)
      var releases: [ReleaseID] = []
      for (service, version) in [(ios, "1"), (ios, "2"), (api, "9")] {
        let release = try tx.ensureRelease(service: service, version: version, build: "", at: now)
        releases.append(release)
        _ = try tx.insertDeploy(
          of: release, at: now, range: .unknown(reason: .notRegistered),
          verification: .made(firstLookAt: now))
        let group = try #require(
          try tx.group(
            service: service, fingerprint: version, title: "t", outcome: .crash, release: release,
            at: now))
        for (minute, count) in [(-1, 3), (0, 40), (9, 500)] as [(Int64, Int)] {
          try tx.db.execute(
            """
            INSERT INTO error_minutes (group_id, release_id, minute, count)
            VALUES (\(group.rawValue), \(release.rawValue), \(now.minute + minute), \(count))
            """)
        }
        _ = try tx.openFinding(
          project: project,
          regression: newError(group), deploy: DeployID(rawValue: Int64(releases.count)),
          look: Evidence(
            service: .app, lookedAt: now, before: Exposure(units: .whole(0), crashed: .whole(0)),
            after: Exposure(units: .whole(0), crashed: .whole(0)),
            unitsToDecide: Sampled(records: 100), unsymbolicated: .none,
            pendingReports: 0), by: "vigil", at: now)
      }
      let newest = try #require(try tx.read.newestDeploy(of: ios))
      #expect(newest.version == "2")
      #expect(newest.release == releases[1])
      let events = try tx.read.errorEvents(
        service: ios, release: releases[1], before: now.minute - 5...now.minute - 1,
        after: now.minute...now.minute + 8)
      #expect(events.before == WholeCount(problems: 3))
      #expect(events.after == WholeCount(problems: 40))
      let open = try tx.read.openFindings(project: project)
      #expect(open.map(\.service) == [api, ios])
      #expect(open.map(\.rule) == ["newError", "newError"])
      #expect(open.map(\.count) == [1, 2])
    }
  }
}

/// The status reads a day of a service's errors by the release and the minute, or it would read every group's of every
/// day kept.
@Test func aServicesErrorsAreFoundByReleaseAndMinute() async throws {
  try await withStore { store, _ in
    let query = errorEventsQuery(
      of: "SELECT id FROM releases WHERE service_id = 1 AND id <> 1", in: 10...20)
    let plan = try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: query)")
    let isSought = plan.flatMap { $0 }.contains {
      $0.contains("INDEX error_minutes_by_time (release_id=? AND minute>? AND minute<?)")
    }
    #expect(isSought, "\(plan)")
  }
}

/// A project's open findings are read at each session's start, beside every project's ever closed.
@Test func openFindingsAreFoundByTheirProject() async throws {
  try await withStore { store, _ in
    let query = openFindingsQuery(project: project)
    let plan = try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: query)")
    let isSought = plan.flatMap { $0 }.contains {
      $0.contains("INDEX findings_open (project_id=?)")
    }
    #expect(isSought, "\(plan)")
  }
}

/// A page past the first goes on in the order the first began: the names by their problems, then by their runs.
@Test func aServicesOperationsAreThoseWithMostProblemsThenMostRunsPageByPage() async throws {
  try await withStore { store, _ in
    let window = Window(from: now, to: now, keptFrom: nil)
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      for (name, runs, failed) in [
        ("browse", 9, 0), ("add", 3, 0), ("pay", 2, 2), ("log in", 5, 1),
      ] {
        #expect(try tx.operationName(name, service: service) == name)
        for run in 0..<runs {
          try tx.countOperation(
            CountedOperation(
              name: name, durationMicroseconds: 1_000, failed: run < failed, overBudget: false,
              weight: Estimated(weight: 1), origin: service),
            service: service, release: release, at: now)
        }
      }
    }
    let pages = try await store.read { tx in
      try [0, 3].map {
        try tx.operationNames(service: service, window: window, skip: $0, limit: 3)
      }
    }
    #expect(pages.map(\.rows) == [["pay", "log in", "browse"], ["add"]])
    #expect(pages.map(\.count) == [4, 4])
  }
}

@Test func aServicesGroupsAreThoseWithMostEventsPageByPage() async throws {
  try await withStore { store, _ in
    let window = Window(from: now, to: now, keptFrom: nil)
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      for (title, events) in [("one", 1), ("three", 3), ("two", 2)] {
        let group = try #require(
          try tx.group(
            service: service, fingerprint: title, title: title, outcome: .crash, release: release,
            at: now))
        for index in 0..<events {
          _ = try tx.countError(
            WaitingReport(
              id: ReportID(rawValue: Int64(index + 1)), projectID: project, serviceID: service,
              releaseID: release, instance: "i", receivedAt: now, kind: .androidExit,
              blobKey: "r\(index)", counts: true, launch: launch, attempts: 0, unendedReadings: 0),
            in: group)
        }
      }
    }
    let pages = try await store.read { tx in
      try [0, 2].map {
        try tx.groups(service: service, window: window, releases: 1, skip: $0, limit: 2)
      }
    }
    let titles = pages.map { $0.rows.map(\.title) }
    #expect(titles == [["three", "two"], ["one"]])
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
        """
        SELECT count AS most FROM error_minutes UNION ALL SELECT events FROM group_releases
        UNION ALL SELECT count FROM group_shares UNION ALL SELECT problems FROM operation_minutes
        """
      ).map { try $0["most"] as Int }
    }
    #expect(counts == Array(repeating: maxStoredCount, count: 5))
  }
}

private func storedOperation(_ trace: String, span: Int, reason: String?) -> StoredOperationInput {
  StoredOperationInput(
    name: "pay", span: SpanRef(traceID: trace, spanID: "\(span)"), parentSpanID: nil,
    startedAt: now, durationMicroseconds: 1_000, outcome: .failed, reason: reason, attributes: [],
    count: 1, weight: Estimated(weight: 1), sampled: true, origin: service, isRoot: true,
    counts: true, isProblem: true)
}

/// Why it failed is counted most first, each reason with the trace of the problem that arrived last of it.
@Test func anOperationsReasonsAreMostFirstEachWithItsNewestTrace() async throws {
  try await withStore { store, _ in
    let window = Window(from: now, to: now, keptFrom: nil)
    let reasons = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      for (index, reason) in ["http 500", "timeout", "timeout"].enumerated() {
        _ = try tx.insertOperation(
          storedOperation("t\(index)", span: index, reason: reason), service: service,
          release: release, instance: "i", receivedAt: now)
      }
      return try tx.read.problemReasons(service: service, name: "pay", window: window, limit: 5)
    }
    #expect(reasons.map(\.reason) == ["timeout", "http 500"])
    #expect(reasons.map(\.kept) == [2, 1])
    #expect(reasons.map(\.newestTraceID) == ["t2", "t0"])
  }
}

/// A client names its trace's id, so another project's may be the same and any number of rows stand under one: a trace is
/// read in the services asked for, in each the first to arrive, and says that there are more.
@Test func aTraceIsReadInItsServicesUpToItsBoundInEach() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      for (slug, rows) in [("a", 1), ("b", maxTraceRows + 1)] {
        let project = try #require(try tx.insertProject(slug: slug))
        let service = try tx.ensureService(project: project, name: "ios").id
        let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
        for index in 0..<rows {
          _ = try tx.insertOperation(
            storedOperation("0a", span: index, reason: slug), service: service, release: release,
            instance: "i", receivedAt: now)
        }
      }
    }
    let (one, other, both) = try await store.read { tx in
      let services = [ServiceID(rawValue: 1), ServiceID(rawValue: 2)]
      return (
        try tx.trace("0a", services: [services[0]]), try tx.trace("0a", services: [services[1]]),
        try tx.trace("0a", services: services)
      )
    }
    #expect(one.operations.map(\.reason) == ["a"])
    #expect(!one.hasMore)
    #expect(other.operations.map(\.spanID) == (0..<maxTraceRows).map(String.init))
    #expect(other.hasMore)
    #expect(both.operations.count == maxTraceRows + 1)
    #expect(both.hasMore)
  }
}

/// How many lines were left out at a page's first time counts those the page's filter takes alone, or the page after it
/// would leave out lines no page showed.
@Test func aPagesSkippedLinesAreThoseOfItsFilter() async throws {
  try await withStore { store, _ in
    let window = Window(from: now, to: now.adding(1_000_000), keptFrom: nil)
    let pages = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      for (severity, message) in [
        (Severity.info, "a"), (.warn, "b"), (.error, "c"), (.info, "d"), (.warn, "e"),
      ] {
        _ = try tx.insertLine(
          Line(at: now, severity: severity, message: message), weight: Estimated(weight: 1),
          contextOf: nil, service: service, release: release, instance: "i", counts: true,
          receivedAt: now)
      }
      return try [nil, [Severity.warn, .error]].map {
        try tx.read.linePage(
          service: service, LineFilter(severities: $0, instance: nil, attribute: nil, text: nil),
          window: window, skip: 2, limit: 1)
      }
    }
    #expect(pages.map(\.skippedAtItsFirst) == [2, 2])
    let messages = pages.map { $0.lines.map(\.message) }
    #expect(messages == [["c", "d"], ["e"]])
  }
}
