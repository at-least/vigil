import Domain
import Foundation
import Service
import Testing
import VigilHarness

@testable import vigil

/// The settings of a database that `init` made in `folder`, and its path.
private func made(in folder: URL) async throws -> (Settings, path: String) {
  let path = folder.appending(path: "vigil.db").path
  let settings = Settings(environment: ["DATABASE_PATH": path])
  _ = try await settings.install()
  return (settings, path)
}

/// An admin command that only reads finds a loss as it closes: it ends with that error, and the close writes no log into what is at
/// the path.
@Test func aCommandWhoseCloseFindsALossEndsWithIt() async throws {
  try await withFolder { folder in
    let (settings, path) = try await made(in: folder)
    var log = Data()
    let refused = await #expect(throws: Mistake.self) {
      try await withService(settings) { service in
        _ = try await service.createProject(slug: "shop", now: Timestamp(rawValue: 1))
        try FileManager.default.moveItem(atPath: path, toPath: path + ".away")
        try Data().write(to: URL(filePath: path))
        log = try Data(contentsOf: URL(filePath: path + "-wal"))
      }
    }
    #expect(refused?.exitStatus == noDatabaseExitStatus)
    #expect(refused?.words.contains("vigil.db was replaced by another file") == true)
    #expect(!log.isEmpty)
    #expect(try Data(contentsOf: URL(filePath: path)).isEmpty)
    #expect(try Data(contentsOf: URL(filePath: path + "-wal")) == log)
  }
}

/// The error that ended a command comes first, and what the close found after it is named beside it, with the status of a loss.
@Test func aCommandThatFailedAndCannotCloseSaysBoth() async throws {
  try await withFolder { folder in
    let (settings, path) = try await made(in: folder)
    let refused = await #expect(throws: Mistake.self) {
      try await withService(settings) { _ in
        try FileManager.default.moveItem(atPath: path, toPath: path + ".away")
        throw Mistake(words: "the first")
      }
    }
    #expect(refused?.exitStatus == noDatabaseExitStatus)
    #expect(
      refused?.words.hasPrefix(
        "the first. Nor was the database closed after it: while vigil had its database open, vigil.db was deleted or moved"
      ) == true)
  }
}
