import Blobs
import Domain
import Foundation
import Synchronization
import Testing
import VigilHarness

@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)

/// The files that stand under `symbols/`, by their keys, one that no row names too.
func symbolFiles(_ service: Service) throws -> [String] {
  let root = service.blobs.root
  return try FileManager.default.subpathsOfDirectory(atPath: root.path).filter {
    let values = try root.appending(path: $0).resourceValues(forKeys: [.isRegularFileKey])
    return $0.hasPrefix("symbols/") && values.isRegularFile == true
  }
}

/// An R8 mapping of the id, its text after its header `text`.
func mapping(_ id: String, _ text: String = "") -> Data {
  Data("# pg_map_id: \(id)\n\(text)".utf8)
}

/// Stores a symbol file of the project whose body comes in one part.
@discardableResult
func store(_ body: Data, in service: Service) async throws -> [DebugID] {
  try await service.storeSymbolFile(
    project: shop, now: now, receiving: { append in try append(body) },
    readingAlone: { read in try read() }
  ).ids
}

/// The files that stand under `reports/`.
private func reportBodies(_ service: Service) throws -> [String] {
  try FileManager.default.subpathsOfDirectory(atPath: service.blobs.root.path).filter {
    $0.hasPrefix("reports/") && $0.hasSuffix("body")
  }
}

/// Of a project's files the dated bodies go before its rows, so that the same command ends a deletion that was killed, and
/// the symbol files after them: no row names one that is gone, and a start deletes what a kill leaves of them.
@Test func aDeletionTakesTheSymbolFilesOnceNoRowNamesThem() async throws {
  try await withService { service, _, _ in
    let ids = try await store(mapping("0a"), in: service)
    let body = BlobKey.dated(.reports, project: shop, at: now, name: "body")
    try await service.blobs.write(unnamed: [(key: body, bytes: Data())], by: .app)
    // the command's own connection, whose write waits while the file is there
    let root = service.blobs.root
    let held = root.appending(path: "database-fails")
    try Data("held 0".utf8).write(to: held)
    let command = Service(
      store: try await Store(
        path: root.appending(path: "vigil.db").path, failingWhileFileAt: held.path),
      blobs: service.blobs)
    let deletion = Task { try await command.deleteProject(slug: "shop") }
    // the last that the pass before the first transaction deletes
    let ofBodies = root.appending(path: "reports/1").path
    let isBetween = try await becomesTrue { !FileManager.default.fileExists(atPath: ofBodies) }
    #expect(isBetween)
    #expect(try reportBodies(service) == [])
    // killed here, each row still names a file that is there
    let named = try await service.store.read { tx in try tx.symbolFiles(project: shop, ids: ids) }
    let standing = try symbolFiles(service)
    #expect(named.map(\.blobKey) == standing)
    #expect(named.count == 1)
    // what comes meanwhile goes with the rest: an upload, and a batch's body
    try await store(mapping("0b"), in: service)
    try await service.blobs.write(unnamed: [(key: body, bytes: Data())], by: .app)
    #expect(try symbolFiles(service).count == 2)
    try FileManager.default.removeItem(at: held)
    let ended = await deletion.result
    await command.close()
    _ = try ended.get()
    #expect(try symbolFiles(service) == [])
    #expect(try reportBodies(service) == [])
    #expect(try await service.project(slug: "shop") == nil)
  }
}

/// The deletion took its folder with its file in it, or found neither yet: either way the upload stores nothing and leaves
/// nothing.
@Test func anUploadWhoseProjectIsDeletedAsItComesLeavesNoFile() async throws {
  try await withService { service, _, _ in
    await #expect(throws: ProjectDeleted.self) {
      try await service.storeSymbolFile(
        project: shop, now: now,
        receiving: { append in
          try append(mapping("0a").prefix(5))
          _ = try await service.deleteProject(slug: "shop")
          try append(mapping("0a").dropFirst(5))
        }, readingAlone: { read in try read() })
    }
    let left = try symbolFiles(service)
    #expect(left == [])
    await #expect(throws: ProjectDeleted.self) {
      try await store(mapping("0a"), in: service)
    }
    let leftAgain = try symbolFiles(service)
    #expect(leftAgain == [])
  }
}

/// The lists of an agent hold every project's findings, each with the group or the service it is of: a project that is
/// half gone, for a moment or since its deletion was killed, leaves them readable after each row that went.
@Test func aProjectHalfDeletedLeavesEveryProjectsStatusAndFindingsReadable() async throws {
  try await withService { service, app, _ in
    try await service.store.write { tx in
      let other = try #require(try tx.insertProject(slug: "other"))
      let ios = try tx.ensureService(project: other, name: "ios").id
      for (project, app) in [(shop, app), (other, ios)] {
        let release = try tx.ensureRelease(service: app, version: "1", build: "", at: now)
        _ = try tx.makeDeploy(of: release, at: now)
        for title in ["open", "fixed"] {
          let group = try #require(
            try tx.group(
              service: app, fingerprint: title, title: title, outcome: .crash, release: release,
              at: now))
          _ = try tx.countErrors(
            1, in: group, release: release, instance: "i", launch: nil, at: now)
          let finding = try tx.openUntracked(
            project: project,
            Untracked(
              subject: .group(group, installs: GroupInstalls(installs: 1, isAtLeast: false)),
              events: 1, exposure: .whole(1), from: now, to: now), by: vigil, at: now)
          guard title == "fixed" else { continue }
          try tx.move(
            finding,
            to: .fixed(
              commit: CommitSHA(rawValue: String(repeating: "c9", count: 20)), declaredAt: now,
              by: TokenName(rawValue: "a")), by: "a", at: now)
        }
      }
    }
    var pages = 0
    while try await service.store.write({ tx in try tx.deletePage(of: shop, rows: 1) }) > 0 {
      pages += 1
      _ = try await service.status(slug: nil, now: now)
      _ = try await service.workList(all: true, after: nil, limit: 100, now: now)
    }
    #expect(pages > 10)
    let left = try await service.store.read { tx in
      try tx.findings(all: true, after: nil, limit: 100).count
    }
    #expect(left == 2, "the other project's")
  }
}

/// The command is a process of its own beside serve: a write of serve's that waits asks for the writer again at most 100 ms
/// after it did (OneSQLite's `BusyWait`), so between two pages the command leaves it free for longer. None of the project's
/// keys is left after the first. A deletion that is ended midway, here between two pages, where the lever has it wait for its
/// end, leaves the project, which the same command then deletes.
@Test func aProjectIsDeletedInPagesBesideServesWrites() async throws {
  try await withService { service, app, _ in
    try await service.store.write { tx in
      try tx.insertIngestKey("k", project: shop, kind: .app, at: now)
      for batch in 0..<12 * rowsAPage {
        _ = try tx.insertBatch(project: shop, service: app, batchID: "\(batch)", at: now)
      }
    }
    let root = service.blobs.root
    let held = root.appending(path: "database-fails")
    try Data("held 2".utf8).write(to: held)
    let command = Service(
      store: try await Store(
        path: root.appending(path: "vigil.db").path, failingWhileFileAt: held.path),
      blobs: service.blobs)
    func isBegun() async throws -> Bool {
      try await service.store.storedRows("ingest_keys", ["key"]).isEmpty
    }
    let deletion = Task { try await command.deleteProject(slug: "shop") }
    #expect(try await becomesTrue(isBegun))
    try await service.store.write { tx in _ = try tx.insertProject(slug: "meanwhile") }
    deletion.cancel()
    await #expect(throws: AdminRefusal.self) { try await deletion.value }
    try FileManager.default.removeItem(at: held)
    #expect(try await service.project(slug: "shop") != nil)
    let began = ContinuousClock.now
    let rest = try await command.deleteProject(slug: "shop")
    let took = ContinuousClock.now - began
    #expect(took > .milliseconds(100) * rest.pages, "\(rest.pages) pages in \(took)")
    #expect(rest.rows > 0)
    #expect(rest.pages > 0)
    #expect(rest.longestPage > .zero)
    await command.close()
    let projects = try await service.store.storedRows("projects", ["slug"])
    #expect(projects == [["TEXT meanwhile"]])
    #expect(try await service.store.storedRows("batches", ["batch_id"]).isEmpty)
  }
}

/// A loss is told as one, in a deletion with the project that a copy may still hold, before a file of the project goes.
@Test func anAdminCommandThatMeetsALossIsRefusedForIt() async throws {
  try await withService { service, _, _ in
    try await store(mapping("0a"), in: service)
    let body = BlobKey.dated(.reports, project: shop, at: now, name: "body")
    try await service.blobs.write(unnamed: [(key: body, bytes: Data())], by: .app)
    let path = service.databasePath
    // the command is a process of its own, which has found nothing before
    let command = Service(store: try await Store(path: path), blobs: service.blobs)
    try FileManager.default.moveItem(atPath: path, toPath: path + ".away")
    let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)
    await #expect(throws: AdminRefusal.databaseLost(lost, deleting: nil)) {
      try await service.createProject(slug: "another", now: now)
    }
    await #expect(throws: AdminRefusal.databaseLost(lost, deleting: "shop")) {
      try await command.deleteProject(slug: "shop")
    }
    #expect(try reportBodies(service).count == 1)
    #expect(try symbolFiles(service).count == 1)
  }
}

/// The last write of a deletion deletes the bodies that came since the first pass, which no rollback brings back: where the file
/// was lost by then it deletes none, as the copy of the vigil that runs on has their rows.
@Test func aDeletionWhoseLastWriteFindsTheDatabaseLostDeletesNoBody() async throws {
  try await withService { service, _, _ in
    let root = service.blobs.root
    let held = root.appending(path: "database-fails")
    // the rows go by the first, and the second finds none
    try Data("held 2".utf8).write(to: held)
    let path = service.databasePath
    let command = Service(
      store: try await Store(path: path, failingWhileFileAt: held.path), blobs: service.blobs)
    let deletion = Task { try await command.deleteProject(slug: "shop") }
    let isAtTheLast = try await becomesTrue { command.store.writesBegun.withLock { $0 } == 3 }
    #expect(isAtTheLast)
    #expect(try await service.store.storedRows("services", ["name"]).isEmpty)
    let body = BlobKey.dated(.reports, project: shop, at: now, name: "body")
    try await service.blobs.write(unnamed: [(key: body, bytes: Data())], by: .app)
    try FileManager.default.moveItem(atPath: path, toPath: path + ".away")
    try FileManager.default.removeItem(at: held)
    let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)
    await #expect(throws: AdminRefusal.databaseLost(lost, deleting: "shop")) {
      try await deletion.value
    }
    #expect(try reportBodies(service).count == 1)
  }
}
