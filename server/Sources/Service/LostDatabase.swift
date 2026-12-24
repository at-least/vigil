import Blobs
public import Domain
import Foundation
import Store

/// A whole copy of a lost database, under its last name.
public struct DatabaseCopy: Equatable, Sendable {
  public var path: String
  /// The reports it holds, nil where they could not be counted once it was written, for the reason of `notCounted`.
  public var reports: Int?
  public var notCounted: String?
  /// Why a power loss may still take it: its folder could not be flushed.
  public var notFlushed: String?
}

/// No whole copy of a lost database has its name.
public struct DatabaseNotCopied: Error, Equatable, Sendable {
  public var reason: String
  /// Whether pages of the database are gone, so that no other copy is whole either.
  public var lacksPages: Bool
}

extension Service {
  public var databasePath: String { store.path }

  /// What was found lost of the database, nil while nothing was: from then on every write throws it.
  public var databaseLost: DatabaseLost? { store.lost }

  /// Where a copy begun at `now` goes: beside the database, the one folder that the unit lets vigil write, and under a name of
  /// its own second, which nothing else writes.
  public func copyPath(at now: Timestamp) -> String {
    let time = shown(Timestamp(clampingMilliseconds: now.milliseconds)).prefix {
      $0 != "." && $0 != "Z"
    }
    let name = copyBegins + time.filter { $0 != "-" && $0 != ":" } + copyEnds
    return URL(filePath: store.path).deletingLastPathComponent().appending(path: name).path
  }

  /// Saves the lost database whole at `path`. It is written under another name and has this one only once it is whole, so a
  /// file of this name is never a part of one; where something has it already nothing is written.
  public func copyDatabase(to path: String) async throws(DatabaseNotCopied) -> DatabaseCopy {
    var found = stat()
    guard unsafe lstat(path, &found) != 0 else {
      throw DatabaseNotCopied(
        reason: "something is at \(path) already, and is not written over", lacksPages: false)
    }
    let unfinished = path + ".unfinished"
    var copy = DatabaseCopy(path: path)
    do {
      copy.notFlushed = try await store.writeCopy(to: unfinished)
    } catch {
      throw DatabaseNotCopied(reason: error.reason, lacksPages: error.lacksPages)
    }
    do {
      try Blobs.place(URL(filePath: unfinished), at: URL(filePath: path))
    } catch let error as FlushFailed {
      copy.notFlushed = String(describing: error)
    } catch {
      throw DatabaseNotCopied(
        reason:
          "a whole copy is at \(unfinished), and could not be given its name \(path): \(error)",
        lacksPages: false)
    }
    // once it has its name, as a kill in the count would else leave a whole copy under the name of a part of one; a failure of
    // it takes nothing from the copy
    do {
      copy.reports = try await reportCount(ofCopy: path)
    } catch {
      copy.notCounted = String(describing: error)
    }
    return copy
  }
}

private func reportCount(ofCopy path: String) async throws -> Int {
  let copy = try await Store(path: path)
  let counted: Result<Int, any Error>
  do {
    counted = .success(try await copy.read { tx in try tx.reportCount() })
  } catch {
    counted = .failure(error)
  }
  await copy.close()
  return try counted.get()
}

/// What a copy's name begins and ends with, its time between them.
private let (copyBegins, copyEnds) = ("saved-", ".db")

/// The newest copy that a vigil saved of a lost database beside `path`, nil where none lies there: no Restore followed that
/// loss, as Restore puts the folder aside.
public func savedCopy(besideDatabase path: String) throws -> String? {
  let folder = URL(filePath: path).deletingLastPathComponent()
  // a path written wrong may be in no folder
  guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
  return try FileManager.default.contentsOfDirectory(atPath: folder.path)
    .filter { $0.hasPrefix(copyBegins) && $0.hasSuffix(copyEnds) }.max()
    .map { folder.appending(path: $0).path }
}
