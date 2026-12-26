import Dispatch
import Domain
import Foundation
import Journal
import Service
import Synchronization

/// The signal by which a running serve is asked for another copy of its lost database.
private let copySignal = SIGUSR1

/// What `systemctl kill` is given for `copySignal`.
private let askingForACopy = "systemctl kill --signal=SIGUSR1 vigil"

/// Calls `asked` at each `copySignal`. Without it the signal would end vigil.
func callAtEachCopySignal(_ asked: @escaping @Sendable () -> Void) {
  #if canImport(Darwin)
    // there a source hears a signal beside what the signal does by itself
    signal(copySignal, SIG_IGN)
  #endif
  let source = DispatchSource.makeSignalSource(signal: copySignal)
  // the handler holds the source, which hears nothing once nobody does
  source.setEventHandler { withExtendedLifetime(source) { asked() } }
  source.resume()
}

/// Who asks for a copy of the lost database. The newest ask that waits stands for all before it, a person's as vigil's own.
enum AskerOfACopy: Sendable {
  /// vigil itself, as the loss is found, and once more where a read or a write fails of the lost file after that.
  case theLoss
  /// Somebody, by `copySignal`.
  case aPerson
}

/// Whether vigil is ending, by which a line says what a person does once it has. An atomic, as the handler of the stop's signal
/// sets it, which waits for no owner.
final class Ending: Sendable {
  private let isBegun = Atomic(false)

  var isUnderWay: Bool { isBegun.load(ordering: .sequentiallyConsistent) }

  func begin() { isBegun.store(true, ordering: .sequentiallyConsistent) }
}

/// Makes a copy of the lost database at each of `asks`, one after the other, until they end. One that fails is not tried again
/// by itself, as on a full disk. By itself vigil makes none while it runs where a read or a write failed as on a file that was
/// written over or cut, and says so, also after a copy of which no doubt was said: a copy costs rows that its memory alone may
/// have, and whether the reads that give them come first a person decides. Once the asks have ended vigil ends too, and its
/// memory with it, so the copy that was left out is made then. It is never cancelled in the middle of one, so a stop waits for
/// the copy under way, and for one that was left out: systemd is asked for that time from the ask on.
func saveTheLostDatabase(
  _ service: Service, asks: AsyncStream<AskerOfACopy>, ending: Ending, notifier: SystemdNotifier?
) async {
  var isSaid = false
  var isLeftOut = false
  // the latest time that a copy has its name of
  var newest: Timestamp?
  // while a copy is under way or left out
  var asking: Task<Void, Never>?
  for await asker in asks {
    guard let lost = service.databaseLost else {
      journal(
        DatabaseNotCopiedLine(
          error:
            "no file of the database was found lost, as vigil looks at each write and at /health",
          fix:
            "where one is lost, ask /health; a whole database is copied by RUNBOOK.md's \"Backup\"",
          durationMs: 0))
      continue
    }
    if !isSaid {
      journal(DatabaseLostLine(lost))
      isSaid = true
    }
    asking = asking ?? askingSystemdToWait(notifier)
    if asker == .theLoss, let failure = lost.error {
      isLeftOut = true
      journal(
        DatabaseNotCopiedLine(
          error:
            "a read or a write failed as on a file that was written over or cut (\(failure)), and the connection that writes "
            + "a copy lets go of the rows in its memory first, which may be the last: vigil makes none by itself while it "
            + "runs, and one that it made before may lack rows and does not go back",
          fix: "vigil's memory alone may have rows: \(whatIsDone(by: ending))", durationMs: 0))
    } else {
      let begun = now()
      isLeftOut = await makeACopy(
        service, of: begun, evenAfterAFailedRead: asker == .aPerson, ending: ending)
      newest = max(begun, newest ?? begun)
    }
    if !isLeftOut {
      asking?.cancel()
      asking = nil
    }
  }
  if isLeftOut {
    // nobody can ask again after it, so its name is of a later second than each that this vigil has given a copy
    let begun = newest.map { max(now(), $0.adding(1_000_000)) } ?? now()
    _ = await makeACopy(service, of: begun, evenAfterAFailedRead: true, ending: ending)
  }
  asking?.cancel()
}

/// Makes one whose name is of the second of `time`. Answers whether it was left out, as a read or a write had failed before it was
/// begun. That has asked once more, or the asks have ended, so what becomes of it is said by the line that comes next.
private func makeACopy(
  _ service: Service, of time: Timestamp, evenAfterAFailedRead: Bool, ending: Ending
) async -> Bool {
  let path = service.copyPath(at: time)
  journal(DatabaseCopying(file: path))
  let clock = ContinuousClock()
  let began = clock.now
  do throws(DatabaseNotCopied) {
    let notFlushed = try await service.copyDatabase(
      to: path, evenAfterAFailedRead: evenAfterAFailedRead)
    let doubt = await service.doubtOfTheCopy().map {
      "\($0), so this copy may lack rows or hold older ones, and it does not go back: \(whatIsDone(by: ending))"
    }
    journal(
      DatabaseCopied(
        file: path, doubt: doubt, notFlushed: notFlushed,
        durationMs: milliseconds(clock.now - began)))
  } catch {
    guard error.cause != .aReadFailed else { return true }
    journal(
      DatabaseNotCopiedLine(
        error: error.reason,
        fix: ending.isUnderWay
          ? "no other copy is made: \(whatIsDone(by: ending))" : fix(of: error.cause),
        durationMs: milliseconds(clock.now - began)))
  }
  return false
}

/// What a person does once no copy was made, and vigil runs on.
private func fix(of cause: DatabaseNotCopied.Cause) -> String {
  switch cause {
  case .pagesAreGone, .aReadFailed:
    "pages of the database are gone, and vigil alone may still have the rows of them: \(askingTheMaintainer)"
  case .nameIsTaken:
    "do not stop vigil, and leave that file as it is, as it may be the copy begun in the same second. `\(askingForACopy)` "
      + "given again has vigil make another, by the name of a later second. \(noCopyOfAFileWrittenOver)"
  case .other:
    "do not stop vigil, which alone has the rows: mend what the error names, as by making room on the disk; a folder "
      + "that was moved is moved back, as one made anew is read-only to this vigil. Then `\(askingForACopy)` has it "
      + "make another copy. \(noCopyOfAFileWrittenOver)"
  }
}

/// Where a person asks for no copy though the last one failed: vigil itself sees such a file only once a read fails.
private let noCopyOfAFileWrittenOver =
  "Where something was written over the database or its log, do not ask for one, which can cost the rows that vigil's "
  + "memory alone has, but ask vigil's maintainer"

/// What is done where vigil has no copy that is surely whole.
private let askingTheMaintainer = "do not stop vigil, and \(asThePageSays)"

private let asThePageSays =
  "ask its maintainer, as RUNBOOK.md's \"A log without its database\" says"

/// The same, by whether vigil runs on or has ended by the time that somebody reads it.
private func whatIsDone(by ending: Ending) -> String {
  ending.isUnderWay
    ? "vigil has ended, so leave every file as it is, and \(asThePageSays)" : askingTheMaintainer
}

/// What is said of a copy that a vigil saved of a lost database, and that lies beside the path still.
let whetherACopyGoesBack =
  "RUNBOOK.md's \"A log without its database\" says whether it goes back, and until then it is neither moved nor deleted"

/// How long systemd waits from each word of a copy that is under way or left out before it ends vigil: many times the second
/// between two.
private let copyIsWaitedFor: Duration = .seconds(60)

/// Tells systemd each second, until it is cancelled, that vigil goes on, for the watchdog and for a stop's `TimeoutStopSec` alike:
/// its kill would end the last that has the lost file. Before a stop the second of the two moves no limit, as the unit sets none
/// to the time that vigil runs, so nothing need tell this of the signal.
private func askingSystemdToWait(_ notifier: SystemdNotifier?) -> Task<Void, Never> {
  Task {
    while !Task.isCancelled {
      notify(
        "EXTEND_TIMEOUT_USEC=\(milliseconds(copyIsWaitedFor) * 1_000)\nWATCHDOG=1", by: notifier)
      // cancelled once no copy is waited for
      try? await Task.sleep(for: .seconds(1))
    }
  }
}

/// A file of the database was found lost: the one line that says so, however many calls are refused for it.
struct DatabaseLostLine: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "database: lost"
  var found: String
  /// SQLite's, where a read or a write found it.
  var error: String?
  var fix: String

  init(_ lost: DatabaseLost) {
    found = lost.words
    error = lost.error
    fix = lost.whatToDo
  }
}

struct DatabaseCopying: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "database: copying"
  var file: String
}

/// A warning, as it calls for a person.
struct DatabaseCopied: JournalEvent {
  var level: JournalLevel { .warning }
  var msg = "database: copied"
  var file: String
  var doubt: String?
  var notFlushed: String?
  var durationMs: Int64

  enum CodingKeys: String, CodingKey {
    case msg, file, doubt
    case notFlushed = "not_flushed"
    case durationMs = "duration_ms"
  }
}

/// A start on a database beside which a copy lies that a vigil saved of a lost one.
struct CopyNotRestored: JournalEvent {
  var level: JournalLevel { .warning }
  var msg = "database: copy not restored"
  var file: String
  var fix =
    "a vigil that lost its database saved this file: \(whetherACopyGoesBack). Its rows may name symbol files that the "
    + "database at the path does not, so this start looked for none to delete"
}

struct DatabaseNotCopiedLine: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "database: not copied"
  var error: String
  var fix: String
  var durationMs: Int64

  enum CodingKeys: String, CodingKey {
    case msg, error, fix
    case durationMs = "duration_ms"
  }
}
