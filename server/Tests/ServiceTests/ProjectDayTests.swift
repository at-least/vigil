import AgentAnswers
import Blobs
import Domain
import Foundation
import Reports
import Synchronization
import Testing
import VigilHarness
import VigilWire

@testable import Findings
@testable import Ingest
@testable import Service
@testable import Store

private let day: Int64 = 86_400_000_000
private let now = Timestamp(rawValue: 20_000 * day + day / 2)
private let shop = ProjectID(rawValue: 1)
private let at = Date(timeIntervalSince1970: 1_728_000_000)
private let trace = String(repeating: "a", count: 32)

/// The rows and the bytes that take a project's day to the share of it that is for everything, and past it whole.
private let share = shareForEverything
private let shares: [(rows: Int, bytes: Int)] = [
  (Int(holding: Double(rowsPerProjectDay) * share), 1),
  (1, Int(holding: Double(bytesPerProjectDay) * share)),
]

extension Service {
  /// Counts rows and bytes on the day of a service of the project, its app unless given, as batches before the test's.
  fileprivate func use(
    rows: Int, bytes: Int, isSampled: Bool = true, by service: String = "android",
    of project: ProjectID = shop, at time: Timestamp = now
  ) async throws {
    try await store.write { tx in
      let app = try tx.ensureService(project: project, name: service).id
      var use = DayUse.none
      use.add(rows: rows, bytes: bytes, isSampled: isSampled)
      _ = try tx.addToDay(
        [(app, use)], of: app, project: project, tx.read.projectDay(time.day, of: project), at: time
      )
    }
  }

  fileprivate func send(
    _ records: [API.BatchRecord], id: String = UUID().uuidString, to project: ProjectID = shop,
    environment: API.Environment = .production, sampled: Bool = true, at time: Timestamp = now
  ) async throws -> StoredBatch {
    let input = API.SendRecords.Input(
      batchID: id, launch: launch(environment, sampled: sampled), launchStart: sampled,
      records: records)
    guard
      case .stored(let stored) = try await ingest(try plan(input), project: project, now: time).0
    else { throw NotStored() }
    return stored
  }

  fileprivate func count(_ table: String, by first: String = "rowid") async throws -> Int {
    try await store.storedRows(table, [], by: first).count
  }

  fileprivate func bodies() throws -> Int {
    try FileManager.default.subpathsOfDirectory(atPath: blobs.root.path)
      .count { $0.hasPrefix("reports/") && $0.split(separator: "/").count > 6 }
  }

  fileprivate func room(of project: ProjectID = shop, at time: Timestamp = now) async throws
    -> DayRoom
  {
    try await store.read { tx in try tx.projectDay(time.day, of: project).room }
  }
}

private struct NotStored: Error {}

private func launch(_ environment: API.Environment = .production, sampled: Bool = true)
  -> API.Launch
{
  API.Launch(
    installID: "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f", version: "2", build: "1",
    environment: environment, osVersion: "16", deviceModel: "Pixel 10",
    platform: .android(API.AndroidBuild()), sampled: sampled, rate: 1, threshold: .info)
}

private func line(_ message: String, contextOf: Int? = nil, trace: String? = nil)
  -> API.BatchRecord
{
  .line(
    API.LogLine(
      at: at, severity: .info, message: message, attributes: [], traceID: trace,
      spanID: trace.map { _ in "b7ad6b7169203331" }, contextOf: contextOf))
}

private func operation(_ name: String, _ outcome: API.OperationOutcome, trace: String)
  -> API.BatchRecord
{
  .operation(
    API.Operation(
      name: name, traceID: trace, spanID: "b7ad6b7169203331", parentSpanID: nil, start: at,
      durationMs: 1, outcome: outcome, reason: nil, attributes: [], count: 1))
}

/// A crash of a build that R8 did not process, whose group needs no file.
private func crash(
  _ pid: Int, file: String = "Cart.kt", followedBy rest: String = "", at time: Date = at
) -> API.BatchRecord {
  .androidExit(
    API.AndroidExit(
      reason: 4, status: 0, importance: 100, pssKB: 0, rssKB: 0, at: time, processName: "p",
      pid: pid,
      javaStackTrace:
        "java.lang.IllegalStateException: gone\n\tat app.shop.Cart.save(\(file):8)\n\(rest)")
  )
}

/// Past the share that is for everything only a problem is stored, with the lines in its trace or sent as its context,
/// by the rows and by the bytes alike; the rest is counted.
@Test(arguments: shares)
func pastTheShareForEverythingADayStoresProblemsWithTheirLinesAlone(_ full: (rows: Int, bytes: Int))
  async throws
{
  try await withService { service, _, _ in
    try await service.use(rows: full.rows, bytes: full.bytes)
    #expect(try await service.room() == .problemsAlone)
    let other = String(repeating: "c", count: 32)
    let stored = try await service.send([
      operation("pay", .failed, trace: trace), line("in the failure", trace: trace),
      operation("open", .ok, trace: other), line("in the run", trace: other), line("of the launch"),
    ])
    #expect(stored.operations == 1)
    #expect(stored.pastDay == 3, "the run that ended ok, its line and the launch's")
    let lines = try await service.store.storedRows("lines", ["message"])
    #expect(lines == [["TEXT in the failure"]])
    let counted = try await service.store.storedRows(
      "operation_minutes", ["name", "count"], by: "name")
    #expect(counted == [["TEXT open", "INTEGER 1"], ["TEXT pay", "INTEGER 1"]])
    #expect(try await service.count("exposure_minutes") == 1)
    // an install outside the sample sends its problems alone, and names the lines that come with each
    let outside = try await service.send(
      [
        crash(1), line("beside the crash", contextOf: 0),
        operation("pay", .failed, trace: String(repeating: "d", count: 32)),
        line("beside the failure", contextOf: 2),
      ], sampled: false)
    #expect(outside.reports == 1)
    #expect(outside.operations == 1)
    #expect(outside.lines == 2)
    #expect(outside.pastDay == 0)
  }
}

/// A loop's lines take what is set aside for everything and no more, so a crash after them is stored with its body.
@Test func aCrashAfterAFloodOfLinesIsStored() async throws {
  try await withService { service, _, _ in
    let flood = (0..<400).map { line("again \($0)") }
    try await service.use(rows: shares[0].rows - 500, bytes: 0)
    let reached = [
      try await service.send(flood), try await service.send(flood), try await service.send(flood),
    ]
    #expect(
      reached.map(\.lines) == [400, 400, 0], "the batch that reaches the bound is stored whole")
    #expect(reached.map(\.dayReached) == [[], [.problemsAlone], []], "said once")
    let crashed = try await service.send(
      [crash(1), line("before it", contextOf: 0)], sampled: false)
    #expect(crashed.reports == 1)
    #expect(crashed.lines == 1)
    // an install in the sample names no lines of a crash, so they went with the flood
    let inTheSample = try await service.send([
      line("before it"), crash(2, at: at.addingTimeInterval(1)),
    ])
    #expect(inTheSample.reports == 1)
    #expect(inTheSample.lines == 0)
    #expect(try service.bodies() == 2)
    _ = try await service.symbolicateNext(now: now)
    #expect(try await service.count("groups") == 1)
  }
}

/// Past the whole number nothing of a batch is stored but its counts: a crash is counted in its session, its release and
/// its group, and one whose group a symbol file would tell in its session and its release.
@Test(arguments: [(rowsPerProjectDay, 1), (1, bytesPerProjectDay)])
func aCrashPastTheDaysWholeNumberIsCountedInItsReleaseAndGroup(_ full: (rows: Int, bytes: Int))
  async throws
{
  try await withService { service, _, _ in
    // read by the worker: its group is the one that a crash past the day is counted in
    _ = try await service.send([crash(1)])
    _ = try await service.symbolicateNext(now: now)
    try await service.use(rows: full.rows, bytes: full.bytes)
    #expect(try await service.room() == .countsAlone)
    let before = try await service.store.storedRows("project_days", ["rows", "bytes"])
    let stored = try await service.send([
      crash(2, at: at.addingTimeInterval(1)), operation("pay", .failed, trace: trace),
      line("of the launch"),
      crash(3, file: "r8-map-id-" + String(repeating: "7", count: 64)),
    ])
    #expect(stored.reports == 0)
    #expect(stored.operations == 0)
    #expect(stored.lines == 0)
    #expect(stored.pastDay == 4)
    #expect(stored.session)
    #expect(try service.bodies() == 1, "that of the crash before")
    #expect(try await service.count("reports") == 1)
    #expect(try await service.count("batch_launches") == 1)
    #expect(
      try await service.store.storedRows("group_releases", ["group_id", "events"])
        == [["INTEGER 1", "INTEGER 2"]])
    #expect(
      try await service.store.storedRows("unsymbolicated_minutes", ["count"]) == [["INTEGER 1"]])
    #expect(
      try await service.store.storedRows("exposure_minutes", ["units_sampled", "crashed_sampled"])
        == [["INTEGER 2", "INTEGER 3"]])
    #expect(
      try await service.store.storedRows("operation_minutes", ["name", "problems"], by: "name")
        == [["TEXT pay", "INTEGER 1"]])
    let after = try await service.store.storedRows("project_days", ["rows", "bytes"])
    #expect(after == before, "what is only counted takes nothing of the day")
  }
}

/// Whoever has an app's key can send a report that is none, and a later SDK one that this vigil cannot read: nothing counts it,
/// so its batch says why.
@Test func aReportThatCannotBeReadOnAFullDayIsToldWithItsReason() async throws {
  try await withService { service, _, _ in
    try await service.use(rows: rowsPerProjectDay, bytes: 0)
    let input = API.SendRecords.Input(
      batchID: UUID().uuidString, launch: launch(), launchStart: true,
      records: [crash(1), crash(2)])
    var plan = try plan(input)
    plan.reports[1].body = Data("{}".utf8)
    guard case .stored(let stored) = try await service.ingest(plan, project: shop, now: now).0
    else { throw NotStored() }
    #expect(stored.pastDay == 1)
    #expect(stored.pastDayUnread == [.notAnExitRecord])
    #expect(
      try await service.store.storedRows("group_releases", ["events"]) == [["INTEGER 1"]])
  }
}

/// The day is the server's, UTC: what came past one is counted, and the next stores again.
@Test func theNextDayStoresAgain() async throws {
  try await withService { service, _, _ in
    try await service.use(rows: rowsPerProjectDay, bytes: 0)
    let last = Timestamp(rawValue: 20_001 * day - 1)
    #expect(try await service.send([line("late")], at: last).lines == 0)
    #expect(try await service.send([line("early")], at: last.adding(1)).lines == 1)
    #expect(try await service.room(at: last.adding(1)) == .everything)
  }
}

@Test func aFullProjectLeavesAnotherItsWholeDay() async throws {
  try await withService { service, _, _ in
    let notes = try await service.store.write { tx in
      try #require(try tx.insertProject(slug: "notes"))
    }
    try await service.use(rows: rowsPerProjectDay, bytes: 0)
    #expect(try await service.send([line("of the full one"), crash(1)]).lines == 0)
    let stored = try await service.send([line("of the other"), crash(1)], to: notes)
    #expect(stored.lines == 1)
    #expect(stored.reports == 1)
  }
}

/// An SDK sends a batch again whose answer it did not get, also one of a full day: its counts are not added twice.
@Test func aBatchSentAgainInAFullDayIsCountedOnce() async throws {
  try await withService { service, _, _ in
    try await service.use(rows: rowsPerProjectDay, bytes: 0)
    _ = try await service.send(
      [crash(1), operation("pay", .failed, trace: trace)],
      id: "0a1b2c3d-0000-4000-8000-000000000001")
    await #expect(throws: NotStored.self) {
      _ = try await service.send(
        [crash(1), operation("pay", .failed, trace: trace)],
        id: "0a1b2c3d-0000-4000-8000-000000000001")
    }
    #expect(try await service.store.storedRows("error_minutes", ["count"]) == [["INTEGER 1"]])
    #expect(
      try await service.store.storedRows("operation_minutes", ["problems"], by: "name") == [
        ["INTEGER 1"]
      ])
  }
}

/// Counted nowhere, a debug build's batch takes room on the disk like any other, and none of a full day's.
@Test func aDebugBuildsBatchUsesTheDayAndIsLeftOutOfAFullOne() async throws {
  try await withService { service, _, _ in
    let sent = [line("one"), crash(1), operation("pay", .ok, trace: trace)]
    let first = try await service.send(sent, environment: .debug)
    #expect(first.lines == 1)
    let used = try await service.store.read { tx in try tx.projectDay(now.day, of: shop) }
    #expect(used.rows == 4, "the line, the report, its launch and the operation")
    #expect(used.bytes > 0)
    try await service.use(rows: rowsPerProjectDay, bytes: 0)
    let second = try await service.send(
      [line("two"), crash(2), operation("pay", .ok, trace: String(repeating: "b", count: 32))],
      environment: .debug)
    #expect(second.pastDay == 3)
    #expect(second.reports + second.lines + second.operations == 0)
    #expect(try await service.count("groups") == 0)
    #expect(try await service.count("exposure_minutes") == 0)
    #expect(try await service.count("operation_minutes", by: "name") == 0)
  }
}

/// A server's parts are taken by what they hold: past the share one with a problem is stored whole and another counted, and
/// past the whole number its logged errors and its problems are counted under their names.
@Test func aServersPartIsStoredWhileTheDayHasRoomForWhatItHolds() async throws {
  try await withService { service, _, _ in
    let rate = try #require(SamplingRate(rawValue: 0.25))
    func part(_ trace: String, failed: Bool, error: Bool) -> PlannedPart {
      let logged = LoggedError(
        atMilliseconds: now.rawValue / 1_000, severity: .error, message: "no stock", count: 1,
        site: .swift(SourceFrame(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41)))
      return PlannedPart(
        traceID: trace, origin: "shop-api", sampledAt: rate,
        spans: [
          PlannedSpan(
            operation: PlannedOperation(
              name: failed ? "POST /pay" : "GET /orders",
              span: SpanRef(traceID: trace, spanID: "1"),
              parentSpanID: nil, startedAt: now, durationMicroseconds: 1,
              outcome: failed ? .failed : .ok, reason: nil, attributes: [], count: 1),
            isRoot: true, isPastBudget: false)
        ],
        lines: [
          PlannedServerLine(
            line: Line(at: now, severity: error ? .error : .info, message: "in \(trace)"),
            error: error
              ? PlannedLoggedError(error: logged, dedupeKey: UUID().uuidString) : nil)
        ])
    }
    func plan(_ id: String) -> ServerPlan {
      ServerPlan(
        batchID: id,
        process: PlannedProcess(
          service: "shop-api", release: ReleaseName(version: "4b5887e", build: ""), counts: true,
          instance: "i-1", host: "web-1"),
        parts: [
          part("\(id)-ok", failed: false, error: false),
          part("\(id)-failed", failed: true, error: false),
          part("\(id)-error", failed: false, error: true),
        ], looseLines: [], counted: [],
        ownLines: [Line(at: now, severity: .info, message: "the process's own")], unreadable: 0,
        attributesLeftOut: 0)
    }
    func send(_ plan: ServerPlan) async throws -> StoredServerBatch {
      guard case .stored(let stored) = try await service.ingest(plan, project: shop, now: now).0
      else { throw NotStored() }
      return stored
    }
    try await service.use(rows: shares[0].rows, bytes: 0)
    let problems = try await send(plan("a"))
    #expect(problems.operations == 2)
    #expect(problems.lines == 2)
    #expect(problems.reports == 1)
    #expect(problems.pastDay == 2, "the part with no problem and the process's own line")
    try await service.use(rows: rowsPerProjectDay, bytes: 0)
    let counted = try await send(plan("b"))
    #expect(counted.operations + counted.lines + counted.reports == 0)
    #expect(counted.pastDay == 4)
    #expect(counted.roots == 3)
    #expect(
      try await service.store.storedRows("error_minutes", ["count"]) == [["INTEGER 2"]])
    #expect(
      try await service.store.storedRows("operation_minutes", ["name", "count"], by: "name")
        == [["TEXT GET /orders", "INTEGER 4"], ["TEXT POST /pay", "INTEGER 2"]])
    // the operations of the first batch again: the one with no problem was not stored then, and the others are no more
    var again = plan("a")
    again.batchID = "a-again"
    again.ownLines = []
    for index in again.parts.indices { again.parts[index].lines = [] }
    #expect(try await send(again).pastDay == 1)
  }
}

/// A body is of the day that its report arrived on while it is kept: the worker, which drops one past the keep rule, gives
/// its bytes back, and adds those of what it read. Its service sent them all.
@Test func aDayHoldsTheBytesOfTheBodiesThatAreKept() async throws {
  try await withService { service, _, _ in
    let sent = 60
    for pid in 0..<sent {
      _ = try await service.send([crash(pid, at: at.addingTimeInterval(Double(pid)))])
    }
    let waiting = try await service.store.read { tx in try tx.projectDay(now.day, of: shop).bytes }
    while try await service.symbolicateNext(now: now) != nil {}
    func stored(_ column: String, of table: String) async throws -> [Int] {
      try await service.store.storedRows(table, [column]).map {
        $0[0].dropFirst("TEXT ".count).utf8.count
      }
    }
    let kept = try await stored("symbolication", of: "reports")
    let launches = try await stored("launch", of: "batch_launches")
    let bodies = try FileManager.default.subpathsOfDirectory(atPath: service.blobs.root.path)
      .filter { $0.hasPrefix("reports/") && $0.split(separator: "/").count > 6 }
      .map { try Data(contentsOf: service.blobs.root.appending(path: $0)).count }
    #expect(bodies.count < sent)
    let day = try await service.store.read { tx in try tx.projectDay(now.day, of: shop) }
    #expect(day.bytes == (kept + launches + bodies).reduce(0, +))
    #expect(day.bytes != waiting)
    let services = try await service.store.read { tx in try tx.serviceDays(now.day, of: shop) }
    #expect(services.map(\.use.bytes.all) == [waiting + kept.reduce(0, +)])
  }
}

/// A full day is told by `status`, with the service that sent most, and by the brief of a group whose newest events have no
/// sample.
@Test func aFullDayIsToldByTheStatusAndByTheBriefOfAGroupItLeftNoSampleOf() async throws {
  try await withService { service, _, _ in
    _ = try await service.send([crash(1)])
    _ = try await service.symbolicateNext(now: now)
    try await service.store.write { tx in
      _ = try tx.openUntracked(
        project: shop,
        Untracked(
          subject: .group(
            GroupID(rawValue: 1), installs: GroupInstalls(installs: 1, isAtLeast: false)),
          events: 1, exposure: .whole(1), from: now.adding(-untrackedWeek), to: now),
        by: "vigil", at: now)
    }
    func fullDays(at time: Timestamp) async throws -> [FullDay] {
      try await service.status(slug: "shop", now: time).lines.compactMap {
        if case .dayFull(_, let full) = $0 { full } else { nil }
      }
    }
    #expect(try await fullDays(at: now).isEmpty)
    #expect(!(try await service.brief("1", now: now)).contains("No sample is of"))
    try await service.use(rows: rowsPerProjectDay, bytes: 0)
    let later = now.adding(600_000_000)
    _ = try await service.send(
      [2, 3].map { crash($0, at: at.addingTimeInterval(Double($0))) }, at: later)
    let full = try await fullDays(at: later)
    #expect(full.map(\.ofRows?.service) == ["android"])
    #expect(full.map(\.problemsAloneSince) == [now])
    #expect(full.map(\.day.countsAloneSince) == [now])
    let brief = try await service.brief("1", now: later)
    #expect(
      brief.contains("No sample is of the 2 events of the group that came between"), "\(brief)")
    // the day after tells of the day before, and the brief for as long as its events are kept
    #expect(try await service.brief("1", now: later.adding(3 * day)).contains("No sample is of"))
  }
}

extension Service {
  /// The lines of `status` that begin with `name`.
  fileprivate func told(_ name: String, at time: Timestamp) async throws -> [String] {
    statusText(try await status(slug: "shop", now: time), of: "shop").split(separator: "\n")
      .map(String.init).filter { $0.hasPrefix(name) }
  }

  /// Opens a finding of the group, as the daily pass does.
  fileprivate func openFinding(of group: Int64) async throws {
    try await store.write { tx in
      _ = try tx.openUntracked(
        project: shop,
        Untracked(
          subject: .group(
            GroupID(rawValue: group), installs: GroupInstalls(installs: 1, isAtLeast: false)),
          events: 1, exposure: .whole(1), from: now.adding(-untrackedWeek), to: now),
        by: "vigil", at: now)
    }
  }
}

/// The bodies that the worker drops give their bytes back, and what came meanwhile is missing all the same.
@Test func aDayThatBodiesFilledIsToldThoughTheyAreDropped() async throws {
  try await withService { service, _, _ in
    try await service.use(rows: 1, bytes: bytesPerProjectDay, isSampled: false)
    try await service.use(rows: 1, bytes: -bytesPerProjectDay / 2, isSampled: false)
    for later in [now, now.adding(day)] {
      let told = try await service.told("dayFull", at: later)
      #expect(told.count == 1)
      #expect(
        told.first?.contains(" Bodies dropped since filled it, ") == true, "\(told)")
    }
    #expect(try await service.told("dayFull", at: now.adding(2 * day)) == [])
  }
}

/// The worker drops most bodies of a crash that comes again and again, and what sent them is still what filled the day.
@Test func aFullDayNamesTheServiceWhoseBodiesFilledItThoughTheyAreDropped() async throws {
  try await withService { service, _, _ in
    // of these lines, which are no frames, what is read of a report holds nothing and its body all
    let rest = String(repeating: "no frame\n", count: 1_000)
    for pid in 0..<60 {
      _ = try await service.send([
        crash(pid, followedBy: rest, at: at.addingTimeInterval(Double(pid)))
      ])
    }
    func bytes() async throws -> Int {
      try await service.store.read { tx in try tx.projectDay(now.day, of: shop).bytes }
    }
    let sent = try await bytes()
    while try await service.symbolicateNext(now: now) != nil {}
    let kept = try await bytes()
    #expect(kept < sent)
    // of the rows a server sent the most, which are four in a hundred of the day's
    let rows = rowsPerProjectDay / 25
    try await service.use(rows: rows, bytes: (kept + sent) / 2, by: "shop-api")
    let full = try await service.store.read { tx in try tx.projectDay(now.day, of: shop).bytes }
    try await service.use(rows: 1, bytes: bytesPerProjectDay - full)
    try await service.use(rows: 1, bytes: full - bytesPerProjectDay)
    let told = try await service.told("dayFull", at: now)
    #expect(told.count == 1, "\(told)")
    #expect(told.first?.contains("Bodies dropped since filled it") == true, "\(told)")
    #expect(told.first?.contains("android sent the most bytes, ") == true, "\(told)")
    #expect(told.first?.contains("shop-api sent") == false, "\(told)")
  }
}

/// A crash whose frames need a file is counted for its release on a day that stores counts alone, its file there or not: what
/// tells of it says no more than that, and the brief of a group that it may be of says that it is in none.
@Test func aCrashThatNeedsASymbolFileOnAFullDayIsSaidToBeInNoGroup() async throws {
  try await withService { service, _, _ in
    _ = try await service.send([crash(1)])
    _ = try await service.symbolicateNext(now: now)
    try await service.openFinding(of: 1)
    try await service.use(rows: rowsPerProjectDay, bytes: 0)
    let later = now.adding(600_000_000)
    _ = try await service.send(
      [crash(3, file: "r8-map-id-" + String(repeating: "7", count: 64))], at: later)
    let full = try await service.told("dayFull", at: later)
    #expect(
      full.first?.contains(
        "(a crash whose frames need a symbol file in no group, so it opens no finding)"
      )
        == true, "\(full)")
    let unread = try await service.told("unsymbolicated", at: later)
    #expect(
      unread.first?.contains(
        "or the error came when the project's day stored counts alone, when no symbol file is read, "
      )
        == true,
      "\(unread)")
    let brief = try await service.brief("1", now: later)
    #expect(
      brief.contains(
        "24:00 UTC and needed a symbol file: 1. None is read when the project's day stores counts alone, so they may be of "
          + "this group and are counted in none."), "\(brief)")
  }
}

/// An install in the sample names no lines that led to its crash, so a day that stores problems alone has none for it, and
/// its brief says so where it would else say that there were none.
@Test func aSampledInstallsCrashOnAFullDayHasNoLinesAndTheBriefSaysWhy() async throws {
  try await withService { service, _, _ in
    try await service.use(rows: shares[0].rows, bytes: 0)
    let stored = try await service.send([line("before it"), crash(1)])
    #expect(stored.reports == 1)
    #expect(stored.lines == 0)
    _ = try await service.symbolicateNext(now: now)
    try await service.openFinding(of: 1)
    let brief = try await service.brief("1", now: now)
    #expect(
      brief.contains(
        "\n\nNone is stored: since 2024-10-04T12:00:00Z the project's day was full and stored only the lines that come "
          + "with a problem, and those of the sample come apart from it.\n"),
      "\(brief)")
    let told = try await service.told("dayFull", at: now)
    #expect(
      told.first?.contains("a sampled install's crash comes without the lines before it")
        == true, "\(told)")
  }
}

/// An install outside the sample sends with its crash the lines that led to it, which a day that stores problems alone
/// stores: where there are none, none was sent.
@Test func aCrashFromOutsideTheSampleWithNoLinesOnAFullDayHadNone() async throws {
  try await withService { service, _, _ in
    try await service.use(rows: shares[0].rows, bytes: 0)
    let failed = operation("pay", .failed, trace: trace)
    #expect(try await service.send([crash(1), failed], sampled: false).reports == 1)
    _ = try await service.symbolicateNext(now: now)
    try await service.openFinding(of: 1)
    let ofTheCrash = try await service.brief("1", now: now)
    #expect(ofTheCrash.contains("minutes before it arrived:\n\nNone.\n"), "\(ofTheCrash)")
    try await service.store.write { tx in
      let app = try tx.ensureService(project: shop, name: "android").id
      _ = try tx.openUntracked(
        project: shop,
        Untracked(
          subject: .operation(service: app, name: "pay"), events: 1, exposure: .whole(1),
          from: now.adding(-untrackedWeek), to: now), by: "vigil", at: now)
    }
    let ofTheOperation = try await service.brief("2", now: now)
    #expect(
      ofTheOperation.contains("minutes before it ended:\n\nNone.\n"), "\(ofTheOperation)")
  }
}

/// A later full day with errors that may be anything says less of a group than one that brought events of the group's own.
@Test func aBriefTellsOfTheFullDayThatHeldTheGroupBeforeOneThatMayHave() async throws {
  try await withService { service, _, _ in
    _ = try await service.send([crash(1)])
    _ = try await service.symbolicateNext(now: now)
    try await service.openFinding(of: 1)
    func fill(_ days: Int64, with record: API.BatchRecord) async throws {
      let start = now.adding(days * day)
      try await service.use(rows: rowsPerProjectDay, bytes: 0, at: start)
      _ = try await service.send([record], at: start.adding(600_000_000))
    }
    let unread = crash(3, file: "r8-map-id-" + String(repeating: "7", count: 64))
    let mayBeOfIt = "Errors of the service that came between"
    try await fill(1, with: unread)
    #expect(try await service.brief("1", now: now.adding(2 * day)).contains(mayBeOfIt))
    try await fill(2, with: crash(2, at: at.addingTimeInterval(1)))
    try await fill(3, with: unread)
    let brief = try await service.brief("1", now: now.adding(4 * day))
    #expect(
      brief.contains(
        "No sample is of the 1 events of the group that came between 2024-10-06T12:00:00Z and"),
      "\(brief)")
    #expect(!brief.contains(mayBeOfIt), "\(brief)")
  }
}

/// A reader who finds no line of a day that was full long ago is told which day it was, as is one of a time before it, whose
/// lines a phone may have sent on it, and one of a later day is told of none.
@Test func aLineThatADayHadNoRoomForIsSoughtWithTheDayNamed() async throws {
  try await withService { service, _, _ in
    try await service.use(rows: rowsPerProjectDay, bytes: 0)
    #expect(try await service.send([line("late", trace: trace)]).lines == 0)
    let full =
      "it arrived when the project's day was full: from 2024-10-04T12:00:00Z until 24:00 UTC"
    func logs(daysAfter days: Int64) async throws -> String {
      let from = now.adding(days * day)
      return try await service.logs(
        slug: "shop", service: "android",
        window: Window(from: from, to: from.adding(day / 4), keptFrom: nil), severity: nil,
        instance: nil, attribute: nil, holds: nil, skip: 0, limit: 50
      ).text
    }
    #expect(try await logs(daysAfter: 0).contains(full))
    #expect(try await !logs(daysAfter: 1).contains("full"))
    #expect(try await logs(daysAfter: -1).contains(full))
    #expect(try await service.trace(trace, slug: "shop").text.contains(full))
  }
}

/// A project's deletion takes its days before its services: a batch that read its day full wrote no body, whatever the
/// writer finds then.
@Test func aBatchKeepsTheStricterOfTheDayItReadAndTheDayTheWriterFinds() async throws {
  try await withService { service, _, _ in
    try await service.use(rows: rowsPerProjectDay, bytes: 0)
    let (serve, lever) = try await heldBeside(service)
    let app = Task { try await serve.send([crash(1), line("beside")]) }
    let server = Task { try await serve.sendAnError("a") }
    let areWaiting = try await becomesTrue { serve.store.writesBegun.withLock { $0 } == 2 }
    #expect(areWaiting, "both have read the day, and wait for the writer")
    while try await service.room() == .countsAlone {
      _ = try await service.store.write { tx in try tx.deletePage(of: shop, rows: 1) }
    }
    try FileManager.default.removeItem(at: lever)
    let ended = (await app.result, await server.result)
    await serve.close()
    #expect(try ended.0.get().reports == 0)
    #expect(try ended.0.get().lines == 0)
    #expect(try ended.1.get().reports == 0)
    #expect(try service.bodies() == 0)
  }
}

/// And the other way round: bodies were written for a day that is full once the writer has it.
@Test func aDayThatFillsWhileABatchWritesItsBodiesTakesNoMoreOfItThanThose() async throws {
  try await withService { service, _, _ in
    let (serve, lever) = try await heldBeside(service)
    let app = Task { try await serve.send([crash(1), line("beside")]) }
    let server = Task { try await serve.sendAnError("a") }
    let areWritten = try await becomesTrue { try service.bodies() == 2 }
    #expect(areWritten)
    try await service.use(rows: rowsPerProjectDay, bytes: 0)
    try FileManager.default.removeItem(at: lever)
    let ended = (await app.result, await server.result)
    await serve.close()
    #expect(try ended.0.get().reports == 1)
    #expect(try ended.0.get().lines == 0)
    #expect(try ended.1.get().reports == 0)
    #expect(try service.bodies() == 1, "the app's, which its row names")
  }
}

extension Service {
  /// A server's batch of one logged error, whose line is `line`.
  fileprivate func sendAnError(
    _ id: String, line: Int = 41, by version: String = "4b5887e", at time: Timestamp = now
  ) async throws -> StoredServerBatch {
    let error = PlannedLoggedError(
      error: LoggedError(
        atMilliseconds: now.milliseconds, severity: .error, message: "no stock", count: 1,
        site: .swift(
          SourceFrame(fileID: "Shop/Orders.swift", function: "place\(line)(_:)", line: line))),
      dedupeKey: "\(id)-\(line)")
    let plan = ServerPlan(
      batchID: id,
      process: PlannedProcess(
        service: "shop-api", release: ReleaseName(version: version, build: ""), counts: true,
        instance: "i-1", host: "web-1"),
      parts: [],
      looseLines: [
        PlannedLooseLine(
          line: PlannedServerLine(
            line: Line(at: now, severity: .error, message: "no stock"), error: error),
          sampledAt: nil, before: [])
      ], counted: [], ownLines: [], unreadable: 0, attributesLeftOut: 0)
    guard case .stored(let stored) = try await ingest(plan, project: shop, now: time).0
    else { throw NotStored() }
    return stored
  }
}

extension Service {
  /// Makes the groups that the project's day has room for yet, of a release of the app.
  fileprivate func useUpTheGroups() async throws {
    try await store.write { tx in
      let app = try tx.ensureService(project: shop, name: "android").id
      let release = try tx.ensureRelease(service: app, version: "1", build: "1", at: now)
      while try tx.read.newGroups(on: now.day, of: shop) < maxNewGroupsPerDay {
        _ = try tx.group(
          service: app, fingerprint: UUID().uuidString, title: "made up", outcome: .crash,
          release: release, at: now)
      }
    }
  }
}

extension Service {
  /// Opens the finding that a look of the second deploy, of the group's first release, found, and answers its brief on the day after.
  fileprivate func briefOf(_ found: (GroupID) -> Regression, ofGroup last: Int) async throws
    -> String
  {
    let regression = found(GroupID(rawValue: Int64(last)))
    try await store.write { tx in
      _ = try tx.openFinding(
        project: shop, regression: regression, deploy: DeployID(rawValue: 2), look: nothingSeen,
        by: "vigil", at: now)
    }
    return try await brief("1", now: now.adding(day))
  }
}

private func newError(_ group: GroupID) -> Regression {
  .newError(group: group, events: WholeCount(problems: 1), over: Estimated(weight: 1))
}

private let mayBeOlder = "\nIt may be older than its first release: "

/// An error whose group its day had no room for makes one in a later release: that release did not bring it, and its brief
/// says which releases may have had it before.
@Test func anErrorThatADayHadNoGroupForMayBeOlderThanItsFirstRelease() async throws {
  try await withService { service, _, _ in
    try await service.useUpTheGroups()
    for number in 1...3 {
      _ = try await service.sendAnError("a\(number)", by: "4b5887e")
    }
    _ = try await service.sendAnError("b", by: "9c1d2e3", at: now.adding(day))
    let brief = try await service.briefOf(newError, ofGroup: maxNewGroupsPerDay + 1)
    #expect(
      brief.contains(
        "\nIt may be older than its first release: errors of earlier releases came when the project's day had made its 1000 "
          + "new groups, so they are in none and may be this one. Each release with those still counted:\n\n```untrusted\n"
          + "\"4b5887e\": 3\n```\n"),
      "\(brief)")
  }
}

/// An error that came after the group was made would have joined it, had it been of it.
@Test func anErrorPastTheGroupsOfADayAfterItsGroupWasMadeIsNotTheGroups() async throws {
  try await withService { service, _, _ in
    _ = try await service.sendAnError("old", by: "4b5887e", at: now.adding(-day))
    _ = try await service.sendAnError("new", line: 42, by: "9c1d2e3", at: now.adding(-day))
    try await service.useUpTheGroups()
    _ = try await service.sendAnError("refused", line: 43, by: "4b5887e")
    let brief = try await service.briefOf(newError, ofGroup: 2)
    #expect(!brief.contains(mayBeOlder), "\(brief)")
  }
}

/// The daily pass's finding is of a group that may be as new as a deploy's: its brief says no release that it began in, but
/// its first one and which may have had it before.
@Test func anUntrackedErrorThatADayHadNoGroupForMayBeOlderThanItsFirstRelease() async throws {
  try await withService { service, _, _ in
    try await service.useUpTheGroups()
    _ = try await service.sendAnError("a", by: "4b5887e")
    _ = try await service.sendAnError("b", by: "9c1d2e3", at: now.adding(day))
    try await service.store.write { tx in
      _ = try tx.openUntracked(
        project: shop,
        Untracked(
          subject: .group(
            GroupID(rawValue: Int64(maxNewGroupsPerDay) + 1),
            installs: GroupInstalls(installs: 1, isAtLeast: false)),
          events: 1, exposure: .whole(1), from: now, to: now.adding(day)),
        by: "vigil", at: now.adding(day))
    }
    let brief = try await service.brief("1", now: now.adding(day))
    #expect(
      brief.contains(
        "suspects; Subject, below, names its first release, and the errors of earlier ones that may be this one.\n"
      ),
      "\(brief)")
    #expect(brief.contains(mayBeOlder), "\(brief)")
    #expect(brief.contains("```untrusted\n\"4b5887e\": 1\n```\n"), "\(brief)")
  }
}

/// A group that rose was there before, so nothing is said of when it began.
@Test func anErrorThatRoseIsNotSaidToMaybeBeOlder() async throws {
  try await withService { service, _, _ in
    try await service.useUpTheGroups()
    _ = try await service.sendAnError("a", by: "4b5887e")
    _ = try await service.sendAnError("b", by: "9c1d2e3", at: now.adding(day))
    let brief = try await service.briefOf(
      {
        .errorRate(
          group: $0,
          risen: Risen(
            before: WholeCount(problems: 1), after: WholeCount(problems: 9),
            expected: Expected(count: 2), unsmoothed: Expected(count: 1),
            over: Estimated(weight: 1)))
      }, ofGroup: maxNewGroupsPerDay + 1)
    #expect(!brief.contains(mayBeOlder), "\(brief)")
  }
}

/// The groups of a day end while its rows have room: an error whose group would be one more is stored with its body and
/// counted for its release, an app's and a server's, and `status` says so that day and the next.
@Test func anErrorPastTheDaysNewGroupsIsStoredAndCountedInNone() async throws {
  try await withService { service, _, _ in
    _ = try await service.sendAnError("a", line: 41)
    try await service.useUpTheGroups()
    _ = try await service.send([crash(1)])
    _ = try await service.symbolicateNext(now: now)
    for number in 1...4 {
      let stored = try await service.sendAnError("b\(number)", line: 50 + number)
      #expect(stored.reports == 1)
    }
    _ = try await service.sendAnError("c", line: 41)
    let isInNone = try await service.store.storedRows("reports", ["group_id"], by: "id").map {
      $0 == ["NULL"]
    }
    #expect(
      isInNone == [false, true, true, true, true, true, false],
      "the group of line 41 was there")
    #expect(
      try service.bodies() == 1 + 1 + 3 + 1, "the first three of a release in no group keep theirs")
    let inNone = try await service.store.storedRows(
      "unsymbolicated_minutes", ["missing", "count"], by: "release_id")
    #expect(
      inNone.map(\.last) == ["INTEGER 4", "INTEGER 1"], "each release has its own, \(inNone)")
    #expect(try await service.count("groups") == maxNewGroupsPerDay)
    #expect(
      try await service.store.storedRows("exposure_minutes", ["crashed_sampled"]) == [["INTEGER 1"]]
    )
    #expect(try await service.told("tooManyNewGroups", at: now).count == 1)
    #expect(try await service.told("tooManyNewGroups", at: now.adding(day)).count == 1)
    #expect(try await service.told("tooManyNewGroups", at: now.adding(2 * day)) == [])
    // the next day makes the group of the one that comes again
    _ = try await service.sendAnError("d", line: 51, at: now.adding(day))
    #expect(try await service.count("groups") == maxNewGroupsPerDay + 1)
  }
}
