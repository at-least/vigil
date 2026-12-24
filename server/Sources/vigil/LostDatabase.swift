import Dispatch
import Domain
import Foundation
import Journal
import Service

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

/// Makes a copy of the lost database at each of `asks`, one after the other, until they end: the first comes as the loss is
/// found, and each later one is the operator's. One that fails is not tried again by itself, as on a full disk. It is
/// never cancelled in the middle of one, so a stop waits for the copy under way.
func saveTheLostDatabase(_ service: Service, asks: AsyncStream<Void>, notifier: SystemdNotifier?)
  async
{
  var isSaid = false
  for await _ in asks {
    guard let lost = service.databaseLost else {
      journal(
        DatabaseNotCopiedLine(
          error:
            "no file of the database was found lost, as vigil looks before each write and at /health",
          fix:
            "where one is lost, ask /health; a whole database is copied by RUNBOOK.md's \"Backup\"",
          durationMs: 0))
      continue
    }
    if !isSaid {
      journal(DatabaseLostLine(lost))
      isSaid = true
    }
    let path = service.copyPath(at: now())
    journal(DatabaseCopying(file: path))
    let clock = ContinuousClock()
    let began = clock.now
    do throws(DatabaseNotCopied) {
      let copy = try await feeding(notifier) { () async throws(DatabaseNotCopied) in
        try await service.copyDatabase(to: path)
      }
      journal(
        DatabaseCopied(
          file: copy.path, reports: copy.reports, notCounted: copy.notCounted,
          doubt: lost.isOfFiles ? nil : aCopyOfUnknownPages, notFlushed: copy.notFlushed,
          durationMs: milliseconds(clock.now - began)))
    } catch {
      journal(
        DatabaseNotCopiedLine(
          error: error.reason,
          fix: error.lacksPages
            ? "pages of the database are gone, and vigil reads no rows out of what is left: RUNBOOK.md's \"A log without its "
              + "database\" says which goes back, vigil.db as it lies after the stop or an earlier backup"
            : "do not stop vigil, which alone has the rows: mend what the error names, as by making room on the disk; a folder "
              + "that was moved is moved back, as one made anew is read-only to this vigil. Then `\(askingForACopy)` has it "
              + "make another copy",
          durationMs: milliseconds(clock.now - began)))
    }
  }
}

/// What a copy may be that was made of a file which was written over or cut: SQLite copies what it finds there, and fails only
/// where that is no database's.
private let aCopyOfUnknownPages =
  "the database was written over or cut, so this copy may lack rows or hold older ones: RUNBOOK.md's \"A log "
  + "without its database\" says which goes back, this copy, vigil.db as it lies after the stop or the last backup"

/// How long systemd waits from each word of a copy under way before it ends vigil: many times the second between two.
private let copyIsWaitedFor: Duration = .seconds(60)

/// Runs `work`, telling systemd each second that vigil goes on, for the watchdog and for a stop's `TimeoutStopSec` alike: its
/// kill would end the last that has the lost file.
private func feeding<T>(
  _ notifier: SystemdNotifier?, while work: () async throws(DatabaseNotCopied) -> T
) async throws(DatabaseNotCopied) -> T {
  let feeder = Task {
    while !Task.isCancelled {
      notify(
        "EXTEND_TIMEOUT_USEC=\(milliseconds(copyIsWaitedFor) * 1_000)\nWATCHDOG=1", by: notifier)
      // cancelled once the work has returned
      try? await Task.sleep(for: .seconds(1))
    }
  }
  defer { feeder.cancel() }
  return try await work()
}

/// A file of the database was found lost: the one line that says so, however many calls are refused for it.
struct DatabaseLostLine: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "database: lost"
  var found: String
  /// SQLite's, where a read or a write found it.
  var error: String?
  var fix = DatabaseLost.whatToDo

  init(_ lost: DatabaseLost) {
    found = lost.words
    if case .noDatabasesPages(let error) = lost.found { self.error = error }
  }
}

struct DatabaseCopying: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "database: copying"
  var file: String
}

/// A warning, as whoever reads it has to bring the copy away and put it back.
struct DatabaseCopied: JournalEvent {
  var level: JournalLevel { .warning }
  var msg = "database: copied"
  var file: String
  var reports: Int?
  var notCounted: String?
  var doubt: String?
  var notFlushed: String?
  var durationMs: Int64

  enum CodingKeys: String, CodingKey {
    case msg, file, reports, doubt
    case notCounted = "not_counted"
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
    "a vigil saved this copy of a database that it lost, and no Restore followed: it goes back by RUNBOOK.md's \"A log without "
    + "its database\""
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
