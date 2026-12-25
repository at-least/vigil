import Foundation
import Testing

@testable import VigilServer

// What the doc comment of `Vigil.run` promises of the process's signals, each by what the system itself says a signal
// does. The address's name does not resolve, so swift-nio makes no socket, at the first of which it has a process on Linux
// ignore SIGPIPE too.

/// What a signal does in this process: 0 is its default, 1 that it is ignored, and any other number a function's address.
private typealias Disposition = Int

/// What each signal does in this process now, by its number.
private func dispositions() -> [Int32: Disposition] {
  var found: [Int32: Disposition] = [:]
  for number in Int32(1)..<32 {
    var action = sigaction()
    guard unsafe sigaction(number, nil, &action) == 0 else { continue }
    #if canImport(Darwin)
      let handler = unsafe action.__sigaction_u.__sa_handler
    #else
      let handler = unsafe action.__sigaction_handler.sa_handler
    #endif
    found[number] = unsafe unsafeBitCast(handler, to: Disposition.self)
  }
  return found
}

private func runWithNoSocket<Result: Sendable>(
  _ body: @Sendable () async throws -> Result
) async throws -> Result {
  let url = try #require(URL(string: "http://nohost.invalid"))
  let configuration = Vigil.Configuration(
    url: url, key: aKey, service: shop, version: "0c9e01", environment: .production, host: "web-1")
  return try await Vigil.run(configuration) { _ in try await body() }
}

/// On Linux SIGPIPE is ignored from the call on and once `run` has returned, whatever the server had set, and no other
/// signal is touched. On macOS none is.
@Test(arguments: [false, true])
func runChangesWhatSIGPIPEDoesOnLinuxAndNoOtherSignal(hasAHandlerOfItsOwn: Bool) async {
  await #expect(processExitsWith: .success) { [hasAHandlerOfItsOwn] in
    signal(SIGPIPE, hasAHandlerOfItsOwn ? { _ in } : SIG_DFL)
    let before = dispositions()
    #expect(before.count > 20)
    #expect((before[SIGPIPE] == 0) == !hasAHandlerOfItsOwn)
    var wanted = before
    #if !canImport(Darwin)
      wanted[SIGPIPE] = 1
    #endif
    let during = try await runWithNoSocket { dispositions() }
    #expect(during == wanted)
    #expect(dispositions() == wanted)
  }
}

#if os(Linux)
  /// Whether a program that this process starts now begins with SIGPIPE ignored, as the system says of that program.
  private func startsAProgramThatIgnoresSIGPIPE() throws -> Bool {
    let program = Process()
    program.executableURL = URL(filePath: "/usr/bin/grep")
    program.arguments = ["SigIgn", "/proc/self/status"]
    let output = Pipe()
    program.standardOutput = output
    try program.run()
    let line = try output.fileHandleForReading.readToEnd() ?? Data()
    program.waitUntilExit()
    // `SigIgn:` and a mask in hex, whose lowest bit is signal 1's
    let words = String(decoding: line, as: UTF8.self).split(whereSeparator: \.isWhitespace)
    let mask = try #require(words.last.flatMap { UInt64($0, radix: 16) }, "\(words)")
    return mask >> UInt64(SIGPIPE - 1) & 1 == 1
  }

  /// Foundation's `Process` starts a program with what the signal does in the server.
  @Test func aProgramTheServerStartsBeginsWithSIGPIPEIgnored() async {
    await #expect(processExitsWith: .success) {
      signal(SIGPIPE, SIG_DFL)
      #expect(try !startsAProgramThatIgnoresSIGPIPE(), "before the run")
      let during = try await runWithNoSocket { try startsAProgramThatIgnoresSIGPIPE() }
      #expect(during, "in its body")
      #expect(try startsAProgramThatIgnoresSIGPIPE(), "after it")
    }
  }
#endif
