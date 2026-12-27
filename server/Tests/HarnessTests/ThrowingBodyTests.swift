import Foundation
import Testing
import VigilHarness

/// A serve that the body holds as it throws answers no request to stop: `withServer` then kills it, and throws the body's own error.
/// It is let go once it has ended or a while has passed, so that a serve that was asked to stop ends too, by itself, and the test
/// fails and does not hang.
@Test func aBodyThatThrowsWhileItHoldsItsServerHasItKilledAndItsErrorThrown() async throws {
  struct OfTheBody: Error {}
  try await withFolder { folder in
    var ending: Task<ChildEnd?, any Error>?
    await #expect(throws: OfTheBody.self) {
      try await withServer(in: folder) { server in
        try server.hold()
        ending = Task {
          _ = try await becomesTrue(within: 100) { server.endedAt != nil }
          try server.letGo()
          return try await server.end()
        }
        throw OfTheBody()
      }
    }
    let end = try await #require(ending).value
    #expect(end == .signaled(SIGKILL))
  }
}
