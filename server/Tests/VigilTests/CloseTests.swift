import Blobs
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
    let mark = try String(contentsOfFile: path + "-lost", encoding: .utf8)
    #expect(mark.contains("vigil.db was replaced by another file"))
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

#if os(Linux)
  /// A disk that takes no more, until the command has ended, is no loss: the command fails by the disk's own error and leaves no mark,
  /// and the next goes through once there is room.
  @Test func aCommandOnAFullDiskLeavesNoMark() async throws {
    try await withFolder { folder in
      _ = await #expect(processExitsWith: .success) { [folder = folder as URL] in
        let (settings, path) = try await made(in: folder)
        // no file of this process may be longer, as on a full disk
        signal(SIGXFSZ, SIG_IGN)
        func mayBe(_ bytes: rlim_t) throws {
          var limit = rlimit(rlim_cur: bytes, rlim_max: rlim_t.max)
          let isSet = unsafe setrlimit(__rlimit_resource_t(RLIMIT_FSIZE.rawValue), &limit) == 0
          let why = errorWords(errno)
          try #require(
            isSet, "wanted setrlimit to hold each file of this process to \(bytes) bytes: \(why)")
        }
        // without the limit nothing of what follows is asked: the test ends there
        let refused = try await #require(throws: Mistake.self) {
          try await withService(settings) { service in
            try mayBe(4096)
            do throws(AdminRefusal) {
              _ = try await service.createProject(slug: "full", now: Timestamp(rawValue: 1))
            } catch {
              throw words(error)
            }
          }
        }
        try mayBe(rlim_t.max)
        #expect(
          refused.words.contains("SQLite failed (778): disk I/O error, at the commit"),
          "\(refused.words)")
        #expect(refused.lost == nil)
        #expect(refused.exitStatus == 2)
        #expect(!FileManager.default.fileExists(atPath: path + "-lost"))
        try await admin(settings) { service throws(AdminRefusal) in
          _ = try await service.createProject(slug: "after", now: Timestamp(rawValue: 1))
        }
      }
    }
  }
#endif
