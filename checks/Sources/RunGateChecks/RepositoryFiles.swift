import Foundation
import GateChecks
import ListedFiles
import ProcessRunner

/// Every file of the checkout whose root is `repository`, those of `listedFiles`, with its bytes. A file that git lists and
/// that cannot be read is refused, as each check would read one less and pass: a file with no right to it, a link to
/// nowhere, one that a sparse checkout leaves out, and what is a folder here, a link to one or a sub-repository.
func repositoryFiles(in repository: String, environment: ProgramEnvironment) throws
  -> [RepositoryFile]
{
  try listedFiles(in: repository, environment: environment).map { file in
    let contents: Data
    do {
      contents = try Data(contentsOf: URL(fileURLWithPath: "\(repository)/\(file.path)"))
    } catch {
      throw Refused(
        "cannot read \(file.path), which git lists, so each check of the repository's files would read one file less: "
          + "\(mend(ofAFileThatIsNotTheRepositorys: "delete it or have git ignore it, as an editor's lock")), or, where a "
          + "sparse checkout leaves it out, run `git sparse-checkout disable`. Where it is a folder that took a committed "
          + "file's place, run `git add -A \(file.path)`; where it is a sub-repository or a link to a folder, whose files no "
          + "check reads, take it out of the repository. The system says: \(error)")
    }
    return RepositoryFile(
      path: file.path, bytes: Array(contents), isCommitted: file.isCommitted)
  }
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
