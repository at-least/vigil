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

  /// A key of its own for each symbol file uploaded, which the rows of all the ids it answers for name.
  static func newSymbolFile(of project: ProjectID) -> BlobKey {
    BlobKey(rawValue: "\(symbols)/\(project.rawValue)/\(UUID().uuidString.lowercased())")
  }

  /// The folder of the symbol files, beside one for each `DatedBody`.
  static let symbols = "symbols"

  /// The folder of the project's bodies of one kind.
  static func folder(_ kind: String, of project: ProjectID) -> BlobKey {
    BlobKey(rawValue: "\(kind)/\(project.rawValue)")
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

/// A folder could not be flushed to the disk, so what was made in it may not outlast a power loss.
public struct FlushFailed: BlobError {
  public var path: String
  public var errno: Int32

  public var description: String {
    "the folder \(path) could not be flushed to the disk (open and fsync): \(errorWords(errno)). What was made in it may be "
      + "lost with the power, so it is not taken for stored: look at the disk that holds it (df, and dmesg for its "
      + "errors), and at whether the user vigil runs as may read the folder"
  }
}

/// A file that is whole on the disk could not be given the name `path`.
public struct RenameFailed: BlobError {
  public var path: String
  public var errno: Int32

  public var description: String {
    "a file could not be given the name \(path) (rename): \(errorWords(errno)). Look at whether the user vigil runs as may "
      + "write in the folder that holds it, and at the filesystem (dmesg has its errors)"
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

/// A file could not be made.
public struct NotMade: BlobError {
  public var path: String
  public var errno: Int32

  public var description: String {
    "the file \(path) could not be made (open): \(errorWords(errno)). Look at the room of the disk that holds its folder, in "
      + "bytes and in files (df -h and df -i), at whether the user vigil runs as may write in the folder, and at the filesystem "
      + "(dmesg has its errors)"
  }
}

/// A folder that nothing was left in could not be deleted.
public struct FolderNotDeleted: BlobError, Equatable {
  public var path: String
  public var errno: Int32

  /// The error in the system's words.
  public var why: String { errorWords(errno) }

  public var description: String {
    "the folder \(path) is empty and could not be deleted (rmdir): \(why). Give the user vigil runs as the "
      + "right to write in the folder that holds it, and look at the filesystem (dmesg has its errors)"
  }
}

/// A project's folder, or what stands in it, is a link, through which a project's deletion deletes nothing.
public struct FolderIsALink: BlobError, Equatable {
  public var path: String
  public var target: String

  public var description: String {
    "\(path) is a link to \(target), and vigil deletes nothing through a link: delete this project's files there by hand, "
      + "then the link"
  }
}

/// A symbol file as its upload writes it, under the key its rows will name. Until they do it is nobody's: whoever made it
/// discards it where no row comes to name it, and `Blobs.deleteSymbolFiles` finds what a kill left.
public struct NewSymbolFile: Sendable {
  public let key: BlobKey
  private let url: URL
  /// Open to write and to read, so a deletion of the folder meanwhile fails no read of what was written.
  private let handle: FileHandle

  fileprivate init(_ key: BlobKey, at url: URL) throws {
    let descriptor = unsafe open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
    guard descriptor >= 0 else { throw NotMade(path: url.path, errno: errno) }
    self.key = key
    self.url = url
    handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
  }

  public func append(_ part: some DataProtocol) throws {
    try handle.write(contentsOf: part)
  }

  /// What was written, as an array.
  public func bytes() throws -> [UInt8] {
    let size = try handle.seekToEnd()
    try handle.seek(toOffset: 0)
    return try readToTheEnd(of: handle, size: Int(size))
  }

  /// Writes `bytes` in place of all that was written.
  public func replace(with bytes: [UInt8]) throws {
    try handle.truncate(atOffset: 0)
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: bytes)
  }

  public func flushBytes() throws {
    try handle.synchronize()
  }

  /// Flushes the folder that holds the name, so once a row names the file no power loss takes it, but where a folder on the
  /// way to it was found unflushed (`folderMaking`). The folder is there while the project's row is.
  public func flushName() throws {
    try flush(folder: url.deletingLastPathComponent())
  }

  /// Deletes the file, where no row names it: a full disk would stay full of a large upload that was not stored.
  public func discard() {
    try? FileManager.default.removeItem(at: url)
  }
}

/// Told of each folder that is flushed, in a test that counts them.
@TaskLocal var folderFlushed: (@Sendable (_ path: String) -> Void)?

/// The bytes of `file` from where it stands, `size` as far as is known: read a part at a time into one array of that size,
/// never whole beside a copy of it.
private func readToTheEnd(of file: FileHandle, size: Int) throws -> [UInt8] {
  var bytes: [UInt8] = []
  bytes.reserveCapacity(size)
  while let part = try file.read(upToCount: 1 << 20), !part.isEmpty {
    bytes.append(contentsOf: part)
  }
  return bytes
}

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

/// Makes the folder and each on the way to it that is not there, flushing the one that holds each. It goes
/// from `/` down, as a `.` or a `..` in the path is there once the folder before it is made.
private func make(folder: URL) throws {
  try folderMaking.withLock { _ in
    let files = FileManager.default
    guard !files.fileExists(atPath: folder.path) else { return }
    var place = URL(filePath: "/")
    for name in folder.pathComponents {
      let holder = place
      place.append(path: name)
      guard !files.fileExists(atPath: place.path) else { continue }
      try files.createDirectory(at: place, withIntermediateDirectories: false)
      try flush(folder: holder)
    }
  }
}

/// Creates the file with the bytes and flushes it to the disk; where that fails, it may stand there short.
private func create(_ file: URL, holding bytes: Data) throws {
  try Data().write(to: file, options: .withoutOverwriting)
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

  /// Renames a file that is whole on the disk to `target` in the same folder, and flushes that folder: `FlushFailed` where the
  /// file has its name and a power loss may take it back.
  public static func place(_ file: URL, at target: URL) throws {
    guard unsafe rename(file.path, target.path) == 0 else {
      throw RenameFailed(path: target.path, errno: errno)
    }
    try flush(folder: target.deletingLastPathComponent())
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

  /// Makes the empty file of a symbol file the project is sent.
  public func newSymbolFile(of project: ProjectID) throws -> NewSymbolFile {
    let key = BlobKey.newSymbolFile(of: project)
    let url = url(of: key)
    try make(folder: url.deletingLastPathComponent())
    return try NewSymbolFile(key, at: url)
  }

  /// Throws `FolderIsALink` where one of the folders of the project's files is a link, or nothing where a deletion can begin.
  public func checkForLinks(of project: ProjectID) throws {
    for kind in DatedBody.allCases.map(\.rawValue) + [BlobKey.symbols] {
      try checkIsNoLink(url(of: BlobKey.folder(kind, of: project)))
    }
  }

  /// Deletes the project's dated bodies, but those that a batch brings meanwhile, and gives the empty folders that stay.
  public func deleteDatedBodies(of project: ProjectID) throws -> [FolderNotDeleted] {
    var left: [FolderNotDeleted] = []
    for kind in DatedBody.allCases {
      try deleteFolder(
        ofAProject: url(of: BlobKey.folder(kind.rawValue, of: project)), left: &left)
    }
    return left
  }

  /// Deletes the project's symbol files, once no row names one, and gives the empty folder that stays: `deleteSymbolFiles`
  /// finds what a kill leaves of them. One that comes meanwhile is its upload's to discard, as the project is gone.
  public func deleteSymbolFiles(of project: ProjectID) throws -> [FolderNotDeleted] {
    var left: [FolderNotDeleted] = []
    try deleteFolder(
      ofAProject: url(of: BlobKey.folder(BlobKey.symbols, of: project)), left: &left)
    return left
  }

  /// Deletes a folder of a project's with what is in it, as `deleteFolder` does, but that an empty one that cannot be deleted
  /// is told by `left`, and the rest goes on, and that a link ends it (`FolderIsALink`), wherever it stands: vigil makes none,
  /// what it leads to may be another project's, and a disk that is not mounted there looks like an empty folder.
  private func deleteFolder(ofAProject folder: URL, left: inout [FolderNotDeleted]) throws {
    try checkIsNoLink(folder)
    guard try isFolder(folder) else { return try deleteFile(folder) }
    for name in try names(in: folder) {
      try deleteFolder(ofAProject: folder.appending(path: name), left: &left)
    }
    do throws(FolderNotDeleted) {
      try deleteIfEmpty(folder)
    } catch {
      // one that holds a folder that stays is not said to be empty
      if try names(in: folder).isEmpty { left.append(error) }
    }
  }

  /// Deletes a folder with what is in it, a file at a time, as others delete there and write there meanwhile (an upload
  /// discards its file, the worker deletes a body): `removeItem` of the folder throws where a file that it saw is gone. Here
  /// that counts as deleted, and a folder that something came to meanwhile stays with it. What is no folder is deleted as
  /// a file, a link to a folder too: what it leads to stays.
  private func deleteFolder(_ folder: URL) throws {
    guard try isFolder(folder) else { return try deleteFile(folder) }
    for name in try names(in: folder) {
      try deleteFolder(folder.appending(path: name))
    }
    try deleteIfEmpty(folder)
  }

  /// Deletes a folder that holds nothing, and leaves one that holds something. That `rmdir` and Foundation (`isFolder`,
  /// `deleteFile`) say by these codes that a place is gone or holds something is seen on Linux alone, where serve runs.
  private func deleteIfEmpty(_ folder: URL) throws(FolderNotDeleted) {
    guard unsafe rmdir(folder.path) != 0 else { return }
    let failure = errno
    guard [ENOENT, ENOTEMPTY, EEXIST].contains(failure) else {
      throw FolderNotDeleted(path: folder.path, errno: failure)
    }
  }

  private func checkIsNoLink(_ place: URL) throws {
    guard try type(of: place) == .typeSymbolicLink else { return }
    throw FolderIsALink(
      path: place.path,
      target: try FileManager.default.destinationOfSymbolicLink(atPath: place.path))
  }

  /// Whether a folder stands there, and not a link to one; false where nothing does.
  private func isFolder(_ place: URL) throws -> Bool { try type(of: place) == .typeDirectory }

  /// What stands there, a link by itself; nil where nothing does.
  private func type(of place: URL) throws -> FileAttributeType? {
    do {
      return try FileManager.default.attributesOfItem(atPath: place.path)[.type]
        as? FileAttributeType
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    }
  }

  private func deleteFile(_ file: URL) throws {
    do {
      try FileManager.default.removeItem(at: file)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      // as good as deleted here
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

  /// Deletes the symbol files that `isNamed` says no row names, answering how many, one that a `project delete` deleted
  /// first among them. A folder that nothing is left in stays, as it takes nothing. It ends at no file that it cannot
  /// delete: `left` is told of each, and `unread` of each folder whose names it could not read, with why, and what `isNamed`
  /// throws alone is thrown. Only `serve` at its start may call it, as an upload in flight has one.
  public func deleteSymbolFiles(
    unless isNamed: (BlobKey) throws -> Bool, left: (BlobKey, any Error) -> Void,
    unread: (BlobKey, any Error) -> Void
  ) throws -> Int {
    func keys(in folder: BlobKey) -> [BlobKey] {
      do {
        return try names(in: url(of: folder)).map {
          BlobKey(rawValue: "\(folder.rawValue)/\($0)")
        }
      } catch {
        unread(folder, error)
        return []
      }
    }
    var deleted = 0
    for project in keys(in: BlobKey(rawValue: BlobKey.symbols)) {
      for file in keys(in: project) where try !isNamed(file) {
        do {
          try delete(file)
          deleted += 1
        } catch {
          left(file, error)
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

  /// A body as an array.
  public func readBytes(_ key: BlobKey) throws -> [UInt8] {
    let size = try size(of: key)
    let file = try FileHandle(forReadingFrom: url(of: key))
    defer { try? file.close() }
    return try readToTheEnd(of: file, size: size)
  }

  public func exists(_ key: BlobKey) -> Bool {
    FileManager.default.fileExists(atPath: url(of: key).path)
  }

  /// Deletes a body; one that is gone already counts as deleted.
  public func delete(_ key: BlobKey) throws {
    try deleteFile(url(of: key))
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
              try Task.checkCancellation()
              try deleteFolder(projectFolder.appending(path: "\(year)/\(month)/\(date)"))
              deleted()
            }
            // a month or a year is tried once all of it is before `day`, whichever pass emptied it: a body may be on its way
            // into one that is not over, and would find no folder to be written in
            if daysSinceEpoch(year: m == 12 ? y + 1 : y, month: m % 12 + 1, day: 1) <= day {
              try deleteIfEmpty(projectFolder.appending(path: "\(year)/\(month)"))
            }
          }
          if daysSinceEpoch(year: y + 1, month: 1, day: 1) <= day {
            try deleteIfEmpty(projectFolder.appending(path: year))
          }
        }
      }
    }
  }

  /// The names in a folder, sorted; none where nothing stands there, or what is no folder.
  private func names(in folder: URL) throws -> [String] {
    do {
      return try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    } catch let error as CocoaError {
      let isNoFolder =
        error.code == .fileReadNoSuchFile || (error.underlying as? POSIXError)?.code == .ENOTDIR
      guard isNoFolder else { throw error }
      return []
    }
  }
}
