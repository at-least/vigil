#if os(Linux)
  import Foundation
  import Testing

  @testable import VigilHarness

  /// What withEmulator looks for once the emulator was ended: a process that has another parent and a session of its own,
  /// as the emulator's crash handler does, is found by the folder it was started with.
  @Test func aProcessLeftAliveIsFoundByTheFolderItWasStartedWith() async throws {
    try await withFolder { folder in
      let started = try run(
        "/bin/sh", ["-c", "setsid sleep 60 >/dev/null & echo $!"],
        environment: ["TMPDIR=\(folder.path)"],
        in: folder)
      let pid = try #require(Int32(started.text.split(separator: "\n").first ?? ""), "\(started)")
      defer { kill(pid, SIGKILL) }
      var found: [String] = []
      let isFound = try await becomesTrue {
        found = try processes(startedIn: folder)
        return found == ["\(pid) sleep 60 "]
      }
      #expect(isFound, "the folder's processes: \(found)")
      kill(pid, SIGKILL)
      let isGone = try await becomesTrue {
        found = try processes(startedIn: folder)
        return found.isEmpty
      }
      #expect(isGone, "the folder's processes: \(found)")
    }
  }
#endif
