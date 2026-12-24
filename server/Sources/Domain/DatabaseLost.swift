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

  /// Why a copy of what vigil has open may lack rows. Nil where nothing failed and the database's file itself was taken from the
  /// path: one that is still there, as where its log alone was lost, somebody may have written over, and nothing tells it. Nor is
  /// it nil where another file has the path and the log or its index went too: a program that opens that file reads it with
  /// vigil's log, and by an older SQLite, as Debian 13's 3.46.1, copies the log into that file as it closes and deletes both.
  /// The index is one memory for both programs, so vigil then takes the log's rows for ones that its own file has.
  public var doubt: String? {
    let ofTheFile = files.first { !$0.name.hasSuffix("-wal") && !$0.name.hasSuffix("-shm") }?.loss
    guard let ofTheFile, ofTheFile != .emptied else {
      return "the database's file is still at its path and may have been written over or cut"
    }
    if ofTheFile == .replaced, files.count > 1 {
      return
        "another file is at the database's path and its log was lost too, so a program that opened that file may have taken the "
        + "log's rows"
    }
    return error == nil ? nil : "a read or a write failed as on a file that was written over or cut"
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
  public static let whatToDo =
    "vigil takes no report until it is started anew. It may be the last to have what it stored, and saves that in a copy "
    + "beside the database by itself: do not stop it or restart its machine, move and open none of its files, and put "
    + "nothing at the path. RUNBOOK.md's \"A log without its database\" says what is done once the journal has "
    + "`database: copied` or `database: not copied`"

  /// What each call is told of it, whether it was refused for it or read what is there: one line.
  public var told: String { "\(words): \(Self.whatToDo)" }
}
