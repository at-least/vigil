public import Foundation

/// The built `TracedServer`, beside vigil: a server of a user's, with the servers' SDK.
private let tracedServer = binary.deletingLastPathComponent().appending(path: "TracedServer")

extension Server {
  /// Runs `body` with the address of a TracedServer that sends this vigil what it logs and traces, as `service` and with
  /// the project's server `key`, once it holds its settings; and stops it as a deploy does, so that when this returns
  /// vigil has all it recorded. What `body` throws comes with what the server wrote on both outputs, as the test's folder
  /// is deleted before it is read; so does an end of the server's own, which `body` may have met as a request refused, or
  /// not at all.
  public func withTracedServer<T>(
    service: String, key: String, _ body: (URL) async throws -> T
  ) async throws -> T {
    let run = tracedRun(of: service)
    let (answer, end) = try await serveTraced(
      in: folder, as: run, sendingTo: url, service: service, key: key,
      errors: .file(folder.appending(path: "\(run).err"))
    ) { address in
      // its requests name the sampling by a rate only once it has one
      let holdsSettings = try await becomesTrue {
        try await !request(.get, "/tracestate", of: address).body.isEmpty
      }
      guard holdsSettings else {
        throw HarnessError(
          description: "TracedServer has no settings after \(waitedBeforeGivingUp)")
      }
      return try await body(address)
    }
    if let ended = endOfItsOwn(end) {
      throw HarnessError(
        description: "\(ended); \(whatWasWritten(to: outputs(of: run, in: folder)))")
    }
    return answer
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
      in: folder, as: tracedRun(of: "shop-api"), sendingTo: nowhere, service: "shop-api",
      key: String(repeating: "0", count: 64),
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

/// What the files of one run of a TracedServer are named by: two of one service may run at once in one folder.
private func tracedRun(of service: String) -> String { "traced-\(service)-\(UUID().uuidString)" }

/// The words for an end that is not what the harness's stop brings about, nil for that one.
private func endOfItsOwn(_ end: ChildEnd?) -> String? {
  if end == .exited(0) { return nil }
  return "TracedServer ended by itself: \(end.map { "\($0)" } ?? "how is not known")"
}

/// Its standard output, and its standard error where that is a file.
private func outputs(of run: String, in folder: URL) -> [URL] {
  [folder.appending(path: "\(run).out"), folder.appending(path: "\(run).err")]
}

private func serveTraced<T>(
  in folder: URL, as run: String, sendingTo vigil: URL, service: String, key: String,
  errors: ErrorOutput,
  _ body: (URL) async throws -> T
) async throws -> (answer: T, end: ChildEnd?) {
  let output = folder.appending(path: "\(run).out")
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
      try withClosedPipe(in: folder, named: "\(run).pipe") { try start(errors: $0) }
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
    // by what it ended with, as one that is ending when the harness stops it still runs
    let ended = endOfItsOwn(await serving.end).map { ", and \($0)" } ?? ""
    throw HarnessError(
      description: "\(error)\(ended); \(whatWasWritten(to: [output, errors]))")
  }
}
