import Blobs
import Dispatch
import Domain
import Foundation
import Journal
import Synchronization

/// The file beside a database by which vigil remembers that it lost it: systemd's word of that is gone once the machine starts again,
/// and the next open may find nothing amiss. While it is there no command opens or makes a database there. A person alone takes it
/// away, by RUNBOOK.md's "A log without its database".
struct LostDatabaseMark: Sendable {
  /// The database's own file, which a link at DATABASE_PATH leads to, there or not. It is reckoned before the open, as the link may be
  /// gone at the loss.
  let database: String
  var path: String { database + "-lost" }

  init(ofTheDatabaseAt path: String) {
    var file = path
    // as many links as Linux follows: a circle of them leads to no database, which is refused for that, as is a path on which a link
    // cannot be read
    for _ in 0..<40 {
      guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: file) else {
        break
      }
      let folder = file.prefix(through: file.lastIndex(of: "/") ?? file.startIndex)
      file = target.hasPrefix("/") || !file.contains("/") ? target : folder + target
    }
    database = file
  }

  /// What is said of the mark where one is there, of whatever kind; nil where none is, or where the folder cannot be looked at, for
  /// which a command is refused anyway.
  func said() -> String? {
    var found = stat()
    guard unsafe lstat(path, &found) == 0 else { return nil }
    guard found.st_mode & S_IFMT == S_IFREG else { return "It is no file, so not vigil's own" }
    // who may write the folder may have put something else there since
    let file = unsafe open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { return "What it says cannot be read (\(errorWords(errno)))" }
    defer { close(file) }
    var bytes = [UInt8](repeating: 0, count: 4_096)
    let count = unsafe read(file, &bytes, bytes.count)
    guard count >= 0 else { return "What it says cannot be read (\(errorWords(errno)))" }
    let text = String(decoding: bytes.prefix(count), as: UTF8.self)
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return text.isEmpty ? "It is empty" : "It says: \(withoutActingCharacters(text))"
  }

  /// Writes the mark, but never over one that is there, as the first loss is the one to know; nil where one then stands, flushed. It
  /// waits for the disk as long as that takes.
  func remember(_ found: String) -> LossNotRemembered? {
    let text = """
      vigil lost its database, \(database).
      Found at \(Date().ISO8601Format()): \(found)
      Read "A log without its database" in RUNBOOK.md. While this file is there, nothing of vigil's opens or makes a database here.

      """
    let file = unsafe open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o640)
    guard file >= 0 else {
      return errno == EEXIST ? nil : LossNotRemembered(notMadeAt: path, errorWords(errno))
    }
    defer { close(file) }
    var rest = Array(text.utf8)[...]
    while !rest.isEmpty {
      let written = rest.withUnsafeBytes { unsafe write(file, $0.baseAddress, $0.count) }
      guard written > 0 else { return LossNotRemembered(notWholeAt: path, errorWords(errno)) }
      rest = rest.dropFirst(written)
    }
    guard fsync(file) == 0 else {
      return LossNotRemembered(notWholeAt: path, errorWords(errno))
    }
    // the file's name is the folder's to keep
    let folder = unsafe open(
      URL(filePath: path).deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard folder >= 0 else { return LossNotRemembered(notWholeAt: path, errorWords(errno)) }
    defer { close(folder) }
    return fsync(folder) == 0 ? nil : LossNotRemembered(notWholeAt: path, errorWords(errno))
  }

  /// `body` of a command, and the mark where it ends with a loss that it saw. A mark that could not be written is said beside the loss.
  func rememberingALoss<T>(_ body: () async throws -> T) async throws -> T {
    do {
      return try await body()
    } catch var ended as Mistake {
      guard let found = ended.lost else { throw ended }
      if let failure = waitingAtMost(answersAfterALoss, for: { remember(found) }) {
        ended.words += ". \(failure.words)"
      }
      throw ended
    }
  }

  /// What `remember` answers, or that it had not ended by then: a disk that hangs does not hold up the end of a command.
  func waitingAtMost(
    _ limit: DispatchTimeInterval, for remember: @escaping @Sendable () -> LossNotRemembered?
  ) -> LossNotRemembered? {
    let answer = Answer(LossNotRemembered(notYetAt: path))
    DispatchQueue(label: "vigil.lost-database-mark").async {
      let ended = remember()
      answer.failure.withLock { $0 = ended }
      answer.isGiven.signal()
    }
    _ = answer.isGiven.wait(timeout: .now() + limit)
    return answer.failure.withLock { $0 }
  }
}

/// What the thread that writes the mark gives the one that waits for it, and may go on without it: no task can be waited for here, as
/// a disk that hangs would hold that too.
private final class Answer: Sendable {
  let isGiven = DispatchSemaphore(value: 0)
  let failure: Mutex<LossNotRemembered?>

  init(_ first: LossNotRemembered) { failure = Mutex(first) }
}

/// A loss that is told of now, and would not be after a reboot.
struct LossNotRemembered: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "database: loss not remembered"
  /// The path of the mark.
  var mark: String
  var error: String
  var fix: String

  var words: String { "\(mark), by which vigil remembers the loss, \(error): \(fix)" }

  init(notMadeAt mark: String, _ error: String) {
    self.mark = mark
    self.error = "could not be made (\(error))"
    fix = Self.whatFollows
  }

  init(notYetAt mark: String) {
    self.mark = mark
    error = "was not written in time"
    fix = "where it is not written yet, \(Self.whatFollows)"
  }

  init(notWholeAt mark: String, _ error: String) {
    self.mark = mark
    self.error = "was made, but not written and flushed to its end (\(error))"
    fix =
      "it keeps vigil from the database while it is there, but a loss of power may take it, and the next start would then open what "
      + "is there as if nothing was lost"
  }

  private static let whatFollows =
    "nothing keeps the next start, a reboot's too, from opening what is there as if nothing was lost, so RUNBOOK.md's \"A log without its "
    + "database\" is read before the machine or vigil starts again"
}
