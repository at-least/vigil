import Foundation
import Testing

@testable import VigilHarness

/// A serve that runs but never answers /health 200 is refused rather than handed to the test's body, with what serve
/// wrote to its standard error: the folder that holds it is deleted before the refusal is read. Here an address that
/// answers every request 302, and a child that writes a line to its standard error and sleeps.
@Test func aServerThatNeverAnswersHealthIsRefusedRatherThanUsed() async throws {
  try await withFolder { folder in
    let address = try RedirectingAddress(location: "http://127.0.0.1:1/")
    let thread = Thread { address.serve() }
    thread.start()
    defer { address.stop() }
    let output = folder.appending(path: "serve")
    let errors = output.appendingPathExtension("err")
    let sleeping = try Child(
      "/bin/sh", ["-c", "echo 'serve: a line of its own standard error' >&2; exec sleep 3600"],
      environment: [], output: output.appendingPathExtension("out").path, errorOutput: errors.path)
    let refusal = try await stopping(sleeping) {
      try await waitUntil(errors, holds: "serve: a line of its own standard error")
      let server = Server(url: address.url, folder: folder, standingClock: nil, serving: nil)
      return await #expect(throws: HarnessError.self) {
        try await waitForHealth(
          server, serving: sleeping, errors: errors, within: .milliseconds(200))
      }
    }
    #expect(
      refusal?.description.contains("did not answer /health") == true,
      "\(String(describing: refusal))")
    #expect(
      refusal?.description.contains("serve: a line of its own standard error") == true,
      "\(String(describing: refusal))")
  }
}

/// A serve that ends before it answers /health is refused with what it wrote to its standard error.
@Test func aServerThatEndsBeforeItAnswersHealthIsRefusedWithWhatItSaid() async throws {
  try await withFolder { folder in
    let output = folder.appending(path: "serve")
    let errors = output.appendingPathExtension("err")
    let ending = try Child(
      "/bin/sh", ["-c", "echo 'serve: the environment is refused' >&2; exit 2"],
      environment: [], output: output.appendingPathExtension("out").path, errorOutput: errors.path)
    #expect(await ending.end == .exited(2))
    let server = Server(url: URL(filePath: "/"), folder: folder, standingClock: nil, serving: nil)
    let refusal = await #expect(throws: HarnessError.self) {
      try await waitForHealth(server, serving: ending, errors: errors, within: .milliseconds(200))
    }
    #expect(
      refusal?.description.contains("ended before it answered /health") == true,
      "\(String(describing: refusal))")
    #expect(
      refusal?.description.contains("serve: the environment is refused") == true,
      "\(String(describing: refusal))")
  }
}

/// A serve that exits before its `serve: listening` line is refused with what it wrote to both its outputs: its
/// standard error holds why a start failed.
@Test func aServerThatExitsBeforeItListensIsRefusedWithWhatItWrote() async throws {
  try await withFolder { folder in
    let output = folder.appending(path: "serve.out")
    let errors = folder.appending(path: "serve.err")
    let ending = try Child(
      "/bin/sh",
      [
        "-c",
        "echo '{\"msg\":\"serve: starting\"}'; echo 'serve: the database is locked' >&2; exit 2",
      ],
      environment: [], output: output.path, errorOutput: errors.path)
    #expect(await ending.end == .exited(2))
    let refusal = await #expect(throws: HarnessError.self) {
      try await listeningPort(of: "vigil serve", output, errors: errors, serving: ending)
    }
    #expect(
      refusal?.description.contains("exited before it listened") == true,
      "\(String(describing: refusal))")
    for line in [#"{"msg":"serve: starting"}"#, "serve: the database is locked"] {
      #expect(refusal?.description.contains(line) == true, "\(String(describing: refusal))")
    }
  }
}

private func waitUntil(_ file: URL, holds text: String) async throws {
  let isHeld = try await becomesTrue {
    try String(contentsOf: file, encoding: .utf8).contains(text)
  }
  try #require(isHeld, "\(file.lastPathComponent) did not hold \(text)")
}

/// A refusal holds what a child wrote, and a device that answers a read without end would keep it from ever being thrown.
@Test func whatWasWrittenToNoFileIsNotReadBack() {
  let said = whatWasWritten(to: [URL(filePath: "/dev/zero")])
  #expect(
    said == "what was written to /dev/zero, which is no regular file, cannot be read back")
}
