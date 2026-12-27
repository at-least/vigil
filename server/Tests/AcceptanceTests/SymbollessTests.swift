import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

/// The recorded tombstone's crashing library, as its frames name it.
let vendorBinary = "libcrasher.so"

/// Declares shop's `vendorBinary` symbol-less through the CLI.
func declareVendorBinary(_ server: Server) async throws {
  let run = try await server.run([
    "binary", "declare", "shop", vendorBinary, "--reason", "the vendor ships it stripped",
  ])
  guard run.end == .exited(0) else {
    throw HarnessError(description: "binary declare: \(run.end) \(run.stdout) \(run.stderr)")
  }
}

@Test func aBinaryIsDeclaredListedAndUndeclaredByTheAdminAlone() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await waitForTheStartsSweep(server)
    let refusals: [([String], String)] = [
      (
        ["binary", "declare", "nope", vendorBinary, "--reason", "x"],
        "no project is named nope"
      ),
      (
        ["binary", "declare", "shop", "lib/../x.so", "--reason", "x"],
        "is no binary's name"
      ),
      (["binary", "declare", "shop", vendorBinary, "--reason", ""], "--reason is 0 bytes"),
      (
        ["binary", "undeclare", "shop", vendorBinary],
        "\(vendorBinary) is not declared symbol-less in shop"
      ),
    ]
    for (arguments, words) in refusals {
      let run = try await server.run(arguments)
      #expect(run.end == .exited(2), "\(arguments): \(run.stdout)")
      #expect(run.stderr.contains(words), "\(arguments): \(run.stderr)")
    }
    let empty = try await server.run(["binary", "list", "shop"])
    #expect(empty.stdout.contains("shop has no declared symbol-less binary"))

    try await declareVendorBinary(server)
    let twice = try await server.run([
      "binary", "declare", "shop", vendorBinary, "--reason", "again",
    ])
    #expect(twice.end == .exited(2))
    #expect(twice.stderr.contains("is declared symbol-less in shop already"), "\(twice.stderr)")
    let listed = try await server.run(["binary", "list", "shop"])
    #expect(listed.stdout.contains("\(vendorBinary)  declared "), "\(listed.stdout)")
    #expect(listed.stdout.contains("the vendor ships it stripped"), "\(listed.stdout)")
    // serve says what another process declared
    try await waitForJournal(server, #""msg":"binary: declared""#)
    let line = try server.journal().first { $0.contains(#""msg":"binary: declared""#) }
    let declared = try #require(line)
    #expect(declared.contains(#""project":"shop""#), "\(declared)")
    #expect(declared.contains(#""binary":"libcrasher.so""#), "\(declared)")
    #expect(declared.contains(#""reason":"the vendor ships it stripped""#), "\(declared)")
    // no tool declares: an agent's token reaches no such call
    let listing = try await server.send(
      .post, "/mcp", headers: [(name: "Authorization", value: "Bearer \(agent)")],
      body: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
    let tools = String(decoding: listing.body, as: UTF8.self)
    #expect(tools.contains(#""name":"groups""#), "\(tools)")
    #expect(!tools.contains(#""name":"binary"#), "\(tools)")

    try await send(server, key: key, [try nativeCrash(pid: 1)])
    let made = try await groups(server, token: agent)
    #expect(made.map(\.title) == ["SIGSEGV: SEGV_MAPERR"])
    #expect(try await status(server, token: agent).standing.isEmpty)

    let undone = try await server.run(["binary", "undeclare", "shop", vendorBinary])
    #expect(undone.end == .exited(0), "\(undone.stderr)")
    try await waitForJournal(server, #""msg":"binary: undeclared""#)
    // not retroactive either way: the group made meanwhile stays, and the next crash lacks its file again
    try await send(server, key: key, [try nativeCrash(pid: 2)])
    #expect(try await groupEvents(server, token: agent) == ["1:1"])
    #expect(
      try await status(server, token: agent).standing.map(\.line)
        == ["unsymbolicated", "noSymbolFile"])
  }
}
