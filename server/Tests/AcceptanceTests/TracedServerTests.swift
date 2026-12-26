import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

// What the harness says of a TracedServer that a test runs beside vigil.

/// The words of the harness for what `body` met with a TracedServer of `shop-api`.
private func words(_ body: @escaping (URL) async throws -> Void) async throws -> String {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    do {
      try await server.withTracedServer(service: "shop-api", key: key, body)
    } catch {
      return "\(error)"
    }
    return "nothing was thrown"
  }
}

/// A test's folder is gone before its failure is read, so the failure has what the server wrote, on both outputs: where
/// the test itself failed, and where the server ended by itself after it listened, whether the test met that or not.
@Test func whatATracedServerWroteIsSaidWithTheTestsFailure() async throws {
  struct OfTheTest: Error {}
  let failed = try await words { address in
    _ = try await request(.get, "/cart", of: address)
    throw OfTheTest()
  }
  for part in ["OfTheTest", "serve: listening", "cart.read items=3"] {
    #expect(failed.contains(part), "\(part): \(failed)")
  }
  #expect(!failed.contains("ended by itself"), "\(failed)")
  let met = try await words { address in _ = try await request(.get, "/exit", of: address) }
  for part in ["ended by itself: exited(3)", "serve: listening", "ended by /exit"] {
    #expect(met.contains(part), "\(part): \(met)")
  }
  let unmet = try await words { address in _ = try? await request(.get, "/exit", of: address) }
  for part in ["ended by itself: exited(3)", "serve: listening", "ended by /exit"] {
    #expect(unmet.contains(part), "\(part): \(unmet)")
  }
}

@Test func twoTracedServersOfOneServiceWriteFilesOfTheirOwn() async throws {
  try await withServerOnTheMachinesClock { server in
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    try await server.withTracedServer(service: "shop-api", key: key) { first in
      try await server.withTracedServer(service: "shop-api", key: key) { second in
        #expect(first != second)
        let files = try FileManager.default.contentsOfDirectory(atPath: server.folder.path)
          .filter { $0.hasPrefix("traced-") }
        let ends = files.map { $0.suffix(4) }.sorted()
        #expect(ends == [".err", ".err", ".out", ".out"], "\(files)")
      }
    }
  }
}

/// One line that names what to set, and nothing else that was set.
@Test(arguments: ["VIGIL_URL", "VIGIL_KEY", "SERVICE"])
func aTracedServerNamesTheVariableThatIsMissing(_ missing: String) throws {
  let settings = ["VIGIL_URL=http://127.0.0.1:1", "VIGIL_KEY=k", "SERVICE=shop-api"]
    .filter { !$0.hasPrefix("\(missing)=") }
  let ran = try outcome(
    ["env", "-i"] + settings
      + [checkout.appending(path: "server/.build/debug/TracedServer").path])
  #expect(ran.end == .exited(2))
  #expect(
    ran.text
      == "\(missing) is not set: TracedServer reads VIGIL_URL, VIGIL_KEY and SERVICE\n")
}
