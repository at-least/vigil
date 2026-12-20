import Foundation
import ProcessRunner
import Testing

@testable import ShellCheckTestdata

/// A repository of its own that holds `files`, which git lists, deleted after `work`.
private func withRepository<Made>(_ files: [String: String], _ work: (String) throws -> Made) throws
  -> Made
{
  let folder = FileManager.default.temporaryDirectory.appending(
    path: "vigil-shellcheck-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  _ = try answer(["git", "init", "-q"], in: folder.path)
  for (path, text) in files {
    let file = folder.appending(path: path)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
  }
  _ = try answer(["git", "add", "-A"], in: folder.path)
  return try work(folder.path)
}

@Test func aRepositoryWithNoTestdataScriptIsRefused() throws {
  try withRepository(["scripts/a.sh": "#!/bin/sh\n"]) { repository in
    let refused = #expect(throws: Refused.self) { try shellCheckTestdata(of: repository) }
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
        #expect(throws: Refused.self) { try shellCheckTestdata(of: repository) }
      }
      let words = try #require(refused).description
      #expect(words.contains("In \(path) line 2:"), "\(words)")
      #expect(words.contains("over 2 scripts"), "\(words)")
    }
    let read = try withRepository(["server/testdata/sound.sh": sound]) {
      try shellCheckTestdata(of: $0)
    }
    #expect(read == 1)
  }
#endif
