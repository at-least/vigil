import Foundation
import ProcessRunner
import TestFolder
import Testing

@testable import ShellCheckTestdata

/// A repository of its own that holds `files`, which git lists, deleted after `work`.
private func withRepository<Made>(_ files: [String: String], _ work: (String) throws -> Made) throws
  -> Made
{
  try withFolder { folder in
    try git(["init", "-q"], in: folder)
    for (path, text) in files {
      let file = folder.appending(path: path)
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: file)
    }
    try git(["add", "-A"], in: folder)
    return try work(folder.path)
  }
}

@Test func aRepositoryWithNoTestdataScriptIsRefused() throws {
  try withRepository(["scripts/a.sh": "#!/bin/sh\n"]) { repository in
    let refused = #expect(throws: Refused.self) {
      try shellCheckTestdata(of: repository, environment: environmentOfATestsGit())
    }
    #expect(refused?.description.contains("delete this check") == true)
  }
}

#if os(Linux)
  // the gate's check runs on Linux alone: a Mac need have no shellcheck
  @Test func aFaultInATestdataScriptOfTheServerOrTheSDKsIsFound() throws {
    let sound = "#!/bin/sh\necho \"$1\"\n"
    let faulty = "#!/bin/sh\necho $1\n"
    for path in ["server/testdata/a/record.sh", "sdk/testdata/record.sh"] {
      let refused = try withRepository([path: faulty, "server/testdata/sound.sh": sound]) {
        repository in
        #expect(throws: Refused.self) {
          try shellCheckTestdata(of: repository, environment: environmentOfATestsGit())
        }
      }
      let words = try #require(refused).description
      #expect(words.contains("In \(path) line 2:"), "\(words)")
      #expect(words.contains("over 2 scripts"), "\(words)")
    }
    let read = try withRepository(["server/testdata/sound.sh": sound]) {
      try shellCheckTestdata(of: $0, environment: environmentOfATestsGit())
    }
    #expect(read == 1)
  }
#endif
