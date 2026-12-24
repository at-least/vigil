import Foundation
import GateChecks
import ProcessRunner
import TestFolder
import Testing

@testable import RunGateChecks

/// Runs git with `words` in `folder`, as an account of its own, with no hook of the machine's.
private func git(_ words: [String], in folder: URL) throws {
  _ = try answer(
    [
      "git", "-c", "user.name=a", "-c", "user.email=a@example.com", "-c", "commit.gpgsign=false",
      "-c", "core.hooksPath=/dev/null",
    ] + words, in: folder.path)
}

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

/// What reading the files of `repository` is refused with, or that it is not.
private func refusal(in repository: URL) -> String {
  do {
    return "not refused: \(try repositoryFiles(in: repository.path).map(\.path))"
  } catch {
    return "\(error)"
  }
}

@Test func aFileDeletedAndNotYetCommittedIsLeftOut() throws {
  try withRepository { repository in
    try write("c", to: repository.appending(path: "c.md"))
    #expect(try repositoryFiles(in: repository.path).map(\.path) == ["a.md", "sdk/b.md", "c.md"])
    try FileManager.default.removeItem(at: repository.appending(path: "a.md"))
    #expect(try repositoryFiles(in: repository.path).map(\.path) == ["sdk/b.md", "c.md"])
  }
}

/// A link is read as the file it leads to. One to nowhere is there for git, which lists it as no deleted file, and one to
/// a folder has no text of its own.
@Test func aLinkThatLeadsToNoFileIsRefused() throws {
  for (target, error) in [
    ("nowhere", "No such file or directory"), ("sdk", "Is a directory"),
  ] {
    for isAdded in [true, false] {
      try withRepository { repository in
        let link = repository.appending(path: "link.md").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "a.md")
        #expect(try repositoryFiles(in: repository.path).map(\.path).contains("link.md"))
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        if isAdded { try git(["add", "link.md"], in: repository) }
        let said = refusal(in: repository)
        #expect(said.hasPrefix("cannot read link.md, which git lists, "), "\(said)")
        #expect(said.contains(error), "\(said)")
      }
    }
  }
}

@Test func aFileWithNoRightToItIsRefused() throws {
  try withRepository { repository in
    let locked = repository.appending(path: "sdk/b.md").path
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
    // root reads it all the same
    guard getuid() != 0 else {
      #expect(try repositoryFiles(in: repository.path).count == 2)
      return
    }
    let said = refusal(in: repository)
    #expect(said.hasPrefix("cannot read sdk/b.md, which git lists, "), "\(said)")
    #expect(said.contains("Permission denied"), "\(said)")
  }
}

/// git says of each file in a folder that may not be entered that it is deleted, as it cannot look.
@Test func aFileInAFolderWithNoRightToItIsRefused() throws {
  try withRepository { repository in
    let folder = repository.appending(path: "sdk").path
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder)
    // so that the repository can be deleted
    defer {
      do {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
      } catch {
        Issue.record(error)
      }
    }
    // root enters it all the same
    guard getuid() != 0 else {
      #expect(try repositoryFiles(in: repository.path).count == 2)
      return
    }
    let said = refusal(in: repository)
    #expect(said.hasPrefix("cannot read sdk/b.md, which git lists, "), "\(said)")
    #expect(said.contains("Permission denied"), "\(said)")
  }
}

/// A folder in the place of a committed file is no deleted file to git, and a file in the place of a folder deletes what
/// was in it.
@Test func aFolderInAFilesPlaceIsRefusedAndAFileInAFoldersIsRead() throws {
  try withRepository { repository in
    let folder = repository.appending(path: "sdk")
    try FileManager.default.removeItem(at: folder)
    try write("c", to: folder)
    #expect(try repositoryFiles(in: repository.path).map(\.path) == ["a.md", "sdk"])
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
    #expect(try repositoryFiles(in: repository.path).map(\.path) == ["a.md", "sdk/b.md"])
    try git(["-c", "advice.addEmbeddedRepo=false", "add", "inner"], in: repository)
    let said = refusal(in: repository)
    #expect(said.hasPrefix("cannot read inner, which git lists, "), "\(said)")
    #expect(said.contains("Is a directory"), "\(said)")
  }
}

@Test func aFolderThatIsNoRepositoryIsRefused() throws {
  try withFolder { folder in
    #expect(refusal(in: folder).hasSuffix("run RunGateChecks from the repository's root"))
  }
}
