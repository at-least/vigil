/// What a program found of the database it has open: files that the path leads to no longer, pages that are no database's, or both.
/// From then on it writes nothing to it, as what it writes is in no file that the next start opens, and ends.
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

  /// What vigil does, and what whoever runs it does.
  public var whatToDo: String {
    "vigil ends, stores nothing more and leaves every file as it is. RUNBOOK.md's \"A log without its database\" says what is "
      + "done before anything starts vigil or opens the database again"
  }

  /// What each call is told of it that is refused for it: one line.
  public var told: String { "\(words): \(whatToDo)" }
}
