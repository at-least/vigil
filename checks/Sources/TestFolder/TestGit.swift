public import Foundation
import ProcessRunner

/// What git answers to `words` in `folder`, a test's own, with commits of an account made up for them.
@discardableResult
public func git(_ words: [String], in folder: URL) throws -> String {
  try answer(
    ["git", "-c", "user.name=test", "-c", "user.email=test@vigil.example"] + words, in: folder.path,
    environment: environmentOfATestsGit())
}
