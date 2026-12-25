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
    let errors = folder.appending(path: "traced-\(service).err")
    return try await serveTraced(
      in: folder, sendingTo: url, service: service, key: key, errors: .file(errors)
    ) { address in
      // its requests name the sampling by a rate only once it has one
      let holdsSettings = try await becomesTrue {
        try await !request(.get, "/tracestate", of: address).body.isEmpty
      }
      guard holdsSettings else {
        throw HarnessError(
          description: "TracedServer has no settings after \(waitedBeforeGivingUp); "
            + whatWasWritten(to: [errors]))
      }
      return try await body(address)
    }.answer
  }
}

#if os(Linux)
  /// Runs `body` with the address of a TracedServer whose vigil no one answers for and whose standard error is `errors`,
  /// which takes no line, and answers how it ended: stopped after `body`, or by itself during it.
  public func withTracedServerUnheard(
    in folder: URL, errors: UnwritableErrors, _ body: (URL) async throws -> Void
  ) async throws -> ChildEnd? {
    guard let nowhere = URL(string: "http://127.0.0.1:1") else {
      throw HarnessError(description: "port 1 makes no URL")
    }
    return try await serveTraced(
      in: folder, sendingTo: nowhere, service: "shop-api", key: String(repeating: "0", count: 64),
      errors: errors == .fullDisk ? .file(URL(filePath: "/dev/full")) : .closedPipe, body
    ).end
  }

  /// A standard error no line can be written to.
  public enum UnwritableErrors: Sendable, CaseIterable {
    /// A pipe whose reader has gone: a write is EPIPE, and SIGPIPE to a process that takes it.
    case closedPipe
    /// /dev/full: every write is ENOSPC.
    case fullDisk
  }
#endif

private enum ErrorOutput {
  case file(URL)
  case closedPipe
}

private func serveTraced<T>(
  in folder: URL, sendingTo vigil: URL, service: String, key: String, errors: ErrorOutput,
  _ body: (URL) async throws -> T
) async throws -> (answer: T, end: ChildEnd?) {
  let output = folder.appending(path: "traced-\(service).out")
  func start(errors: String) throws -> (Child, URL) {
    let serving = try Child(
      tracedServer.path, [],
      environment: ["VIGIL_URL=\(vigil.absoluteString)", "VIGIL_KEY=\(key)", "SERVICE=\(service)"],
      output: output.path, errorOutput: errors)
    return (serving, URL(filePath: errors))
  }
  let (serving, errors) =
    switch errors {
    case .file(let file): try start(errors: file.path)
    case .closedPipe:
      try withClosedPipe(in: folder, named: "traced-\(service).pipe") { try start(errors: $0) }
    }
  do {
    let port = try await listeningPort(of: "TracedServer", output, errors: errors, serving: serving)
    guard let address = URL(string: "http://127.0.0.1:\(port)") else {
      throw HarnessError(description: "port \(port) makes no URL")
    }
    let answer = try await body(address)
    await serving.stop()
    return (answer, await serving.end)
  } catch {
    await serving.stop()
    throw error
  }
}
