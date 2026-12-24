/// What a running vigil found of its database: a file of it that the path leads to no longer, or pages that are no database's.
/// From then on it writes nothing to it, as what it writes is in no file that the next start opens.
public struct DatabaseLost: Error, Equatable, Sendable, CustomStringConvertible {
  public enum Found: Equatable, Sendable {
    case files([LostFile])
    /// A read or a write failed as one does on a file that was written over or cut: `error` is SQLite's.
    case noDatabasesPages(error: String)
  }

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

  public var found: Found

  public init(_ found: Found) {
    self.found = found
  }

  /// Whether what was stored is whole in what vigil has open, as where its files were only taken from the path; an emptied one
  /// fails the copy.
  public var isOfFiles: Bool {
    switch found {
    case .files: true
    case .noDatabasesPages: false
    }
  }

  /// With SQLite's error, for whoever may read it.
  public var description: String {
    switch found {
    case .files: words
    case .noDatabasesPages(let error): "\(words): \(error)"
    }
  }

  public var words: String {
    switch found {
    case .files(let files):
      "while vigil had its database open, "
        + files.map { file in
          switch file.loss {
          case .missing: "\(file.name) was deleted or moved"
          case .replaced: "\(file.name) was replaced by another file"
          case .emptied: "\(file.name) was emptied"
          }
        }.joined(separator: ", ")
    case .noDatabasesPages:
      "vigil's database failed as one does whose file was written over or cut while vigil has it open"
    }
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
