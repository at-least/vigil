import Blobs
import Domain
import Foundation
import Reports
import Testing
import VigilWire

@testable import Ingest
@testable import Service
@testable import Store

// What becomes of an app's reports that a timed batch brings, where the worker or a full day decides it.

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)
private let at = Date(timeIntervalSince1970: 1_765_400_000)

private func exit(
  _ pid: Int, reason: Int = 4, file: String = "Cart.kt", method: String = "save",
  before: [API.LineBefore] = []
) -> API.AppRecord {
  .androidExit(
    API.AppExit(
      exit: API.AndroidExit(
        reason: reason, status: 0, importance: 100, pssKB: 0, rssKB: 0, at: at, processName: "p",
        pid: pid,
        javaStackTrace: reason == 4
          ? "java.lang.IllegalStateException: gone\n\tat app.shop.Cart.\(method)(\(file):8)\n" : nil
      ),
      before: before))
}

/// Of a build that R8 processed, whose mapping nobody uploaded.
private let unread = "r8-map-id-" + String(repeating: "7", count: 64)

private let line = API.LineBefore(at: at, severity: .info, message: "opened", attributes: [])

extension Service {
  fileprivate func send(
    _ records: [API.AppRecord], environment: API.Environment = .production,
    platform: API.Platform = .android(API.AndroidBuild()), to project: ProjectID = shop
  ) async throws -> StoredTimedBatch {
    let input = API.SendBatch.Input(
      batchID: UUID().uuidString, sentAt: at,
      launch: API.AppLaunch(
        installID: "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f", version: "2", build: "1",
        environment: environment, osVersion: "16", deviceModel: "Pixel 10", platform: platform,
        startedAt: at), launchStart: false, records: records)
    let outcome = try await ingest(plan(input, arrival: now), project: project, now: now)
    guard case .stored(let stored) = outcome else { throw NotStored() }
    return stored
  }

  /// Has the worker read all that waits, and answers how many reports those were.
  fileprivate func readAll() async throws -> Int {
    var count = 0
    while try await symbolicateNext(now: now) != nil { count += 1 }
    return count
  }

  fileprivate func events() async throws -> [[String]] {
    try await store.storedRows("group_hours", ["group_id", "events"], by: "group_id")
  }

  fileprivate func crashed() async throws -> [[String]] {
    try await store.storedRows("launch_hours", ["launches", "crashed"], by: "hour")
  }

  fileprivate func bodies() throws -> Int {
    try FileManager.default.subpathsOfDirectory(atPath: blobs.root.path)
      .count { $0.hasPrefix("reports/") && $0.split(separator: "/").count > 6 }
  }
}

private struct NotStored: Error {}

/// Android gives an exit again to the next launch where the batch of the one before was stored and its answer lost: it comes by
/// another batch, and counts once.
@Test func anExitOfAnotherBatchCountsOnce() async throws {
  try await withService { service, _, _ in
    #expect(try await service.send([exit(1)]).reports == 1)
    let again = try await service.send([exit(1), exit(2)])
    #expect(again.duplicateReports == 1)
    #expect(again.reports == 1)
    #expect(try service.bodies() == 2, "the file of the one sent again is gone")
    #expect(try await service.readAll() == 2)
    #expect(try await service.events() == [["INTEGER 1", "INTEGER 2"]])
    #expect(try await service.crashed() == [["INTEGER 0", "INTEGER 2"]])
  }
}

/// A debug build's crash is read, so that it can be shown, and keeps its file and its lines: it makes no group and is counted
/// in nothing.
@Test func aDebugBuildsCrashIsKeptAndCountedInNothing() async throws {
  try await withService { service, _, _ in
    _ = try await service.send([exit(1, before: [line])], environment: .debug)
    #expect(try await service.readAll() == 1)
    #expect(try await service.events() == [])
    #expect(try await service.crashed() == [])
    #expect(try service.bodies() == 1)
    let rows = try await service.store.storedRows(
      "reports", ["symbolication", "blob_key", "before", "group_id"])
    #expect(rows.count == 1)
    #expect(rows[0][0].hasPrefix(#"TEXT {"done""#), "\(rows)")
    #expect(!rows[0].dropLast().contains("NULL"), "\(rows)")
    #expect(rows[0][3] == "NULL")
  }
}

/// An exit that is no error, as the person closed the app, is known by its row and holds no file and no lines.
@Test func anExitThatIsNoErrorKeepsNoFile() async throws {
  try await withService { service, _, _ in
    _ = try await service.send([exit(1, reason: 10, before: [line])])
    #expect(try service.bodies() == 1)
    #expect(try await service.readAll() == 1)
    #expect(try service.bodies() == 0)
    #expect(try await service.events() == [])
    #expect(try await service.crashed() == [])
    #expect(
      try await service.store.storedRows("reports", ["blob_key", "before"]) == [["NULL", "NULL"]])
    let bytes = try await service.store.storedRows("sender_days", ["bytes"], by: "day")
    let taken = Int(bytes[0][0].dropFirst("INTEGER ".count)) ?? -1
    #expect((0..<2_000).contains(taken), "the day has the file's bytes back: \(taken)")
  }
}

/// A crash whose group a symbol file would tell is counted in its launch and stands with its file in no group. It is none of
/// those that today's answers list: it is counted by the hour, and they count by the minute.
@Test func aCrashWithoutItsSymbolFileCountsInItsLaunchAlone() async throws {
  try await withService { service, _, _ in
    _ = try await service.send([exit(1, file: unread)])
    #expect(try await service.readAll() == 1)
    #expect(try await service.events() == [])
    #expect(try await service.crashed() == [["INTEGER 0", "INTEGER 1"]])
    #expect(try service.bodies() == 1)
    for table in ["unsymbolicated_minutes", "exposure_minutes", "error_minutes", "group_releases"] {
      #expect(try await service.store.storedRows(table, []).isEmpty, "\(table)")
    }
    let listed = try await service.store.read { tx in
      try tx.keptUngroupedReports(project: shop, limit: 10).count
    }
    #expect(listed == 0)
  }
}

/// Past the day's whole number nothing is stored and each crash is counted: in its launch and its group, but for one whose
/// group a symbol file would tell, which the answer says.
@Test func pastTheDayACrashIsCountedAndNotStored() async throws {
  try await withService { service, _, _ in
    _ = try await service.send([exit(1)])
    #expect(try await service.readAll() == 1)
    try await service.store.write { tx in
      _ = try tx.addToDay(
        rows: rowsPerSenderDay, bytes: 0, of: shop, sender: .app,
        tx.read.senderDay(now.day, of: shop, sender: .app), at: now)
    }
    let sent = try await service.send([exit(2), exit(3, file: unread), exit(4, reason: 10)])
    #expect(sent.reports == 0)
    #expect(sent.pastDay == 3)
    #expect(sent.inNoGroup == 1)
    #expect(try await service.readAll() == 0)
    #expect(try await service.events() == [["INTEGER 1", "INTEGER 2"]])
    #expect(try await service.crashed() == [["INTEGER 0", "INTEGER 3"]])
    #expect(try service.bodies() == 1)
    #expect(try await service.store.storedRows("reports", ["id"]) == [["INTEGER 1"]])
  }
}

/// A day makes a most of new groups for a project's apps and as many for its servers: an app's key, which is in every copy of
/// the app, takes none of the servers' places. An error past them is counted in its launch alone and says so.
@Test func theAppsNewGroupsTakeNoneOfTheServers() async throws {
  try await withService { service, app, server in
    _ = try await service.send([exit(1)])
    #expect(try await service.readAll() == 1)
    try await service.store.write { tx in
      let release = try tx.ensureRelease(service: server, version: "c1", build: "", at: now)
      func made(_ name: String, _ service: ServiceID, _ sender: IngestKeyKind) throws -> Bool {
        try tx.group(
          fingerprint: name, title: name, outcome: .loggedError, release: release,
          on: ArrivalDay(service: service, sender: sender, at: now)) != nil
      }
      for number in 1..<maxNewGroupsPerDay { #expect(try made("\(number)", app, .app)) }
      #expect(try !made("one more", app, .app))
      #expect(try made("1", app, .app), "one that there is takes no place")
      #expect(try made("a server's", server, .server))
    }
    _ = try await service.send([exit(2, method: "other"), exit(3)])
    #expect(try await service.readAll() == 2)
    #expect(try await service.events() == [["INTEGER 1", "INTEGER 2"]])
    #expect(try await service.crashed() == [["INTEGER 0", "INTEGER 3"]])
  }
}
