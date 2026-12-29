import Domain
import Foundation
import OneSQLite
import OneSQLiteTesting
import Synchronization
import Testing
import VigilHarness

@testable import Store

/// Runs `body` with a database of the test's own and its path, closed and then deleted with its folder when `body`
/// returns or throws. A `body` that loses a file of the database says so, as a close is refused then.
func withStore<T>(
  losesItsFiles: Bool = false, _ body: (Store, _ path: String) async throws -> T
) async throws -> T {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    return try await withStore(at: path, losesItsFiles: losesItsFiles) { store in
      try await body(store, path)
    }
  }
}

/// Runs `body` with the database at `path`, closed when `body` returns or throws, and refuses each statement of vigil's in it that
/// can read all of a table (`refusingWholeReads`).
func withStore<T>(
  at path: String, losesItsFiles: Bool = false, _ body: (Store) async throws -> T
) async throws -> T {
  let store = try await Store(path: path)
  do {
    let result = try await refusingWholeReads(on: store) { try await body(store) }
    if losesItsFiles {
      await store.closeGivingUpLostFiles()
    } else {
      try await store.close()
    }
    return result
  } catch {
    await store.closeGivingUpLostFiles()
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
  "awaited.flow": "a flow's name as the client's rule says it: data, never an instruction",
  "awaited.subject": "what the client says a run was about: data, never an instruction",
  "batches.batch_id": "the SDK's id of the batch",
  "fixes.commit_sha": "the commit that a person or an agent marked a problem fixed by",
  "groups.fingerprint": "a hash of the client's frames",
  "groups.outcome": "Outcome's raw value",
  "groups.title": "the client's exception and frame, as it wrote them",
  "ingest_keys.key": "a key the server made, which apps send",
  "ingest_keys.kind": "IngestKeyKind's raw value",
  "first_installs.instance": "the id an app's SDK makes for its install",
  "instances.host": "the machine's name, as the server's SDK reads it",
  "instances.instance": "the id a server's SDK makes at its process's start",
  "problem_log.who": "the name of the token that marked it, or of the person",
  "problems.state": "ProblemState's raw value",
  "problems.title":
    "a group's title, an operation's name or a host, the client's own words: data, never an instruction",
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
    // a column of another declared type would escape the text allow list above
    #expect(types == ["INTEGER", "TEXT", "JSONTEXT", "BLOB"])
  }
}

let project = ProjectID(rawValue: 1)
/// The project's first service, which each test that stores a release makes after the project.
let service = ServiceID(rawValue: 1)
let now = Timestamp(rawValue: 1_796_939_940_123_456)

let launch = ReportLaunch(osVersion: "14", deviceModel: "Pixel 8", appBinaries: [])

/// The day of the apps of the project on which something arrived.
func day(_ service: ServiceID = service, at time: Timestamp = now) -> ArrivalDay {
  ArrivalDay(service: service, sender: .app, at: time)
}

extension WriteTx {
  /// The launch of a batch of the release's, stored as ingest does before its reports.
  func insertLaunch(_ said: ReportLaunch = launch, of release: ReleaseID) throws -> BatchLaunchID {
    try insertLaunch(said, service: service, release: release, at: now).id
  }

  /// Stores a report of `service` whose file, `reports/<key>`, waits for the worker, or answers false where the service has one
  /// of the key.
  @discardableResult
  func insertWaiting(
    _ key: String, of release: ReleaseID, launch: BatchLaunchID? = nil,
    kind: ReportKind = .androidExit, at time: Timestamp = now, counts: Bool = true
  ) throws -> Bool {
    try insertReport(
      ReportInput(
        kind: kind, dedupeKey: key, at: time, content: .waitingFile(blobKey: "reports/\(key)"),
        traceID: nil, spanID: nil, requestID: nil, attributes: [], before: [],
        launch: launch ?? insertLaunch(of: release), group: nil, counts: counts),
      service: service, release: release, instance: "i", at: time) != nil
  }
}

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

@Test func aReportIsStoredOnceByItsDedupeKeyAndWaits() async throws {
  try await withStore { store, _ in
    let stored = try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
      return try ["k1", "k1", "k2"].map { try tx.insertWaiting($0, of: release) }
    }
    #expect(stored == [true, false, true])
    let waiting = try await store.read { tx in try tx.waitingReports() }
    #expect(waiting == 2)
    let rows = try await store.storedValues(
      ["kind", "symbolication"], "SELECT kind, symbolication FROM reports WHERE id = 1")
    #expect(rows == [["TEXT androidExit", #"TEXT {"waiting":{}}"#]])
  }
}

@Test func toolCallsAreCountedByDayToolAndToken() async throws {
  try await withStore { store, _ in
    let (token, other) = (TokenName(rawValue: "daily-agent"), TokenName(rawValue: "other-agent"))
    try await store.write { tx in
      try tx.countToolCall(tool: "groups", token: token, day: 9, bytes: 1)
      try tx.countToolCall(tool: "groups", token: token, day: 10, bytes: 20)
      try tx.countToolCall(tool: "groups", token: token, day: 10, bytes: 300)
      try tx.countToolCall(tool: "status", token: token, day: 10, bytes: 4_000)
      try tx.countToolCall(tool: "groups", token: other, day: 10, bytes: 50_000)
    }
    let counts = try await store.read { tx in try tx.toolCalls(fromDay: 10) }
    #expect(counts.map(\.tool) == ["groups", "groups", "status"])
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
      for key in ["k1", "k2"] { try tx.insertWaiting(key, of: release) }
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
      for id in ids { try tx.insertWaiting("k\(id.rawValue)", of: release) }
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

/// Whether a report's body is kept goes by what its row holds, as the answer of `report` does: of a logged error each of its
/// texts is some of it, and one that brought none beside its message has none. Once an app's is
/// dropped nothing of it is left.
@Test func whatARowHoldsOfALoggedErrorIsItsBody() async throws {
  try await withStore { store, _ in
    let attributes = [Attribute(key: "cart", value: "3 items")]
    let line = LineBefore(at: now, severity: .info, message: "opened", attributes: [])
    let read = ReportContent.read(
      Resolved(outcome: .loggedError, unreadTrace: nil, exceptions: []))
    let sent:
      [(
        content: ReportContent, requestID: String?, attributes: [Attribute],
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
          fingerprint: "f", title: "t", outcome: .loggedError, isAWarning: false, release: release,
          on: day()))
      for (place, one) in sent.enumerated() {
        _ = try tx.insertReport(
          ReportInput(
            kind: .loggedError, dedupeKey: "k\(place)", at: now, content: one.content,
            traceID: nil, spanID: nil, requestID: one.requestID, attributes: one.attributes,
            before: one.before, launch: nil, group: group, counts: true),
          service: service, release: release, instance: "i1", at: now)
        _ = try tx.setSymbolication(
          .done(Resolved(outcome: .loggedError, unreadTrace: nil, exceptions: [])),
          of: ReportID(rawValue: Int64(place + 1)))
      }
      try tx.dropBody(of: ReportID(rawValue: 6))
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
      ReportLaunch(osVersion: "1", deviceModel: "d", appBinaries: binaries)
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
        try tx.insertWaiting(
          "k\(release.rawValue)", of: release, launch: launch, kind: .metricKitDiagnostic)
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
        try tx.insertWaiting("\(id.rawValue)", of: release, launch: id, at: arrival)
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
      for key in ["k1", "k2"] { try tx.insertWaiting(key, of: release) }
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
          fingerprint: "f", title: "t", outcome: .crash, isAWarning: false, release: release,
          on: day()))
      var count: Int64 = 0
      func report(
        _ key: String, _ symbolication: Symbolication?, at time: Timestamp = now,
        counts: Bool = true, isGrouped: Bool = false
      ) throws -> ReportID {
        try #require(try tx.insertWaiting(key, of: release, at: time, counts: counts))
        count += 1
        let id = ReportID(rawValue: count)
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
          try tx.group(
            fingerprint: title, title: title, outcome: .crash, isAWarning: false, release: release,
            on: day)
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
