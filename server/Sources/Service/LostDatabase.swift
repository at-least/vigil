import Blobs
public import Domain
import Foundation
import Store

/// No whole copy of a lost database has its name.
public struct DatabaseNotCopied: Error, Equatable, Sendable {
  public enum Cause: Equatable, Sendable {
    /// Pages of the database are gone, so that no other copy is whole either.
    case pagesAreGone
    /// A file is at the copy's name, as that of a copy begun in the same second is.
    case nameIsTaken
    /// None was begun, as a read or a write had failed of the lost file by then.
    case aReadFailed
    case other
  }

  public var reason: String
  public var cause: Cause
}

extension Service {
  public var databasePath: String { store.path }

  /// What was found lost of the database, nil while nothing was: from then on every write throws it.
  public var databaseLost: DatabaseLost? { store.lost }

  /// Why the copy just made of it may lack rows, nil where it has them all.
  public func doubtOfTheCopy() async -> String? { await store.doubtOfTheCopy() }

  /// Where a copy begun at `now` goes: beside the database, the one folder that the unit lets vigil write, and under a name of
  /// its own second, which nothing else writes: `savedCopy` finds it by that name.
  public func copyPath(at now: Timestamp) -> String {
    let time = shown(Timestamp(clampingMilliseconds: now.milliseconds)).prefix {
      $0 != "." && $0 != "Z"
    }
    let name = "saved-" + time.filter { $0 != "-" && $0 != ":" } + ".db"
    return URL(filePath: store.path).deletingLastPathComponent().appending(path: name).path
  }

  /// Saves the lost database whole at `path`. It is written under another name and has this one only once it is whole, so a
  /// file of this name is never a part of one; where something has it already nothing is written. Answers why a power loss may
  /// still take the copy, where its folder could not be flushed. Once a read or a write has failed of the lost file, one is made
  /// `evenAfterAFailedRead` alone.
  public func copyDatabase(to path: String, evenAfterAFailedRead: Bool)
    async throws(DatabaseNotCopied) -> String?
  {
    var found = stat()
    guard unsafe lstat(path, &found) != 0 else {
      throw DatabaseNotCopied(
        reason: "something is at \(path) already, and is not written over", cause: .nameIsTaken)
    }
    let unfinished = path + ".unfinished"
    let notFlushed: String?
    do {
      notFlushed = try await store.writeCopy(
        to: unfinished, evenAfterAFailedRead: evenAfterAFailedRead)
    } catch {
      let cause: DatabaseNotCopied.Cause =
        switch error.cause {
        case .pagesAreGone: .pagesAreGone
        case .aReadFailed: .aReadFailed
        case .other: .other
        }
      throw DatabaseNotCopied(reason: error.reason, cause: cause)
    }
    do {
      try Blobs.place(URL(filePath: unfinished), at: URL(filePath: path))
      return notFlushed
    } catch let error as FlushFailed {
      return "the folder \(error.path) could not be flushed to the disk: \(errorWords(error.errno))"
    } catch {
      throw DatabaseNotCopied(
        reason:
          "a copy is at \(unfinished), and could not be given its name: \(error). It can lack rows where another file was at the "
          + "database's path meanwhile, if only for a time, where the log or the -shm file went while the database's file still "
          + "stood, or where a program opened the moved file where it is now",
        cause: .other)
    }
  }
}

/// The newest copy that a vigil saved of a lost database beside `path`, nil where none lies there. A file by any other
/// name than `copyPath`'s is another's. Where no whole one does, `orAnUnfinishedOne` asks for one that is being written, was cut
/// midway or could not be given its name: its rows may name files of `BLOB_DIR` too.
public func savedCopy(besideDatabase path: String, orAnUnfinishedOne: Bool = false) throws
  -> String?
{
  let folder = URL(filePath: path).deletingLastPathComponent()
  // a path written wrong may be in no folder
  guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
  let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
  let whole = names.filter { $0.wholeMatch(of: /saved-[0-9]{8}T[0-9]{6}\.db/) != nil }.max()
  let unfinished =
    orAnUnfinishedOne
    ? names.filter { $0.wholeMatch(of: /saved-[0-9]{8}T[0-9]{6}\.db\.unfinished/) != nil }.max()
    : nil
  return (whole ?? unfinished).map { folder.appending(path: $0).path }
}
