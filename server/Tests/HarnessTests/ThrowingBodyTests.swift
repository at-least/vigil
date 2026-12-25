import Foundation
import Testing
import VigilHarness

/// A lever that a body has set stands as the body throws, and a serve that is asked to stop waits with the copy of its lost
/// database for as long: `withServer` then kills it, and throws the body's own error. The lever goes once serve has ended or a
/// while has passed, so that a serve that was asked to stop ends too, by itself, and the test fails and does not hang.
@Test func aBodyThatThrowsWhileACopyIsHeldHasItsServerKilledAndItsErrorThrown() async throws {
  struct OfTheBody: Error {}
  try await withFolder { folder in
    let lever = folder.appending(path: "lever")
    var ending: Task<ChildEnd?, any Error>?
    await #expect(throws: OfTheBody.self) {
      try await withServer(in: folder, environment: ["DATABASE_FAILS_WHILE=\(lever.path)"]) {
        server in
        try Data("copy held".utf8).write(to: lever)
        try FileManager.default.removeItem(at: folder.appending(path: "vigil.db"))
        // /health looks for the files once a second
        try server.clock.advance(seconds: 1)
        #expect(try await server.send(.get, "/health").status == 503)
        let isHeld = try await becomesTrue {
          try server.journal().contains { $0.contains(#""msg":"database: copying""#) }
        }
        #expect(isHeld)
        ending = Task {
          _ = try await becomesTrue(within: 100) { server.endedAt != nil }
          try FileManager.default.removeItem(at: lever)
          return try await server.end()
        }
        throw OfTheBody()
      }
    }
    let end = try await #require(ending).value
    #expect(end == .signaled(SIGKILL))
  }
}
