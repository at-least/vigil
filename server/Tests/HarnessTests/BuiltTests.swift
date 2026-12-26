import Foundation
import Testing
import VigilHarness

/// What is built apart from the test that takes it is refused where it is not there, or a source of it changed, came or
/// went since.
@Test(arguments: [
  ("", ""),
  ("rm built", "nothing was built, as "),
  (
    "touch -d 2026-12-02T00:00:00 Sources/Views/Main.swift",
    "Sources/Views/Main.swift, which changed since"
  ),
  ("touch -d 2026-12-02T00:00:00 project.yml", "project.yml, which changed since"),
  ("rm Sources/Views/Old.swift", "Sources/Views, which changed since"),
  // what changed in a folder that cannot be read is not known, the folder itself or one in it
  ("chmod 000 Sources", "cannot read the folder"),
  (
    "touch -d 2026-12-02T00:00:00 Sources/Views/Main.swift; chmod 000 Sources/Views",
    "cannot read the folder"
  ),
])
func whatWasBuiltBeforeATestIsRefusedOnceASourceChanged(_ change: String, _ refusal: String)
  async throws
{
  try await withFolder { folder in
    let ran = try run(
      "/bin/sh",
      [
        "-c",
        """
        set -e
        mkdir -p Sources/Views; touch Sources/Views/Main.swift Sources/Views/Old.swift project.yml built
        touch -d 2026-11-30T00:00:00 Sources/Views/Main.swift Sources/Views/Old.swift Sources/Views Sources project.yml
        touch -d 2026-12-01T00:00:00 built
        \(change)
        """,
      ], environment: ["PATH=/usr/bin:/bin"], in: folder)
    #expect(ran.end == .exited(0), "\(ran.text)")
    defer {
      for path in ["Sources", "Sources/Views"] {
        try? FileManager.default.setAttributes(
          [.posixPermissions: 0o755], ofItemAtPath: folder.appending(path: path).path)
      }
    }
    var said = ""
    do {
      try requireBuilt(
        folder.appending(path: "built"),
        from: [folder.appending(path: "Sources"), folder.appending(path: "project.yml")],
        by: "make app")
    } catch {
      said = "\(error)"
    }
    if refusal.isEmpty {
      #expect(said == "")
    } else {
      #expect(said.contains(refusal), "\(said)")
      #expect(said.contains("with make app"), "\(said)")
    }
  }
}
