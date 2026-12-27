/// What a running vigil found of its database: files that the path leads to no longer, pages that are no database's, or both.
/// From then on it writes nothing to it, as what it writes is in no file that the next start opens.
public struct DatabaseLost: Error, Equatable, Sendable, CustomStringConvertible {
  public struct LostFile: Equatable, Sendable {
    public enum Loss: Equatable, Sendable {
      case missing, replaced, emptied
    }

    /// Without its folder, as whoever may not know the server's paths is told it too.
    public var name: String
    public var loss: Loss

    public init(name: String, loss: Loss) {
      self.name = name
      self.loss = loss
    }
  }

  public var files: [LostFile]
  /// SQLite's, of a read or a write that failed as one does on a file that was written over or cut.
  public var error: String?

  public init(files: [LostFile], error: String?) {
    self.files = files
    self.error = error
  }

  /// Why a copy of what vigil has open may lack rows, by the rule of OneSQLite's README (`aCopyCanLackRows(after:)`) and by a read or
  /// a write that failed. Nil in one state alone: the database's file is gone from its path with no other in its place, and what is
  /// beside it tells of no program that opened it there before it went. One that is still there somebody may have written over, and nothing tells
  /// it. Another in its place is read by the program that opens it with vigil's log, whose rows a checkpoint moves into that file:
  /// the log's index is one memory for both programs, so vigil takes these rows for ones that its own file has. Whether that
  /// program deletes the log as it closes hangs on the program, and says nothing of the rows. A log or a `-shm` that is another than
  /// vigil's was made by a program that opened the path while a file was there. So was it, maybe, where the `-shm` went and the log did
  /// not: by an index of its own that program writes over rows in the log.
  ///
  /// So nil says what the files show as they are looked at, and not that the copy has every row. Three things they do not show, and
  /// RUNBOOK.md asks whoever runs the box for them: another file that came to the path and went again; a log or a `-shm` that went while the
  /// database's file still stood, where a program changed that file before it went too, as all are missing then; and a program that opened the
  /// moved file where it is now.
  public var doubt: String? {
    let log = files.first { $0.name.hasSuffix("-wal") }?.loss
    let index = files.first { $0.name.hasSuffix("-shm") }?.loss
    return
      switch files.first(where: { !$0.name.hasSuffix("-wal") && !$0.name.hasSuffix("-shm") })?.loss
    {
    case nil, .emptied:
      "the database's file is still at its path and may have been written over or cut"
    case .replaced:
      "another file is at the database's path, and a program that opened it may have taken rows of the log"
    case .missing where log == .replaced || index == .replaced:
      "another log or -shm file is beside the database's path, and the program that made it may have written over rows of the log"
    case .missing where index != nil && log == nil:
      "the database's -shm file went and its log did not, and a program that opened the database then may have written over rows of "
        + "the log"
    case .missing:
      error.map { _ in "a read or a write failed as on a file that was written over or cut" }
    }
  }

  /// With SQLite's error, for whoever may read it.
  public var description: String { error.map { "\(words): \($0)" } ?? words }

  public var words: String {
    let ofFiles = files.map { file in
      switch file.loss {
      case .missing: "\(file.name) was deleted or moved"
      case .replaced: "\(file.name) was replaced by another file"
      case .emptied: "\(file.name) was emptied"
      }
    }.joined(separator: ", ")
    let ofAnError =
      "vigil's database failed as one does whose file was written over or cut while vigil has it open"
    if files.isEmpty { return ofAnError }
    return "while vigil had its database open, \(ofFiles)"
      + (error == nil ? "" : ", and \(ofAnError)")
  }

  /// What vigil does by itself, and what whoever reads of it does.
  public var whatToDo: String {
    let ofTheCopy =
      error == nil
      ? "and saves that in a copy beside the database by itself"
      : "some of it in its memory alone, and makes no copy by itself, as that lets go of these rows"
    return
      "vigil takes no report until it is started anew. It may be the last to have what it stored, \(ofTheCopy): do not "
      + "stop it or restart its machine, move and open none of its files, and put nothing at the path. RUNBOOK.md's \"A log "
      + "without its database\" says what is done once the journal has `database: copied` or `database: not copied`"
  }

  /// What each call is told of it, whether it was refused for it or read what is there: one line.
  public var told: String { "\(words): \(whatToDo)" }
}
