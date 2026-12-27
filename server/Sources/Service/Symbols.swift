import Blobs
public import Domain
public import Foundation
import MarkRuns
import Store
import Symbolicate

/// The project a symbol file was uploaded to was deleted before the file was stored.
public struct ProjectDeleted: Error {}

/// What an upload stored: the ids read from inside its file, its bytes as they were sent, and the files it replaced that could not
/// be deleted.
public struct StoredUpload: Sendable {
  public var ids: [DebugID]
  public var bytes: Int
  public var replacedLeft: [SymbolFileLeft] = []
}

/// A symbol file that no row names, so nobody needs it, and that could not be deleted: its place under `BLOB_DIR`, and why.
/// Of a folder of symbol files, one whose names could not be read.
public struct SymbolFileLeft: Equatable, Sendable {
  public var file: String
  public var error: String

  init(_ key: BlobKey, _ error: any Error) {
    file = key.rawValue
    self.error = String(describing: error)
  }
}

extension Service {
  public func project(slug: String) async throws -> Project? {
    try await store.read { tx in try tx.project(slug: slug) }
  }

  /// Holds the blob directory for the one `serve` that may run on it, until this process ends; false when another
  /// process holds it. An admin command runs beside a serve, so it holds nothing.
  public func holdBlobs() throws -> Bool {
    try blobs.hold()
  }

  /// Deletes the symbol files that no row names, answering how many: what an upload killed midway left, what one was
  /// replacing and what a project's deletion was deleting as it was killed, or what either could not delete. `left` is told of each that could not be deleted
  /// and `unread` of each folder of them that could not be read, which end nothing: vigil serves without. Only `serve` calls it, at its start, once it holds the blobs, as an upload in flight to
  /// another has such a file.
  public func deleteInterruptedUploads(
    left: @escaping @Sendable (SymbolFileLeft) -> Void,
    unread: @escaping @Sendable (SymbolFileLeft) -> Void
  ) async throws -> Int {
    let blobs = self.blobs
    return try await store.read { tx in
      try blobs.deleteSymbolFiles(
        unless: { try tx.namesSymbolFile($0.rawValue) },
        left: { key, error in left(SymbolFileLeft(key, error)) },
        unread: { folder, error in unread(SymbolFileLeft(folder, error)) })
    }
  }

  /// Stores a symbol file once, for each id read from inside it: `receive` is given what appends a part of the body to the
  /// file. The file is whole in memory from when its ids' reading begins, for which it waits its turn, until that ends, with
  /// what the reading makes of it no more than `uploadBytes`. Throws `UploadRefusal` of a file that is refused, `NoTurn` of one that
  /// had no turn, `ProjectDeleted` where the project was deleted since the caller found it, and what `receive` threw.
  ///
  /// Whether a file stays is told by the rows alone. The file is whole before the transaction that has its ids' rows name
  /// it, and one that no row came to name is deleted here. An earlier upload's is deleted once that transaction is
  /// committed, where its last id was taken from it, and a project's once its rows are gone (`deleteProject`).
  /// `deleteInterruptedUploads` finds what a kill leaves of each.
  public func storeSymbolFile(
    project: ProjectID, now: Timestamp,
    receiving receive: (_ append: (Data) throws -> Void) async throws -> Void
  ) async throws -> StoredUpload {
    try await lookForTheDatabasesFiles()
    let file = try blobs.newSymbolFile(of: project)
    var bytes = 0
    let ids: [DebugID]
    let replaced: [String]
    do {
      try await receive { part in
        try file.append(part)
        bytes += part.count
      }
      ids = try await readingTurn.taking(waiting: uploadWaits) { try readIDs(of: file) }
      try file.flushBytes()
      replaced = try await store.write { tx in
        guard try tx.read.hasProject(project) else { throw ProjectDeleted() }
        try file.flushName()
        return try tx.setSymbolFile(
          file.key.rawValue, answersFor: ids, project: project, at: now)
      }
    } catch {
      // once the database is lost no file goes, whatever names it: a start deletes what no row does
      if store.lost == nil { file.discard() }
      throw error
    }
    var stored = StoredUpload(ids: ids, bytes: bytes)
    // the last backup may name one, and goes back where the database was lost since
    for key in replaced.map(BlobKey.init(rawValue:)) where store.lost == nil {
      do {
        try blobs.delete(key)
      } catch {
        // stored all the same, so the caller is answered that
        stored.replacedLeft.append(SymbolFileLeft(key, error))
      }
    }
    return stored
  }

  /// The ids the file answers for. A mapping's long runs of marks are cut in the file: it is text whole, while a native
  /// file's strings lie at offsets, and are cut where DebugInfo reads one.
  private func readIDs(of file: NewSymbolFile) throws -> [DebugID] {
    var bytes = try file.bytes()
    let ids = try identify(bytes, sharing: uploadBytes)
    if ids.contains(where: { $0.kind == .r8Mapping }) {
      let sent = bytes.count
      cutLongMarkRuns(inText: &bytes)
      // a cut takes bytes out and changes none, so a mapping as long as it was sent is as it was sent
      if bytes.count != sent { try file.replace(with: bytes) }
    }
    return ids
  }
}
