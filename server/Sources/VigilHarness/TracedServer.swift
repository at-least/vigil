public import Foundation

/// The built `TracedServer`, beside vigil: a server of a user's, with the servers' SDK.
private let tracedServer = binary.deletingLastPathComponent().appending(path: "TracedServer")

extension Server {
  /// Runs `body` with the address of a TracedServer that sends this vigil what it logs and traces, as `service` and with
  /// the project's server `key`, once it holds its settings; and stops it as a deploy does, so that when this returns
  /// vigil has all it recorded.
  public func withTracedServer<T>(
    service: String, key: String, _ body: (URL) async throws -> T
  ) async throws -> T {
    let output = folder.appending(path: "traced-\(service).out")
    let errors = folder.appending(path: "traced-\(service).err")
    let serving = try Child(
      tracedServer.path, [],
      environment: ["VIGIL_URL=\(url.absoluteString)", "VIGIL_KEY=\(key)", "SERVICE=\(service)"],
      output: output.path, errorOutput: errors.path)
    do {
      let port = try await listeningPort(
        of: "TracedServer", output, errors: errors, serving: serving)
      guard let address = URL(string: "http://127.0.0.1:\(port)") else {
        throw HarnessError(description: "port \(port) makes no URL")
      }
      // its requests name the sampling by a rate only once it has one
      let holdsSettings = try await becomesTrue {
        try await !request(.get, "/tracestate", of: address).body.isEmpty
      }
      guard holdsSettings else {
        throw HarnessError(
          description: "TracedServer has no settings after \(waitedBeforeGivingUp); "
            + whatWasWritten(to: [errors]))
      }
      let result = try await body(address)
      await serving.stop()
      return result
    } catch {
      await serving.stop()
      throw error
    }
  }
}
