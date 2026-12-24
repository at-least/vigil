import Blobs
import Domain
import Foundation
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
    try service.blobs.write(Data(), to: body)
    // the command's own connection, whose write waits while the file is there
    let root = service.blobs.root
    let held = root.appending(path: "database-fails")
    try Data("held 0".utf8).write(to: held)
    let command = Service(
      store: try await Store(
        path: root.appending(path: "vigil.db").path, failingWhileFileAt: held.path),
      blobs: service.blobs)
    let deletion = Task { try await command.deleteProject(slug: "shop") }
    let isBetween = try await becomesTrue { try reportBodies(service).isEmpty }
    #expect(isBetween)
    // killed here, each row still names a file that is there
    let named = try await service.store.read { tx in try tx.symbolFiles(project: shop, ids: ids) }
    let standing = try symbolFiles(service)
    #expect(named.map(\.blobKey) == standing)
    #expect(named.count == 1)
    // what comes meanwhile goes with the rest: an upload, and a batch's body
    try await store(mapping("0b"), in: service)
    try service.blobs.write(Data(), to: body)
    #expect(try symbolFiles(service).count == 2)
    try FileManager.default.removeItem(at: held)
    let ended = await deletion.result
    await command.close()
    try ended.get()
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
          try await service.deleteProject(slug: "shop")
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
