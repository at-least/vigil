import Dispatch
public import Domain
public import Foundation
import Synchronization

/// Where a body lives, relative to `BLOB_DIR`.
public struct BlobKey: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: String

  public init(rawValue: String) {
    self.rawValue = rawValue
  }

  /// `<kind>/<project>/YYYY/MM/DD/HH/<name>` in UTC, so the sweep deletes a day as one directory.
  public static func dated(_ kind: DatedBody, project: ProjectID, at time: Timestamp, name: String)
    -> BlobKey
  {
    let seconds = time.rawValue.floorDivided(by: 1_000_000)
    let (year, month, day) = civilDate(daysSinceEpoch: seconds.floorDivided(by: 86_400))
    let hour = seconds.floorModulo(86_400) / 3_600
    let path = "\(year)/\(twoDigits(month))/\(twoDigits(day))/\(twoDigits(hour))"
    return BlobKey(rawValue: "\(kind.rawValue)/\(project.rawValue)/\(path)/\(name)")
  }

  public static func symbolFile(_ debugID: DebugID, project: ProjectID) -> BlobKey {
    BlobKey(
      rawValue: "\(symbols)/\(project.rawValue)/\(debugID.kind.rawValue)/\(debugID.id)")
  }

  /// The folder of the symbol files, beside one for each `DatedBody`.
  static let symbols = "symbols"

  /// Every folder that holds bodies of the project.
  static func folders(of project: ProjectID) -> [BlobKey] {
    (DatedBody.allCases.map(\.rawValue) + [symbols]).map {
      BlobKey(rawValue: "\($0)/\(project.rawValue)")
    }
  }
}

private func twoDigits(_ value: Int64) -> String {
  value < 10 ? "0\(value)" : "\(value)"
}

/// The proleptic Gregorian date of a day counted from 1970-01-01 (Howard Hinnant's `civil_from_days`).
func civilDate(daysSinceEpoch days: Int64) -> (year: Int64, month: Int64, day: Int64) {
  let shifted = days + 719_468
  let era = shifted.floorDivided(by: 146_097)
  let dayOfEra = shifted - era * 146_097
  let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
  let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
  let monthIndex = (5 * dayOfYear + 2) / 153
  let day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
  let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
  return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
}

/// The day counted from 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's `days_from_civil`).
func daysSinceEpoch(year: Int64, month: Int64, day: Int64) -> Int64 {
  let shiftedYear = month <= 2 ? year - 1 : year
  let era = shiftedYear.floorDivided(by: 400)
  let yearOfEra = shiftedYear - era * 400
  let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
  let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
  return era * 146_097 + dayOfEra - 719_468
}

extension Int64 {
  fileprivate func floorModulo(_ divisor: Int64) -> Int64 {
    self - floorDivided(by: divisor) * divisor
  }
}

/// The bodies kept by the hour.
public enum DatedBody: String, Sendable, CaseIterable {
  case reports
}

/// The system's words for a call that failed.
public func errorWords(_ code: Int32) -> String {
  unsafe "\(String(cString: strerror(code))) (errno \(code))"
}

/// A file or a folder under `BLOB_DIR` that the system failed. Its description names the path, what was tried and what to
/// do, and is what Foundation gives for the error's words too, which the refusals of `BLOB_DIR` say.
public protocol BlobError: LocalizedError, CustomStringConvertible {}

extension BlobError {
  public var errorDescription: String? { description }
}

/// A folder could not be flushed to the disk, so what was made or renamed in it may not outlast a power loss.
public struct FlushFailed: BlobError {
  public var path: String
  public var errno: Int32

  public var description: String {
    "the folder \(path) could not be flushed to the disk (open and fsync): \(errorWords(errno)). What was made in it may be "
      + "lost with the power, so it is not taken for stored: look at the disk that holds it (df, and dmesg for its "
      + "errors), and at whether the user vigil runs as may read the folder"
  }
}

public struct RenameFailed: BlobError {
  public var path: String
  public var errno: Int32

  public var description: String {
    "a file written whole beside \(path) could not be renamed to it: \(errorWords(errno)). What stood there stands: look at "
      + "what is at the path, where a folder takes no file's name, and at whether the user vigil runs as may write its "
      + "folder"
  }
}

/// The root could not be opened or locked: no answer to whether another process holds it.
public struct HoldFailed: BlobError {
  public var path: String
  public var errno: Int32

  public var description: String {
    "the folder \(path) could not be opened and locked (flock), so whether another vigil runs on it is not known: "
      + "\(errorWords(errno)). Look at whether the user vigil runs as may read the folder, and give one on a filesystem "
      + "that takes locks"
  }
}

/// The system gave no size for a file that is there.
public struct NoSize: BlobError {
  public var path: String

  public var description: String {
    "the system gave no size for the file \(path), and no reason: look at the filesystem that holds it (dmesg has its errors)"
  }
}

/// A body that is whole on the disk under a temporary name, and under its key once it is placed.
public struct UnplacedBody: Sendable {
  let temporary: URL
  let target: URL

  /// Renames the file over its key, and flushes the folder that holds the name, so a body placed outlasts a power loss,
  /// but where a folder on the way to it was found unflushed (`folderMaking`).
  public func place() throws {
    guard unsafe rename(temporary.path, target.path) == 0 else {
      throw RenameFailed(path: target.path, errno: errno)
    }
    try flush(folder: target.deletingLastPathComponent())
  }

  /// Deletes the file, where it was not placed: a full disk stays full while a body that never got its name lies there.
  public func discard() {
    try? FileManager.default.removeItem(at: temporary)
  }
}

/// Told of each folder that is flushed, in a test that counts them.
@TaskLocal var folderFlushed: (@Sendable (_ path: String) -> Void)?

/// Flushes a folder to the disk: the names in it, which a file's own flush does not write.
private func flush(folder: URL) throws {
  folderFlushed?(folder.path)
  let descriptor = unsafe open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
  guard descriptor >= 0 else { throw FlushFailed(path: folder.path, errno: errno) }
  defer { close(descriptor) }
  guard fsync(descriptor) == 0 else { throw FlushFailed(path: folder.path, errno: errno) }
}

/// Held while a folder is made, so a write that finds one of this process's finds it flushed, but where that flush threw.
/// That one, and one whose maker was killed before its flush, is found unflushed, until the system writes it by itself.
private let folderMaking = Mutex(())

/// Makes the folder and each on the way to it that is not there, flushing the one that holds each.
private func make(folder: URL) throws {
  try folderMaking.withLock { _ in
    var missing: [URL] = []
    var place = folder
    while !FileManager.default.fileExists(atPath: place.path) {
      missing.append(place)
      place = place.deletingLastPathComponent()
    }
    for folder in missing.reversed() {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      try flush(folder: folder.deletingLastPathComponent())
    }
  }
}

/// Creates the file with the bytes and flushes it to the disk; where that fails, it may stand there short.
private func create(_ file: URL, holding bytes: some DataProtocol) throws {
  try Data().write(to: file, options: .withoutOverwriting)
  // written from the caller's bytes as they are: a symbol file of 500 MiB is not copied into a Data first
  let handle = try FileHandle(forWritingTo: file)
  try handle.write(contentsOf: bytes)
  try handle.synchronize()
  try handle.close()
}

/// The files under `BLOB_DIR`.
public struct Blobs: Sendable {
  public let root: URL
  /// Where the reports' bodies are written, one batch's after another's: a flush holds its thread, and the threads that serve
  /// every request are as few as the machine's cores.
  private let appsWriting = DispatchQueue(label: "vigil.bodies.apps")
  private let serversWriting = DispatchQueue(label: "vigil.bodies.servers")

  public init(root: URL) {
    self.root = root
  }

  /// The queue of the bodies that a kind of key sends: apart, as any number of batches may come by the key that every copy
  /// of an app holds, and a server's SDK gives a request up after `requestTimeout`.
  func writing(by kind: IngestKeyKind) -> DispatchQueue {
    switch kind {
    case .app: appsWriting
    case .server: serversWriting
    }
  }

  func url(of key: BlobKey) -> URL {
    root.appending(path: key.rawValue)
  }

  /// Makes the root, where it is not there.
  public func makeRoot() throws {
    try make(folder: root)
  }

  /// Writes bodies under keys made for them, which no row names yet, so no file stands there and one that a kill cuts short
  /// is read by nobody. Each is flushed to the disk, and then each folder that holds them, once: when this returns no power
  /// loss takes one, but where a folder on the way was found unflushed (`folderMaking`), and a row may name it. A failure
  /// deletes those written. `kind` is of the key that sent them.
  public func write(unnamed bodies: [(key: BlobKey, bytes: Data)], by kind: IngestKeyKind)
    async throws
  {
    guard !bodies.isEmpty else { return }
    try await withCheckedThrowingContinuation { (written: CheckedContinuation<Void, any Error>) in
      writing(by: kind).async {
        written.resume(with: Result { try writeOnThisThread(unnamed: bodies) })
      }
    }
  }

  func writeOnThisThread(unnamed bodies: [(key: BlobKey, bytes: Data)]) throws {
    do {
      var folders: [URL] = []
      for body in bodies {
        let file = url(of: body.key)
        let folder = file.deletingLastPathComponent()
        if !folders.contains(folder) {
          try make(folder: folder)
          folders.append(folder)
        }
        try create(file, holding: body.bytes)
      }
      for folder in folders {
        try flush(folder: folder)
      }
    } catch {
      discard(unnamed: bodies.map(\.key))
      throw error
    }
  }

  /// Deletes bodies that no row came to name, those that are there. One that cannot be deleted goes with its day.
  public func discard(unnamed keys: [BlobKey]) {
    for key in keys {
      try? delete(key)
    }
  }

  /// Writes the body whole to a temporary file beside its key, flushed to the disk: what stands under the key stays
  /// until the body is placed there. The caller places it or discards it.
  public func writeBeside(_ key: BlobKey, _ bytes: some DataProtocol) throws -> UnplacedBody {
    let target = url(of: key)
    try make(folder: target.deletingLastPathComponent())
    let body = UnplacedBody(
      temporary: target.deletingLastPathComponent().appending(
        path: ".\(target.lastPathComponent).\(UUID().uuidString)"), target: target)
    do {
      try create(body.temporary, holding: bytes)
    } catch {
      body.discard()
      throw error
    }
    return body
  }

  /// Deletes every folder that holds bodies of the project.
  public func deleteBodies(of project: ProjectID) throws {
    for key in BlobKey.folders(of: project) where exists(key) {
      try delete(key)
    }
  }

  /// Writes and deletes a file in the root, throwing where a body could not be written: a root that does not exist
  /// is one.
  public func checkWritable() throws {
    let probe = root.appending(path: ".writable.\(UUID().uuidString)")
    try Data().write(to: probe)
    try FileManager.default.removeItem(at: probe)
  }

  /// Locks the root for this process, answering false when another process has. The descriptor is never closed: the
  /// kernel lets the lock go when the process ends, however it ends, so no file is left that says a dead one runs.
  public func hold() throws -> Bool {
    let descriptor = unsafe open(root.path, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { throw HoldFailed(path: root.path, errno: errno) }
    guard flock(descriptor, LOCK_EX | LOCK_NB) != 0 else { return true }
    let failure = errno
    close(descriptor)
    guard failure == EWOULDBLOCK else { throw HoldFailed(path: root.path, errno: failure) }
    return false
  }

  /// Deletes the temporary files a write killed midway left under `symbols/`, answering how many: nothing else
  /// deletes there, where a dated body's goes with its day. Only `serve` at its start may call it, as another
  /// process's upload in flight has one.
  public func deleteInterruptedSymbolFileWrites() throws -> Int {
    var deleted = 0
    let symbols = root.appending(path: BlobKey.symbols)
    for project in try names(in: symbols) {
      for kind in try names(in: symbols.appending(path: project)) {
        let folder = symbols.appending(path: "\(project)/\(kind)")
        for name in try names(in: folder) where name.hasPrefix(".") {
          try FileManager.default.removeItem(at: folder.appending(path: name))
          deleted += 1
        }
      }
    }
    return deleted
  }

  public func read(_ key: BlobKey) throws -> Data {
    try Data(contentsOf: url(of: key))
  }

  /// The size of a body, for who decides by it before a byte of the body is read.
  public func size(of key: BlobKey) throws -> Int {
    let path = url(of: key).path
    guard let size = try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int else {
      throw NoSize(path: path)
    }
    return size
  }

  /// A body as an array, held once: read a part at a time into one array of its size, never whole beside a copy of it.
  public func readBytes(_ key: BlobKey) throws -> [UInt8] {
    let size = try size(of: key)
    let file = try FileHandle(forReadingFrom: url(of: key))
    defer { try? file.close() }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(size)
    while let part = try file.read(upToCount: 1 << 20), !part.isEmpty {
      bytes.append(contentsOf: part)
    }
    return bytes
  }

  public func exists(_ key: BlobKey) -> Bool {
    FileManager.default.fileExists(atPath: url(of: key).path)
  }

  public func delete(_ key: BlobKey) throws {
    try FileManager.default.removeItem(at: url(of: key))
  }

  /// Deletes the dated bodies' directories (`<kind>/<project>/YYYY/MM/DD`) of the days before `day`, days since the
  /// epoch in UTC, and calls `deleted` after each, so where one cannot be deleted, or its task is cancelled, those before it
  /// are known; a name that is no date is left alone.
  public func deleteDays(before day: Int64, deleted: () -> Void) throws {
    for kind in DatedBody.allCases {
      for project in try names(in: root.appending(path: kind.rawValue)) {
        let projectFolder = root.appending(path: "\(kind.rawValue)/\(project)")
        for year in try names(in: projectFolder) {
          guard let y = Int64(year), (0...9_999).contains(y) else { continue }
          for month in try names(in: projectFolder.appending(path: year)) {
            guard let m = Int64(month), (1...12).contains(m) else { continue }
            for date in try names(in: projectFolder.appending(path: "\(year)/\(month)")) {
              guard let d = Int64(date), (1...31).contains(d),
                daysSinceEpoch(year: y, month: m, day: d) < day
              else { continue }
              // asked before a day and not after it, so no folder that a stop left empty waits for its month's end
              try Task.checkCancellation()
              try FileManager.default.removeItem(
                at: projectFolder.appending(path: "\(year)/\(month)/\(date)"))
              deleted()
            }
            // a month or a year is tried once all of it is before `day`, whichever pass emptied it: a body may be on its way
            // into one that is not over, and would go with the folder
            if daysSinceEpoch(year: m == 12 ? y + 1 : y, month: m % 12 + 1, day: 1) <= day {
              try removeIfEmpty(projectFolder.appending(path: "\(year)/\(month)"))
            }
          }
          if daysSinceEpoch(year: y + 1, month: 1, day: 1) <= day {
            try removeIfEmpty(projectFolder.appending(path: year))
          }
        }
      }
    }
  }

  private func removeIfEmpty(_ folder: URL) throws {
    if try names(in: folder).isEmpty {
      try FileManager.default.removeItem(at: folder)
    }
  }

  /// The names in a folder, sorted; none when it does not exist.
  private func names(in folder: URL) throws -> [String] {
    var isFolder: ObjCBool = false
    guard unsafe FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder),
      isFolder.boolValue
    else { return [] }
    return try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
  }
}
