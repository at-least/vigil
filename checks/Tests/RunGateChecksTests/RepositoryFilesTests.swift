import Foundation
import GateChecks
import ProcessRunner
import TestFolder
import Testing

@testable import RunGateChecks

private func write(_ text: String, to file: URL) throws {
  try FileManager.default.createDirectory(
    at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
  try Data(text.utf8).write(to: file)
}

/// Runs `work` with a repository of its own that has committed a.md and sdk/b.md, deleted after it.
private func withRepository(_ work: (URL) throws -> Void) throws {
  try withFolder { folder in
    try git(["init", "-q"], in: folder)
    try write("a", to: folder.appending(path: "a.md"))
    try write("b", to: folder.appending(path: "sdk/b.md"))
    try git(["add", "-A"], in: folder)
    try git(["commit", "-q", "-m", "a"], in: folder)
    try work(folder)
  }
}

/// The paths of the files read of `repository`.
private func paths(in repository: URL) throws -> [String] {
  try repositoryFiles(in: repository.path, environment: environmentOfATestsGit()).map(\.path)
}

/// What reading the files of `repository` is refused with, or that it is not.
private func refusal(in repository: URL) -> String {
  do {
    return "not refused: \(try paths(in: repository))"
  } catch {
    return "\(error)"
  }
}

@Test func aFileDeletedAndNotYetCommittedIsLeftOut() throws {
  try withRepository { repository in
    try write("c", to: repository.appending(path: "c.md"))
    #expect(try paths(in: repository) == ["a.md", "sdk/b.md", "c.md"])
    try FileManager.default.removeItem(at: repository.appending(path: "a.md"))
    #expect(try paths(in: repository) == ["sdk/b.md", "c.md"])
  }
}

/// A link is read as the file it leads to. One to nowhere is there for git, which lists it as no deleted file, and one to
/// a folder has no text of its own.
@Test func aLinkThatLeadsToNoFileIsRefused() throws {
  for target in ["nowhere", "sdk"] {
    for isAdded in [true, false] {
      try withRepository { repository in
        let link = repository.appending(path: "link.md").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "a.md")
        #expect(try paths(in: repository).contains("link.md"))
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        if isAdded { try git(["add", "link.md"], in: repository) }
        let said = refusal(in: repository)
        #expect(said.hasPrefix("cannot read link.md, which git lists, "), "\(said)")
        // an editor's lock is a link to nowhere, which nobody added
        #expect(said.contains("delete it or have git ignore it"), "\(said)")
        // what was found and the mend are read before the system's words
        #expect(said.contains("take it out of the repository. The system says: "), "\(said)")
      }
    }
  }
}

@Test(.enabled(if: geteuid() != 0, "root reads a file with no right to it"))
func aFileWithNoRightToItIsRefused() throws {
  try withRepository { repository in
    let locked = repository.appending(path: "sdk/b.md").path
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
    let said = refusal(in: repository)
    #expect(said.hasPrefix("cannot read sdk/b.md, which git lists, "), "\(said)")
  }
}

/// Runs `work` with no right to `folder`, which is given back after it, so that the folder can be deleted.
private func withNoRight(to folder: URL, _ work: () throws -> Void) throws {
  func permit(_ mode: Int) throws {
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
  }
  try permit(0)
  defer {
    do { try permit(0o755) } catch { Issue.record(error) }
  }
  try work()
}

private let rootEnters: Comment = "root enters a folder with no right to it"

/// git says of each file in a folder that may not be entered that it is deleted, as it cannot look, and warns that it could
/// not.
@Test(.enabled(if: geteuid() != 0, rootEnters))
func aFileInAFolderWithNoRightToItIsRefused() throws {
  try withRepository { repository in
    try withNoRight(to: repository.appending(path: "sdk")) {
      let said = refusal(in: repository)
      #expect(
        said.hasPrefix("git ls-files -z --deleted warned as it listed the repository's files, "),
        "\(said)")
      #expect(said.contains("cannot lstat 'sdk/b.md'"), "\(said)")
    }
  }
}

/// git ends with 0, having warned, and lists no file of a folder that nobody added and that it may not enter.
@Test(.enabled(if: geteuid() != 0, rootEnters))
func anUntrackedFolderWithNoRightToItIsRefused() throws {
  try withRepository { repository in
    try write("c", to: repository.appending(path: "new/c.md"))
    try withNoRight(to: repository.appending(path: "new")) {
      let said = refusal(in: repository)
      #expect(
        said.hasPrefix(
          "git ls-files -z --others --exclude-standard warned as it listed the repository's files, "
        ),
        "\(said)")
      // the folder, which git's own words name
      #expect(said.contains("'new/'"), "\(said)")
    }
  }
}

/// A folder in the place of a committed file is no deleted file to git, and a file in the place of a folder deletes what
/// was in it.
@Test func aFolderInAFilesPlaceIsRefusedAndAFileInAFoldersIsRead() throws {
  try withRepository { repository in
    let folder = repository.appending(path: "sdk")
    try FileManager.default.removeItem(at: folder)
    try write("c", to: folder)
    #expect(try paths(in: repository) == ["a.md", "sdk"])
    try FileManager.default.removeItem(at: repository.appending(path: "a.md"))
    try write("d", to: repository.appending(path: "a.md/d.md"))
    let said = refusal(in: repository)
    #expect(said.hasPrefix("cannot read a.md, which git lists, "), "\(said)")
    #expect(said.contains("run `git add -A a.md`"), "\(said)")
  }
}

/// git lists a file that a sparse checkout leaves out, and lists it as no deleted one.
@Test func aSparseCheckoutIsRefused() throws {
  try withRepository { repository in
    try git(["sparse-checkout", "set", "--no-cone", "/*", "!/sdk/"], in: repository)
    let said = refusal(in: repository)
    #expect(said.hasPrefix("cannot read sdk/b.md, which git lists, "), "\(said)")
    #expect(said.contains("run `git sparse-checkout disable`"), "\(said)")
  }
}

/// git lists a sub-repository by its folder, and another checkout that is not added by its folder and a `/`.
@Test func aSubRepositoryIsRefusedAndAnotherCheckoutIsNotRead() throws {
  try withRepository { repository in
    let inner = repository.appending(path: "inner")
    try write("c", to: inner.appending(path: "c.md"))
    try git(["init", "-q"], in: inner)
    try git(["add", "-A"], in: inner)
    try git(["commit", "-q", "-m", "c"], in: inner)
    #expect(try paths(in: repository) == ["a.md", "sdk/b.md"])
    try git(["-c", "advice.addEmbeddedRepo=false", "add", "inner"], in: repository)
    let said = refusal(in: repository)
    #expect(said.hasPrefix("cannot read inner, which git lists, "), "\(said)")
  }
}

#if os(Linux)
  /// macOS makes no file of such a name. The command that the refusal gives finds it, and `git add -A` once it is renamed
  /// has git list the new name alone, where git had the old one.
  @Test func aNameThatIsNoUTF8IsRefusedWithTheWayToFindIt() throws {
    try withRepository { repository in
      let folder = repository.path
      try run(
        ["bash", "-c", #": >"$1"/$'c\xff.md'"#, "bash", folder], output: .ofThisProcess,
        errors: .ofThisProcess)
      let said = refusal(in: repository)
      let command = try #require(said.firstMatch(of: /`(git [^`]*)`/)?.output.1)
      let named = try answer(
        ["bash", "-c", String(command)], in: folder, environment: environmentOfATestsGit())
      #expect(named == #""c\377.md""#)
      let mend = try #require(
        said.firstMatch(
          of:
            /Where git ended with exit status 0 and its output is no UTF-8, change nothing in this check.*/
        ),
        "\(said)"
      ).output
      try git(["add", "-A"], in: repository)
      try git(["commit", "-q", "-m", "c"], in: repository)
      #expect(refusal(in: repository).hasSuffix(mend))
      try run(
        ["bash", "-c", #"mv "$1"/$'c\xff.md' "$1"/c.md"#, "bash", folder], output: .ofThisProcess,
        errors: .ofThisProcess)
      #expect(refusal(in: repository).hasSuffix(mend))
      #expect(mend.contains("run `git add -A` after that"), "\(said)")
      try git(["add", "-A"], in: repository)
      #expect(try paths(in: repository) == ["a.md", "c.md", "sdk/b.md"])
    }
  }
#endif

@Test func aFolderThatIsNoRepositoryIsRefused() throws {
  try withFolder { folder in
    let said = refusal(in: folder)
    #expect(said.contains("run RunGateChecks from the repository's root. "), "\(said)")
    #expect(said.hasSuffix(". git ls-files -z --deleted ended with exit status 128"), "\(said)")
  }
}

/// The hook of another repository gives its variables to the tests it runs.
@Test func aTestsGitWritesInItsFolderAloneWhateverAHookHasSet() async {
  await #expect(processExitsWith: .success) {
    try withFolder { hooks in
      try git(["init", "-q"], in: hooks)
      try write("a", to: hooks.appending(path: "a.md"))
      unsafe setenv("GIT_DIR", hooks.appending(path: ".git").path, 1)
      unsafe setenv("GIT_WORK_TREE", hooks.path, 1)
      unsafe setenv("GIT_INDEX_FILE", hooks.appending(path: ".git/index").path, 1)
      // a machine's language, in which git would say what a test looks for
      unsafe setenv("LC_ALL", "de_DE.UTF-8", 1)
      #expect(try answer(["printenv", "LC_ALL"], environment: environmentOfATestsGit()) == "C")
      try withRepository { repository in
        let read = try paths(in: repository)
        #expect(read == ["a.md", "sdk/b.md"])
      }
      let added = try git(["ls-files"], in: hooks)
      #expect(added.isEmpty)
      #expect(throws: Refused.self) { try git(["rev-parse", "--verify", "-q", "HEAD"], in: hooks) }
    }
  }
}

/// A target's Swift files are read, those of a folder in its own too. A walk that finds nothing would check none.
@Test func aTargetsFolderThatIsNotThereIsRefused() throws {
  try withFolder { folder in
    let target = folder.appending(path: "Sources/A")
    func read() throws -> [String] {
      try sourceFiles(
        ofTarget: "A", isTest: false, in: target.path, manifestPath: "server/Package.swift"
      ).map(\.path)
    }
    let refused = #expect(throws: Refused.self) { try read() }
    #expect(isOfTheFolder(target, refused), "\(refused?.description ?? "")")
    try write("a", to: target.appending(path: "in/a.swift"))
    try write("b", to: target.appending(path: "b.txt"))
    #expect(try read() == [target.path + "/in/a.swift"])
  }
}

@Test(.enabled(if: geteuid() != 0, rootEnters))
func aTargetsFolderWithNoRightToItOrToOneInItIsRefused() throws {
  try withFolder { folder in
    let target = folder.appending(path: "Sources/A")
    try write("a", to: target.appending(path: "in/a.swift"))
    for locked in [target, target.appending(path: "in")] {
      try withNoRight(to: locked) {
        let refused = #expect(throws: Refused.self) {
          try sourceFiles(
            ofTarget: "A", isTest: false, in: target.path, manifestPath: "server/Package.swift")
        }
        #expect(isOfTheFolder(target, refused), "\(refused?.description ?? "")")
      }
    }
  }
}

/// git is not asked for a target's files, so a mend by its ignored files is none.
@Test func aTargetsFileThatCannotBeReadIsRefusedWithAMendThatFitsIt() throws {
  try withFolder { folder in
    try FileManager.default.createSymbolicLink(
      atPath: folder.appending(path: "a.swift").path, withDestinationPath: "nowhere")
    let said = try #require(
      #expect(throws: Refused.self) {
        try sourceFiles(
          ofTarget: "A", isTest: false, in: folder.path, manifestPath: "Package.swift")
      }
    ).description
    #expect(
      said.hasPrefix(
        "cannot read \(folder.path)/a.swift, so no check would read it: where it is none of the repository's, delete it; "
      ),
      "\(said)")
    #expect(said.contains("write it anew as that. The system says: "), "\(said)")
  }
}

/// SwiftPM builds no file whose name, or whose folder's, begins with a dot, as an editor's lock, a link to nowhere.
@Test func aNameOfATargetThatBeginsWithADotIsPassedOver() throws {
  try withFolder { folder in
    try write("a", to: folder.appending(path: "in/a.swift"))
    try write("b", to: folder.appending(path: ".in/b.swift"))
    try FileManager.default.createSymbolicLink(
      atPath: folder.appending(path: "in/.#a.swift").path, withDestinationPath: "nowhere")
    let read = try sourceFiles(
      ofTarget: "A", isTest: false, in: folder.path, manifestPath: "Package.swift")
    #expect(read.map(\.path) == [folder.path + "/in/a.swift"])
  }
}

/// Whether `refused` names the target's folder first, and where it is said before the system's words.
private func isOfTheFolder(_ folder: URL, _ refused: Refused?) -> Bool {
  refused?.description.hasPrefix("cannot read the folder \(folder.path) of the target A, ") == true
    && refused?.description.contains(
      "correct the target's `path` in server/Package.swift. The system says: ") == true
}

/// one-gate.json refuses a run that ends without it.
@Test func theLastLineSaysHowMuchWasRead() {
  #expect(
    lastLine(filesRead: 797, targets: 61, findings: 0)
      == "RunGateChecks: read 797 files of the repository and 61 targets, findings: 0")
}
