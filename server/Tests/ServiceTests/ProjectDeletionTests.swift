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
    try ended.get()
    #expect(try symbolFiles(service) == [])
    #expect(try await service.project(slug: "shop") == nil)
  }
}

/// An upload that found its project and writes nothing before the project's deletion has ended: the deletion saw no file
/// of it, so it leaves none.
@Test func anUploadThatWritesAfterItsProjectsDeletionLeavesNoFile() async throws {
  try await withService { service, _, _ in
    try await service.deleteProject(slug: "shop")
    await #expect(throws: ProjectDeleted.self) {
      try await service.storeSymbolFile([1], ids: [first, second], project: shop, now: now)
    }
    #expect(try symbolFiles(service) == [])
  }
}
