import Dispatch
import Domain
import Foundation
import Journal
import Service
import Store

/// How long serve runs on once a loss of its database was found: for the calls under way to have their 503, by which an SDK keeps
/// its batch. What takes longer is cut: a body that is still sent, a report that is being read, the sweep.
let answersAfterALoss = DispatchTimeInterval.seconds(1)

/// How long serve waits for the mark of a lost database before its journal says that the loss is not remembered: short of the end by
/// what that line needs.
let marksALossWithin = DispatchTimeInterval.milliseconds(700)

/// Ends serve for a lost database, with one line, the mark that `remember` writes and `noDatabaseExitStatus`, after which systemd
/// starts no other. Nothing that is under way holds that up: the end is timed on a queue of its own, as reading reports may take every
/// thread of the tasks' pool, and before the line and the mark are written, as a journal that takes no more or a disk that hangs would
/// hold that up. Nor does one of these two wait for the other.
func endServe(
  for lost: DatabaseLost, by mark: LostDatabaseMark,
  remember: @escaping @Sendable () -> LossNotRemembered?
) {
  DispatchQueue(label: "vigil.lost-database").asyncAfter(deadline: .now() + answersAfterALoss) {
    // not `exit`, which runs the C++ libraries' ends while the other threads go on: a crash there would end with a status after
    // which systemd starts vigil again
    _exit(noDatabaseExitStatus)
  }
  DispatchQueue(label: "vigil.lost-database-mark").async {
    if let failure = mark.waitingAtMost(marksALossWithin, for: remember) { journal(failure) }
  }
  journal(DatabaseLostLine(lost))
}

/// Waits for `endServe` to end the process. `service` is held until then: a database that is let go closes itself, and could write
/// its log into a file that is back at the path.
func waitForTheEnd(holding service: Service) async -> Never {
  while true {
    // nothing cancels the task that serve runs in
    try? await Task.sleep(for: .seconds(1))
    withExtendedLifetime(service) {}
  }
}

/// A loss of the database: the one line that says so, however many calls are refused for it.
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

/// What a command says that met a loss of the database.
func words(_ lost: DatabaseLost) -> Mistake {
  Mistake(
    words: "\(lost): \(lost.whatToDo)", exitStatus: noDatabaseExitStatus, lost: "\(lost)")
}

/// What a command ends with whose database could not be closed, for `close`, after `first` where that had ended it before.
func words(notClosed close: any Error, after first: (any Error)? = nil) -> Mistake {
  let ofTheClose = (close as? DatabaseLost).map(words) ?? Mistake(words: "\(close)")
  guard let first else { return ofTheClose }
  let ofTheFirst =
    first as? Mistake ?? (first as? DatabaseLost).map(words) ?? Mistake(words: "\(first)")
  // the loss that was seen and ended the command, which the close is refused for too
  if ofTheFirst.lost != nil, ofTheClose.lost != nil { return ofTheFirst }
  let isWithoutADatabase = [ofTheFirst, ofTheClose].contains {
    $0.exitStatus == noDatabaseExitStatus
  }
  return Mistake(
    words: "\(ofTheFirst.words). Nor was the database closed after it: \(ofTheClose.words)",
    exitStatus: isWithoutADatabase ? noDatabaseExitStatus : ofTheClose.exitStatus,
    lost: ofTheFirst.lost ?? ofTheClose.lost)
}
