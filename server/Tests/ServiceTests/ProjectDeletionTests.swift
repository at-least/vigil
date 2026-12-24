import Blobs
import Domain
import Foundation
import Testing
import VigilHarness

@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)
private let first = DebugID(kind: .elf, id: "0a")
private let second = DebugID(kind: .elf, id: "0b")

/// The files that stand under `symbols/`, a temporary one too.
private func symbolFiles(_ service: Service) throws -> [String] {
  let root = service.blobs.root
  return try FileManager.default.subpathsOfDirectory(atPath: root.path).filter {
    let values = try root.appending(path: $0).resourceValues(forKeys: [.isRegularFileKey])
    return $0.hasPrefix("symbols/") && values.isRegularFile == true
  }
}

/// A project's files are deleted before the transaction that deletes its rows, and an upload that comes to the writer
/// first places its file between the two: the transaction deletes that one, which no command would come to again.
@Test func aFilePlacedWhileItsProjectsRowsAreStillThereIsDeletedWithThem() async throws {
  try await withService { service, _, _ in
    try await service.storeSymbolFile([1], ids: [first], project: shop, now: now)
    // the command's own connection, whose write waits while the file is there
    let root = service.blobs.root
    let held = root.appending(path: "database-fails")
    try Data("held 0".utf8).write(to: held)
    let command = Service(
      store: try await Store(
        path: root.appending(path: "vigil.db").path, failingWhileFileAt: held.path),
      blobs: service.blobs)
    // the project's folder goes last, after the file and its kind's folder: an upload before that could lose its own
    let folder = root.appending(path: "symbols/\(shop.rawValue)").path
    #expect(FileManager.default.fileExists(atPath: folder))
    let deletion = Task { try await command.deleteProject(slug: "shop") }
    let isBetween = try await becomesTrue { !FileManager.default.fileExists(atPath: folder) }
    #expect(isBetween)
    try await service.storeSymbolFile([2], ids: [second], project: shop, now: now)
    #expect(try symbolFiles(service).count == 1)
    try FileManager.default.removeItem(at: held)
    let ended = await deletion.result
    await command.close()
    _ = try ended.get()
    #expect(try symbolFiles(service) == [])
    #expect(try await service.project(slug: "shop") == nil)
  }
}

/// An upload that found its project and writes nothing before the project's deletion has ended: the deletion saw no file
/// of it, so it leaves none.
@Test func anUploadThatWritesAfterItsProjectsDeletionLeavesNoFile() async throws {
  try await withService { service, _, _ in
    _ = try await service.deleteProject(slug: "shop")
    await #expect(throws: ProjectDeleted.self) {
      try await service.storeSymbolFile([1], ids: [first, second], project: shop, now: now)
    }
    #expect(try symbolFiles(service) == [])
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
        let release = try tx.release(service: app, version: "1", build: "", debugIDs: [])
        _ = try tx.makeDeploy(of: release, at: now)
        for title in ["open", "fixed"] {
          let group = try tx.group(
            service: app, fingerprint: title, title: title, outcome: .crash, release: release)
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

/// The command is a process of its own beside serve: a write of serve's that waits has the writer between two pages, at the
/// latest after a few, as a machine under load asks for it late, and none of the project's keys is left by then. A deletion that is ended midway leaves the
/// project, which the same command then deletes.
@Test func aProjectIsDeletedInPagesBesideServesWrites() async throws {
  try await withService { service, app, _ in
    try await service.store.write { tx in
      try tx.insertIngestKey("k", project: shop, kind: .app, at: now)
      for batch in 0..<12 * rowsAPage {
        _ = try tx.insertBatch(project: shop, service: app, batchID: "\(batch)", at: now)
      }
    }
    let command = Service(
      store: try await Store(path: service.blobs.root.appending(path: "vigil.db").path),
      blobs: service.blobs)
    func isBegun() async throws -> Bool {
      try await service.store.storedRows("ingest_keys", ["key"]).isEmpty
    }
    let deletion = Task { try await command.deleteProject(slug: "shop") }
    #expect(try await becomesTrue(isBegun))
    func batchesLeft() async throws -> Int {
      try await service.store.storedRows("batches", ["batch_id"]).count
    }
    let before = try await batchesLeft()
    try await service.store.write { tx in _ = try tx.insertProject(slug: "meanwhile") }
    let after = try await batchesLeft()
    // a page may go while the batches are counted too
    #expect(before - after <= 4 * rowsAPage, "\(before) to \(after)")
    #expect(after > 0)
    deletion.cancel()
    await #expect(throws: AdminRefusal.self) { try await deletion.value }
    #expect(try await service.project(slug: "shop") != nil)
    let rest = try await command.deleteProject(slug: "shop")
    #expect(rest.rows > 0)
    #expect(rest.pages > 0)
    #expect(rest.longestPage > .zero)
    await command.close()
    let projects = try await service.store.storedRows("projects", ["slug"])
    #expect(projects == [["TEXT meanwhile"]])
    #expect(try await service.store.storedRows("batches", ["batch_id"]).isEmpty)
  }
}
