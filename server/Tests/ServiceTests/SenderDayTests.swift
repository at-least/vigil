import Blobs
import Domain
import Foundation
import Reports
import Synchronization
import Testing
import VigilHarness
import VigilWire

@testable import Ingest
@testable import Service
@testable import Store

private let day: Int64 = 86_400_000_000
private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)

/// The rows and the bytes that take a sender's day to the share of it that is for everything.
private let shares: [(rows: Int, bytes: Int)] = [
  (Int(holding: Double(rowsPerSenderDay) * shareForEverything), 0),
  (1, Int(holding: Double(bytesPerSenderDay) * shareForEverything)),
]

extension Service {
  /// Counts rows and bytes on the day of the project's apps, or of its servers, as batches before the test's.
  func use(
    rows: Int, bytes: Int, of sender: IngestKeyKind = .app, at time: Timestamp
  ) async throws {
    try await store.write { tx in
      _ = try tx.addToDay(
        rows: rows, bytes: bytes, of: shop, sender: sender,
        tx.read.senderDay(time.day, of: shop, sender: sender), at: time)
    }
  }

  fileprivate func senderDay(_ sender: IngestKeyKind = .app) async throws -> SenderDay {
    try await store.read { tx in try tx.senderDay(now.day, of: shop, sender: sender) }
  }

  fileprivate func rows(_ table: String, _ columns: [String], by first: String = "rowid")
    async throws -> [[String]]
  {
    try await store.storedRows(table, columns, by: first)
  }
}

/// Past the share that is for everything only a problem is stored, with the lines before it, by the rows and by the bytes
/// alike; the rest is counted.
@Test(arguments: shares)
func pastTheShareForEverythingADayStoresProblemsWithTheirLinesAlone(_ full: (rows: Int, bytes: Int))
  async throws
{
  try await withService { service, _, _ in
    try await service.use(rows: full.rows, bytes: full.bytes, at: now)
    #expect(try await service.senderDay().room == .problemsAlone)
    let stored = try await service.store(
      appBatch([
        appRun("pay", .failed, before: [lineBefore("in the failure")]), appRun("open"),
        exit(1, before: [lineBefore("beside the crash")]),
      ]), of: shop, at: now)
    #expect(stored.runs == 1)
    #expect(stored.reports == 1)
    #expect(stored.pastDay == 1, "the run that ended ok")
    for (table, line) in [("runs", "in the failure"), ("reports", "beside the crash")] {
      let before = try await service.rows(table, ["before"])
      #expect(before.count == 1)
      #expect(before.first?.first?.contains(line) == true, "\(before)")
    }
    #expect(try await service.rows("run_names", ["name"]) == [["TEXT pay"], ["TEXT open"]])
    #expect(
      try await service.rows("run_hours", ["runs"], by: "end_id") == [["INTEGER 1"], ["INTEGER 1"]])
  }
}

/// Whoever has an app's key can send a report that is none, and a later SDK one that this vigil cannot read: nothing counts it,
/// so its batch says why.
@Test func aReportThatCannotBeReadOnAFullDayIsToldWithItsReason() async throws {
  try await withService { service, _, _ in
    try await service.use(rows: rowsPerSenderDay, bytes: 0, at: now)
    var batch = try appBatch([exit(1), exit(2)])
    batch.reports[1].content = .file(Data("{}".utf8))
    let stored = try await service.store(batch, of: shop, at: now)
    #expect(stored.pastDay == 2)
    #expect(stored.pastDayUnread == [.notAnExitRecord])
    #expect(
      try await service.rows("group_hours", ["events"], by: "group_id") == [["INTEGER 1"]])
  }
}

/// The day is the server's, UTC: what came past one is counted, and the next stores again.
@Test func theNextDayStoresAgain() async throws {
  try await withService { service, _, _ in
    try await service.use(rows: rowsPerSenderDay, bytes: 0, at: now)
    let last = Timestamp(rawValue: (now.day + 1) * day - 1)
    #expect(try await service.store(appBatch([appRun("late")]), of: shop, at: last).runs == 0)
    let first = last.adding(1)
    #expect(try await service.store(appBatch([appRun("early")]), of: shop, at: first).runs == 1)
  }
}

@Test func aFullProjectLeavesAnotherItsWholeDay() async throws {
  try await withService { service, _, _ in
    let notes = try await service.store.write { tx in
      try #require(try tx.insertProject(slug: "notes"))
    }
    try await service.use(rows: rowsPerSenderDay, bytes: 0, at: now)
    let ofTheFull = try await service.store(appBatch([appRun("a"), exit(1)]), of: shop, at: now)
    #expect(ofTheFull.runs + ofTheFull.reports == 0)
    let ofTheOther = try await service.store(appBatch([appRun("a"), exit(1)]), of: notes, at: now)
    #expect(ofTheOther.runs == 1)
    #expect(ofTheOther.reports == 1)
  }
}

/// An SDK sends a batch again whose answer it did not get, also one of a full day: its counts are not added twice.
@Test func aBatchSentAgainInAFullDayIsCountedOnce() async throws {
  try await withService { service, _, _ in
    try await service.use(rows: rowsPerSenderDay, bytes: 0, at: now)
    let batch = try appBatch([exit(1), appRun("pay", .failed)])
    _ = try await service.store(batch, of: shop, at: now)
    #expect(try await service.ingest(batch, project: shop, now: now) == .alreadyStored)
    #expect(try await service.rows("group_hours", ["events"], by: "group_id") == [["INTEGER 1"]])
    #expect(try await service.rows("run_hours", ["runs"], by: "end_id") == [["INTEGER 1"]])
  }
}

/// Counted nowhere, a debug build's batch takes room on the disk like any other, and none of a full day's.
@Test func aDebugBuildsBatchUsesTheDayAndIsLeftOutOfAFullOne() async throws {
  try await withService { service, _, _ in
    let first = try await service.store(
      appBatch([exit(1), appRun("pay")], environment: .debug), of: shop, at: now)
    #expect(first.runs == 1)
    #expect(first.reports == 1)
    let used = try await service.senderDay()
    #expect(used.rows == 3, "the report, its launch and the run")
    #expect(used.bytes > 0)
    try await service.use(rows: rowsPerSenderDay, bytes: 0, at: now)
    let second = try await service.store(
      appBatch([exit(2), appRun("open")], environment: .debug), of: shop, at: now)
    #expect(second.pastDay == 2)
    #expect(second.reports + second.runs == 0)
    #expect(try await service.rows("run_names", ["name"]) == [["TEXT pay"]])
    for table in ["groups", "group_hours", "launch_hours", "run_hours"] {
      let rows = try await service.store.countedRows(of: table)
      #expect(rows == 0, "\(table)")
    }
  }
}

/// A body is of the day that its report arrived on while it is kept: the worker, which drops that of what is no error, gives
/// its bytes back, and adds those of what it read.
@Test func aDayHoldsTheBytesOfTheBodiesThatAreKept() async throws {
  try await withService { service, _, _ in
    let sent = (1...8).map { exit($0, reason: $0.isMultiple(of: 2) ? 4 : 10) }
    _ = try await service.store(appBatch(sent), of: shop, at: now)
    let waiting = try await service.senderDay().bytes
    #expect(try await service.readAll(now: now) == sent.count)
    func stored(_ column: String, of table: String) async throws -> [Int] {
      try await service.rows(table, [column]).map { $0[0].dropFirst("TEXT ".count).utf8.count }
    }
    let read = try await stored("symbolication", of: "reports")
    let launches = try await stored("launch", of: "batch_launches")
    let bodies = try FileManager.default.subpathsOfDirectory(atPath: service.blobs.root.path)
      .filter { $0.hasPrefix("reports/") && $0.split(separator: "/").count > 6 }
      .map { try Data(contentsOf: service.blobs.root.appending(path: $0)).count }
    #expect(bodies.count == sent.count / 2)
    let day = try await service.senderDay().bytes
    #expect(day == (read + launches + bodies).reduce(0, +))
    #expect(day != waiting)
  }
}

/// A project's deletion takes its days before its services: a batch that read its day full wrote no body, whatever the
/// writer finds then.
@Test func aBatchKeepsTheStricterOfTheDayItReadAndTheDayTheWriterFinds() async throws {
  try await withService { service, _, _ in
    for sender in [IngestKeyKind.app, .server] {
      try await service.use(rows: rowsPerSenderDay, bytes: 0, of: sender, at: now)
    }
    let (serve, lever) = try await heldBeside(service)
    let app = Task { try await serve.store(appBatch([exit(1), appRun("a")]), of: shop, at: now) }
    let server = Task {
      try await serve.store(serverBatch([error("a")], at: now), of: shop, at: now)
    }
    let areWaiting = try await becomesTrue { serve.store.writesBegun.withLock { $0 } == 2 }
    #expect(areWaiting, "both have read the day, and wait for the writer")
    for sender in [IngestKeyKind.app, .server] {
      while try await service.senderDay(sender).room == .countsAlone {
        _ = try await service.store.write { tx in try tx.deletePage(of: shop, rows: 1) }
      }
    }
    try FileManager.default.removeItem(at: lever)
    let ended = (await app.result, await server.result)
    try await serve.close()
    #expect(try ended.0.get().reports == 0)
    #expect(try ended.0.get().runs == 0)
    #expect(try ended.1.get().reports == 0)
    #expect(try service.bodies() == 0)
  }
}

/// And the other way round: a body was written for a day that is full once the writer has it.
@Test func aDayThatFillsWhileABatchWritesItsBodiesTakesNoMoreOfItThanThose() async throws {
  try await withService { service, _, _ in
    let (serve, lever) = try await heldBeside(service)
    let app = Task { try await serve.store(appBatch([exit(1), appRun("a")]), of: shop, at: now) }
    let isWritten = try await becomesTrue { try service.bodies() == 1 }
    #expect(isWritten)
    try await service.use(rows: rowsPerSenderDay, bytes: 0, at: now)
    try FileManager.default.removeItem(at: lever)
    let ended = await app.result
    try await serve.close()
    #expect(try ended.get().reports == 1)
    #expect(try ended.get().runs == 0)
    #expect(try service.bodies() == 1, "which its row names")
  }
}

/// The groups of a day end while its rows have room: an error whose group would be one more is stored with its body, an app's
/// and a server's, one whose group is there is counted in it, and the next day makes the group of the one that comes again.
@Test func anErrorPastTheDaysNewGroupsIsStoredAndCountedInNone() async throws {
  try await withService { service, app, server in
    _ = try await service.store(serverBatch([error("there")], at: now), of: shop, at: now)
    try await service.store.write { tx in
      for (service, sender, most) in [
        (app, IngestKeyKind.app, maxNewGroupsPerDay), (server, .server, maxNewGroupsPerDay - 1),
      ] {
        let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
        for number in 0..<most {
          let group = try tx.group(
            fingerprint: "made up \(number)", title: "made up", outcome: .crash, isAWarning: false,
            release: release,
            on: ArrivalDay(service: service, sender: sender, at: now))
          #expect(group != nil)
        }
      }
    }
    _ = try await service.store(appBatch([exit(1)]), of: shop, at: now)
    #expect(try await service.readAll(now: now) == 1)
    let past = try await service.store(
      serverBatch([error("b1"), error("b2"), error("there")], at: now), of: shop, at: now)
    #expect(past.reports == 3)
    #expect(past.inNoGroup == 2)
    let isInNone = try await service.rows("reports", ["group_id"], by: "id").map { $0 == ["NULL"] }
    #expect(isInNone == [false, true, true, true, false])
    #expect(try service.bodies() == 1, "the app's")
    #expect(try await service.rows("group_hours", ["events"], by: "group_id") == [["INTEGER 2"]])
    #expect(try await service.rows("launch_hours", ["crashed"], by: "hour") == [["INTEGER 1"]])
    let tomorrow = now.adding(day)
    let next = try await service.store(
      serverBatch([error("b1")], at: tomorrow), of: shop, at: tomorrow)
    #expect(next.inNoGroup == 0)
    #expect(try await service.rows("groups", ["id"]).count == 2 * maxNewGroupsPerDay + 1)
  }
}
