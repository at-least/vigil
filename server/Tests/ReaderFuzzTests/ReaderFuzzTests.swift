import Foundation
import Testing
import VigilHarness

private let server = URL(filePath: #filePath).appending(path: "../../..").standardizedFileURL

/// The built program, given a testdata folder that is not there: it ends as it looks for its first fixture, before the
/// crafted inputs, whose reading takes seconds and is the gate's step fuzz.
private func readerFuzz(seed: [String], environment: [String]) throws -> (
  end: ChildEnd, text: String
) {
  try run(
    server.appending(path: ".build/debug/ReaderFuzz").path, ["0", "no-such-folder"] + seed,
    environment: environment, in: server)
}

@Test func aFuzzRunSaysItsSeedAndWhereItsInputIsBeforeItReadsAny() async throws {
  // a run that ends early leaves the folder of its input, whose place it says
  try await withFolder { folder in
    let ran = try readerFuzz(
      seed: ["7"], environment: ["SWIFT_DETERMINISTIC_HASHING=1", "TMPDIR=\(folder.path)"])
    let lines = ran.text.split(separator: "\n")
    let first = try #require(lines.first)
    let input = try #require(
      first.wholeMatch(of: /ReaderFuzz: seed 7, .+; the input being read is (\/.+)/)?.1, "\(first)")
    #if os(Linux)
      #expect(first.contains("its address space held to 2048 MiB"))
    #endif
    let ofTheInput = URL(filePath: String(input)).deletingLastPathComponent()
    #expect(FileManager.default.fileExists(atPath: ofTheInput.path))
    #expect(
      ofTheInput.deletingLastPathComponent().resolvingSymlinksInPath().path
        == folder.resolvingSymlinksInPath().path)
    #expect(lines.last?.hasPrefix("ReaderFuzz: no fixture ") == true, "\(ran.text)")
    #expect(ran.end == .exited(1))
  }
}

@Test func aFuzzRunWhoseHashingIsNotFixedIsRefused() throws {
  let ran = try readerFuzz(seed: [], environment: [])
  #expect(ran.end == .exited(1))
  #expect(ran.text.contains("run it with SWIFT_DETERMINISTIC_HASHING=1"), "\(ran.text)")
}
