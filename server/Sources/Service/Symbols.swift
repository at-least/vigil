import Blobs
public import Domain
import Foundation
import Store

/// The project a symbol file was uploaded to was deleted before the file was stored.
public struct ProjectDeleted: Error {}

extension Service {
  public func project(slug: String) async throws -> Project? {
    try await store.read { tx in try tx.project(slug: slug) }
  }

  /// Holds the blob directory for the one `serve` that may run on it, until this process ends; false when another
  /// process holds it. An admin command runs beside a serve, so it holds nothing.
  public func holdBlobs() throws -> Bool {
    try blobs.hold()
  }

  /// Deletes what an upload killed midway left on the disk, answering how many files; only `serve` calls it, at its
  /// start, once it holds the blobs, as an upload in flight to another has such a file.
  public func deleteInterruptedUploads() throws -> Int {
    try blobs.deleteInterruptedSymbolFileWrites()
  }

  /// Stores a symbol file under each id read from inside it, replacing an earlier upload of that id; `ProjectDeleted`
  /// where the project was deleted since the caller found it. The bodies are written before the transaction and placed
  /// last in it, once their rows are taken: an upload that fails before that leaves no file, and what a row named as it
  /// was; one that fails as it is placed or committed may leave a whole file with no row, which the next upload of the id
  /// replaces and the project's deletion deletes.
  public func storeSymbolFile(_ data: [UInt8], ids: [DebugID], project: ProjectID, now: Timestamp)
    async throws
  {
    var bodies: [UnplacedBody] = []
    do {
      for id in ids {
        bodies.append(try blobs.writeBeside(.symbolFile(id, project: project), data))
      }
      let written = bodies
      try await store.write { tx in
        for id in ids {
          try tx.upsertSymbolFile(
            project: project, debugID: id,
            blobKey: BlobKey.symbolFile(id, project: project).rawValue, at: now)
        }
        for body in written {
          try body.place()
        }
      }
    } catch {
      for body in bodies {
        body.discard()
      }
      // where the database does not answer this either, the first failure is the one to say
      let hasProject = try? await store.read { tx in try tx.hasProject(project) }
      throw hasProject == false ? ProjectDeleted() : error
    }
  }
}
