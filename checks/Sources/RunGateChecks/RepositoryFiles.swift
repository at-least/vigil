import Foundation
import GateChecks
import ProcessRunner

/// Every file of the checkout whose root is `repository`: those git has, then those not yet added and not ignored, as a
/// git started with `environment` lists them. A file that git lists and that cannot be read is refused, as each check
/// would read one less and pass: a file with no right to it, a link to nowhere, one that a sparse checkout leaves out, and
/// what is a folder here, a link to one or a sub-repository. So is a list that git gave with a warning, as of an untracked
/// folder that may not be entered, whose files it leaves out. Left out is a file that git itself says is deleted, before
/// that is committed. git says it of each file of its own in a folder that may not be entered too, but warns of each as it
/// does: of a git that did not warn, those files would be left out here and no check would read them.
func repositoryFiles(in repository: String, environment: ProgramEnvironment) throws
  -> [RepositoryFile]
{
  func gitFiles(_ arguments: [String]) throws -> [String] {
    try listed(by: ["git", "ls-files", "-z"] + arguments, in: repository, environment: environment)
  }
  let deleted = Set(try gitFiles(["--deleted"]))
  var files: [RepositoryFile] = []
  for (arguments, isCommitted) in [
    (["--cached"], true), (["--others", "--exclude-standard"], false),
  ] {
    // a path ending in / is another checkout (a worktree under .claude/worktrees), whose files are not this one's
    for path in try gitFiles(arguments) where !path.hasSuffix("/") {
      let file = "\(repository)/\(path)"
      if deleted.contains(path) { continue }
      let contents: Data
      do {
        contents = try Data(contentsOf: URL(fileURLWithPath: file))
      } catch {
        throw Refused(
          "cannot read \(path), which git lists, so each check of the repository's files would read one file less: "
            + "\(mend(ofAFileThatIsNotTheRepositorys: "delete it or have git ignore it, as an editor's lock")), or, where a "
            + "sparse checkout leaves it out, run `git sparse-checkout disable`. Where it is a folder that took a committed "
            + "file's place, run `git add -A \(path)`; where it is a sub-repository or a link to a folder, whose files no "
            + "check reads, take it out of the repository. The system says: \(error)")
      }
      files.append(RepositoryFile(path: path, bytes: Array(contents), isCommitted: isCommitted))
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
      "\(errors)\nMend what git says; where that is that this is no git repository, run RunGateChecks from the "
        + "repository's root. \(command) ended with \(end)")
  }
  guard errors.isEmpty else {
    throw Refused(
      "\(command) warned as it listed the repository's files, so it may have left out some, which no check would read: "
        + "give this process the right to enter a folder that git could not open, or delete that folder where it is none "
        + "of the repository's, and mend whatever else git says: \(errors)")
  }
  return output.split(separator: "\0").map(String.init)
}

/// What to do with a file that cannot be read, whichever list names it.
private func mend(ofAFileThatIsNotTheRepositorys mend: String) -> String {
  "where it is none of the repository's, \(mend); where it was deleted as this ran, run it again; where it is the "
    + "repository's, give this process the right to read it and to enter its folder, or correct the link that it is"
}

/// The Swift files of `target`, whose sources are in `folder`, as the manifest at `manifestPath` says. A folder that is
/// not there or cannot be read, one in it too, and a file that cannot be read are refused, as the checks would read less
/// of the target, or none of it, and pass. A name that begins with a dot, a file's or a folder's, is passed over, as SwiftPM
/// builds none (`computeContents` in its Sources/PackageLoading/TargetSourcesBuilder.swift): an editor's lock is one.
func sourceFiles(ofTarget target: String, isTest: Bool, in folder: String, manifestPath: String)
  throws -> [SourceFile]
{
  let names: [String]
  do {
    // throws where the folder, or one in it, cannot be read, as an enumerator by path does not
    names = try FileManager.default.subpathsOfDirectory(atPath: folder)
  } catch {
    throw Refused(
      "cannot read the folder \(folder) of the target \(target), so no check would read its sources: give this process "
        + "the right to read it and each folder in it, or, where the target's sources are elsewhere, correct the target's "
        + "`path` in \(manifestPath). The system says: \(error)")
  }
  return try names.filter { name in
    name.hasSuffix(".swift") && !name.split(separator: "/").contains { $0.hasPrefix(".") }
  }.map { name in
    let path = "\(folder)/\(name)"
    do {
      return SourceFile(
        path: path, target: target, isTest: isTest,
        text: try String(contentsOfFile: path, encoding: .utf8))
    } catch {
      throw Refused(
        "cannot read \(path), so no check would read it: \(mend(ofAFileThatIsNotTheRepositorys: "delete it")); where it is "
          + "no UTF-8, write it anew as that. The system says: \(error)")
    }
  }
}

/// The line a run that read all it checks ends with, which one-gate.json asks for: how much was read, and what was found.
func lastLine(filesRead: Int, targets: Int, findings: Int) -> String {
  "RunGateChecks: read \(filesRead) files of the repository and \(targets) targets, findings: \(findings)"
}
