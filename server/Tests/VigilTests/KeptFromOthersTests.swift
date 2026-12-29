import Foundation
import Testing
import VigilHarness

@testable import vigil

private func mode(_ path: String) throws -> Int {
  let attributes = try FileManager.default.attributesOfItem(atPath: path)
  return try #require(attributes[.posixPermissions] as? Int, "\(path) has no permissions")
}

/// SQLite keeps the log and the shared memory of a database behind a link beside the link's target, and all three hold ingest keys and
/// users' lines: a command that opens the database through the link keeps each from others' reading.
@Test func theFilesOfADatabaseBehindALinkAreKeptFromOthers() async throws {
  try await withFolder { folder in
    let files = FileManager.default
    let disk = folder.appending(path: "disk")
    try files.createDirectory(at: disk, withIntermediateDirectories: false)
    let database = disk.appending(path: "vigil.db").path
    let itself = Settings(environment: ["DATABASE_PATH": database])
    _ = try await itself.install()
    let link = folder.appending(path: "link.db").path
    try files.createSymbolicLink(atPath: link, withDestinationPath: database)
    let blobs = disk.appending(path: "blobs").path
    let throughTheLink = Settings(environment: ["DATABASE_PATH": link, "BLOB_DIR": blobs])
    // held open meanwhile, as by serve: the last to close it deletes the two beside it
    try await withService(itself) { _ in
      let all = [database, database + "-wal", database + "-shm"]
      for file in all { try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file) }
      try await withService(throughTheLink) { _ in }
      for file in all {
        let bits = try mode(file)
        #expect(bits == 0o640, "wanted 640 of \(file), which is \(String(bits, radix: 8))")
      }
    }
  }
}

#if os(Linux)
  /// `/proc/self/status` stands for another user's file, as nobody may change its mode, root neither.
  @Test func anothersFileIsNamedAsItIsAndDatabasePathAsItIsSet() throws {
    let settings = Settings(environment: ["DATABASE_PATH": "/x/link.db"])
    let refused = try #require(throws: Mistake.self) {
      try settings.keepTheDatabaseFromOthers(at: "/proc/self/status")
    }
    #expect(
      refused.words
        == "DATABASE_PATH is /x/link.db, and /proc/self/status is another user's file, which vigil cannot "
        + "keep from others' reading: chown it to the user vigil runs as")
  }
#endif
