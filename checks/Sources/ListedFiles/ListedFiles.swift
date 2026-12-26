public import ProcessRunner

/// A file of a checkout as git lists it.
public struct ListedFile: Equatable, Sendable {
  /// Relative to the checkout's root.
  public var path: String
  /// Git has it, in its index or in a commit; it is not added yet otherwise.
  public var isCommitted: Bool
}

/// The files of the checkout whose root is `repository` that `patterns` match, every one where there is no pattern: those git
/// has, then those not yet added and not ignored, as a git started with `environment` lists them. Each pattern is a pathspec of
/// git's, whose `*` stands for any part of a path, `/` too. A list that git gave with a warning is refused, as of an untracked
/// folder that may not be entered, whose files it leaves out. Left out is a file that git itself says is deleted, before
/// that is committed. git says it of each file of its own in a folder that may not be entered too, but warns of each as it
/// does: of a git that did not warn, those files would be left out here and no check would read them.
public func listedFiles(
  in repository: String, matching patterns: [String] = [], environment: ProgramEnvironment
) throws -> [ListedFile] {
  func gitFiles(_ arguments: [String]) throws -> [String] {
    try listed(
      by: ["git", "ls-files", "-z"] + arguments + (patterns.isEmpty ? [] : ["--"] + patterns),
      in: repository, environment: environment)
  }
  let deleted = Set(try gitFiles(["--deleted"]))
  var files: [ListedFile] = []
  for (arguments, isCommitted) in [
    (["--cached"], true), (["--others", "--exclude-standard"], false),
  ] {
    // a path ending in / is another checkout (a worktree under .claude/worktrees), whose files are not this one's
    for path in try gitFiles(arguments) where !path.hasSuffix("/") && !deleted.contains(path) {
      files.append(ListedFile(path: path, isCommitted: isCommitted))
    }
  }
  return files
}

/// The paths that `words`, a `git ls-files -z`, prints, relative to the root of `repository`, refused where git warned.
private func listed(by words: [String], in repository: String, environment: ProgramEnvironment)
  throws -> [String]
{
  let end: End
  let output: String
  let errors: String
  do {
    (end, output, errors) = try attempt(words, in: repository, environment: environment)
  } catch {
    throw Refused(
      "\(error). Where git ended with exit status 0 and its output is no UTF-8, change nothing in this check: a file's name "
        + "holds such a byte. `git -c core.quotePath=true ls-files --cached --others --exclude-standard | grep '^\"'` lists "
        + "the names that git quotes, that one among them: rename the file, or, where it is none of the repository's, delete "
        + "it or have git ignore it. Where git has the file, or had it and it is deleted already, run `git add -A` after "
        + "that: git lists the old name until then")
  }
  let command = words.joined(separator: " ")
  guard end == .exited(0) else {
    throw Refused(
      "\(errors)\nMend what git says; where that is that this is no git repository, run this program from "
        + "the repository's root. \(command) ended with \(end)")
  }
  guard errors.isEmpty else {
    throw Refused(
      "\(command) warned as it listed the repository's files, so it may have left out some, which no check would read: "
        + "give this process the right to enter a folder that git could not open, or delete that folder where it is none "
        + "of the repository's, and mend whatever else git says: \(errors)")
  }
  return output.split(separator: "\0").map(String.init)
}
