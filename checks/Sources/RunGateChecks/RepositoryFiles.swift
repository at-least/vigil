import Foundation
import GateChecks
import ProcessRunner

/// Every file of the checkout whose root is `repository`: those git has, then those not yet added and not ignored. A
/// file that git lists and that cannot be read is refused, as each check would read one less and pass: a file with no
/// right to it, a link to nowhere, one that a sparse checkout leaves out, and what is a folder here, a link to one or a
/// sub-repository. Left out is a file that git itself says is deleted, before that is committed, and that is gone: git
/// says it of each file in a folder that may not be entered too.
func repositoryFiles(in repository: String) throws -> [RepositoryFile] {
  /// The paths `git ls-files` prints with `arguments`, relative to the repository's root.
  func gitFiles(_ arguments: [String]) throws -> [String] {
    do {
      return try answer(["git", "ls-files", "-z"] + arguments, in: repository)
        .split(separator: "\0").map(String.init)
    } catch {
      throw Refused("\(error): run RunGateChecks from the repository's root")
    }
  }
  let deleted = Set(try gitFiles(["--deleted"]))
  var files: [RepositoryFile] = []
  for (arguments, isCommitted) in [
    (["--cached"], true), (["--others", "--exclude-standard"], false),
  ] {
    // a path ending in / is another checkout (a worktree under .claude/worktrees), whose files are not this one's
    for path in try gitFiles(arguments) where !path.hasSuffix("/") {
      let file = "\(repository)/\(path)"
      if deleted.contains(path), isGone(file) { continue }
      let contents: Data
      do {
        contents = try Data(contentsOf: URL(fileURLWithPath: file))
      } catch {
        throw Refused(
          "cannot read \(path), which git lists, so each check of the repository's files would read one file less: "
            + "\(error): give this process the right to read it and to enter its folder, correct the link that it is, or, "
            + "where a sparse checkout leaves it out, run `git sparse-checkout disable`. Where it is a folder that took a "
            + "committed file's place, run `git add -A \(path)`; where it is a sub-repository or a link to a folder, "
            + "whose files no check reads, take it out of the repository")
      }
      files.append(RepositoryFile(path: path, bytes: Array(contents), isCommitted: isCommitted))
    }
  }
  return files
}

/// Whether nothing is at `path`, a link to nowhere being something, or a file stands where the path has a folder.
private func isGone(_ path: String) -> Bool {
  var status = stat()
  return unsafe lstat(path, &status) != 0 && (errno == ENOENT || errno == ENOTDIR)
}
