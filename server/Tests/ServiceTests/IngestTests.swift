import Blobs
import Domain
import Foundation
import Reports
import Testing
import VigilWire

@testable import Ingest
@testable import Service
@testable import Store

// What becomes of an app's reports that a batch brings, where the worker or a full day decides it.

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)

/// Of a build that R8 processed, whose mapping nobody uploaded.
private let unread = "r8-map-id-" + String(repeating: "7", count: 64)

private let line = lineBefore("opened")

extension Service {
  fileprivate func send(
    _ records: [API.AppRecord], environment: API.Environment = .production
  ) async throws -> StoredBatch {
    try await store(try appBatch(records, environment: environment), of: shop, at: now)
  }

  fileprivate func events() async throws -> [[String]] {
    try await store.storedRows("group_hours", ["group_id", "events"], by: "group_id")
  }

  fileprivate func crashed() async throws -> [[String]] {
    try await store.storedRows("launch_hours", ["launches", "crashed"], by: "hour")
  }
}

/// Android gives an exit again to the next launch where the batch of the one before was stored and its answer lost: it comes by
/// another batch, and counts once.
@Test func anExitOfAnotherBatchCountsOnce() async throws {
  try await withService { service, _, _ in
    #expect(try await service.send([exit(1)]).reports == 1)
    let again = try await service.send([exit(1), exit(2)])
    #expect(again.duplicateReports == 1)
    #expect(again.reports == 1)
    #expect(try service.bodies() == 2, "the file of the one sent again is gone")
    #expect(try await service.readAll(now: now) == 2)
    #expect(try await service.events() == [["INTEGER 1", "INTEGER 2"]])
    #expect(try await service.crashed() == [["INTEGER 0", "INTEGER 2"]])
  }
}

/// A debug build's crash is read, so that it can be shown, and keeps its file and its lines: it makes no group and is counted
/// in nothing.
@Test func aDebugBuildsCrashIsKeptAndCountedInNothing() async throws {
  try await withService { service, _, _ in
    _ = try await service.send([exit(1, before: [line])], environment: .debug)
    #expect(try await service.readAll(now: now) == 1)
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
    #expect(try await service.readAll(now: now) == 1)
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

/// A crash whose group a symbol file would tell is counted in its launch and stands with its file in no group.
@Test func aCrashWithoutItsSymbolFileCountsInItsLaunchAlone() async throws {
  try await withService { service, _, _ in
    _ = try await service.send([exit(1, file: unread)])
    #expect(try await service.readAll(now: now) == 1)
    #expect(try await service.events() == [])
    #expect(try await service.crashed() == [["INTEGER 0", "INTEGER 1"]])
    #expect(try service.bodies() == 1)
  }
}

/// Past the day's whole number, of its rows as of its bytes, nothing is stored and each crash is counted: in its launch and its
/// group, but for one whose group a symbol file would tell, which the answer says.
@Test(arguments: [(rowsPerSenderDay, 0), (1, bytesPerSenderDay)])
func pastTheDayACrashIsCountedAndNotStored(rows: Int, bytes: Int) async throws {
  try await withService { service, _, _ in
    _ = try await service.send([exit(1)])
    #expect(try await service.readAll(now: now) == 1)
    try await service.use(rows: rows, bytes: bytes, at: now)
    let sent = try await service.send([exit(2), exit(3, file: unread), exit(4, reason: 10)])
    #expect(sent.reports == 0)
    #expect(sent.pastDay == 3)
    #expect(sent.inNoGroup == 1)
    #expect(try await service.readAll(now: now) == 0)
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
    #expect(try await service.readAll(now: now) == 1)
    try await service.store.write { tx in
      let release = try tx.ensureRelease(service: server, version: "c1", build: "", at: now)
      func made(_ name: String, _ service: ServiceID, _ sender: IngestKeyKind) throws -> Bool {
        try tx.group(
          fingerprint: name, title: name, outcome: .loggedError, isAWarning: false,
          release: release,
          on: ArrivalDay(service: service, sender: sender, at: now)) != nil
      }
      for number in 1..<maxNewGroupsPerDay { #expect(try made("\(number)", app, .app)) }
      #expect(try !made("one more", app, .app))
      #expect(try made("1", app, .app), "one that there is takes no place")
      #expect(try made("a server's", server, .server))
    }
    _ = try await service.send([exit(2, method: "other"), exit(3)])
    #expect(try await service.readAll(now: now) == 2)
    #expect(try await service.events() == [["INTEGER 1", "INTEGER 2"]])
    #expect(try await service.crashed() == [["INTEGER 0", "INTEGER 3"]])
  }
}

/// An install id is the app's own word, and a copied device or a caller repeats one: each project has its own report, and one
/// sent again to the same is not counted again.
@Test func theSameReportsOfTwoProjectsAppsAreStoredInEach() async throws {
  try await withService { service, _, _ in
    let notes = try await service.store.write { tx in
      try #require(try tx.insertProject(slug: "notes"))
    }
    let records = [exit(1), exit(2), exit(3, reason: 6)]
    for (project, id, reports) in [(shop, 1, 3), (notes, 1, 3), (shop, 2, 0)] {
      let batch = try appBatch(records, id: "0a1b2c3d-0000-4000-8000-00000000000\(id)")
      let stored = try await service.store(batch, of: project, at: now)
      #expect(stored.reports == reports, "batch \(id) of \(project)")
      #expect(stored.duplicateReports == 3 - reports, "batch \(id) of \(project)")
    }
  }
}
