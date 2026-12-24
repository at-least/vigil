import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

/// The recorded tombstone's crashing library, as its frames and a setup gap name it.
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

@Test func aDeclaredSymbollessBinarysCrashIsAGroupAndItsDeployVerifiesAFix() async throws {
  let credentials = Credentials()
  var states: [String?] = []
  var unsymbolicated: [Int?] = []
  var titles: [String] = []
  var unsettled: [StatusLine] = []
  try await timeline(
    findingOneOfTwo(credentials) { server in
      try await must(server, token: await credentials.agent, ["fix", "--id", "1", "--commit", c9])
      // 3.0 holds the fix and has the sessions, but the vendor's library crashes in its window, read without a file
      try await registerRelease(server, ci: await credentials.ci, "3.0", [c9, c2])
      try await launches(
        server, key: await credentials.key, version: "3.0", count: 110,
        exits: [try nativeCrash(pid: 7)])
      try await waitForJournal(server, #""msg":"worker: symbolicated""#)
      // declared while 3.0 still watches: the error its window counted stays counted
      try await declareVendorBinary(server)
    } + [
      (
        3 * hourSeconds,
        { server in
          let agent = await credentials.agent
          states.append(try await state(server, token: agent, "1"))
          let third = try deploys(server).first { $0.version == "3.0" }
          states.append(third?.verification.verdict)
          unsymbolicated.append(third?.verification.unsymbolicated?.errors)
          try await registerRelease(server, ci: await credentials.ci, "4.0", [ca, c9])
          try await launches(
            server, key: await credentials.key, version: "4.0", count: 250,
            exits: [try nativeCrash(pid: 8), try nativeCrash(pid: 9)])
        }
      ),
      (
        4 * hourSeconds,
        { server in
          let agent = await credentials.agent
          states.append(try await state(server, token: agent, "1"))
          let fourth = try deploys(server).first { $0.version == "4.0" }
          unsymbolicated.append(fourth?.verification.unsymbolicated?.errors)
          titles = try await groups(server, token: agent).map(\.title)
          // the vendor's crash is a finding of its own, by the binary's name and offsets
          states.append(try await state(server, token: agent, "2"))
          let found = try await brief(server, token: agent, "2")
          #expect(found.contains("\n  \"\(vendorBinary) +0x66a\""), "\(found)")
          // 3.0's unread error lacked the same file, so it may have been this one
          #expect(found.contains("It may be older than its first release"), "\(found)")
          #expect(
            found.contains("These commits are the suspects, unless the error is one of"), "\(found)"
          )
          unsettled = try await status(server, token: agent).standing.filter {
            $0.line == "unsettledFix"
          }
        }
      ),
    ])
  #expect(states == ["fixed", "inconclusive", "verified", "open"])
  #expect(unsymbolicated == [1, nil])
  #expect(titles.contains("SIGSEGV: SEGV_MAPERR"), "\(titles)")
  #expect(unsettled.isEmpty, "\(unsettled)")
}

@Test func aCrashInADeclaredSymbollessBinaryIsAnUntrackedFinding() async throws {
  try await withFolder { folder in
    let agent = try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      try await declareVendorBinary(server)
      try await launches(
        server, key: key, version: "1.0", count: 4, exits: [try nativeCrash(pid: 100)])
      return agent
    }
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      try await waitForTheStartPasses(server)
      let rows = try await listedFindings(server, token: agent)
      #expect(rows.map(\.rule) == ["untracked"])
      let standing = try await status(server, token: agent).standing.map(\.line)
      #expect(!standing.contains("unsymbolicated"), "\(standing)")
    }
  }
}

@Test func aMissingSymbolFilesGapSaysBothWaysOutAndADeclaredBinaryIsNoGap() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let ci = try await createToken(server, "release-step", scope: "ci")
    try await registerRelease(server, ci: ci, "1.0", [c1])
    try await launches(
      server, key: key, version: "1.0", count: 4, exits: [try nativeCrash(pid: 1)])
    try await waitForJournal(server, #""msg":"worker: symbolicated""#)
    let command =
      "vigil-admin binary declare shop \(vendorBinary) --reason <why it has no symbol file>"
    let setup = try await brief(server, token: agent, "setup-shop")
    #expect(setup.contains("/api/v1/symbols?project=shop"), "\(setup)")
    #expect(setup.contains(command), "\(setup)")
    let listed = try await work(server, token: agent)
    #expect(listed.map(\.id) == ["setup-shop"])
    #expect(listed.map(\.gaps) == [1])
    let refused = try await verb(
      server, token: agent, ["dismiss", "--id", "setup-shop", "--reason", "a vendor's"])
    #expect(refused.end == .exited(2))
    #expect(refused.stdout.contains("vigil-admin binary declare"), "\(refused.stdout)")

    try await declareVendorBinary(server)
    // the gap is computed when read: the release that named the id before the declaration has none now
    let setupItems = try await work(server, token: agent).filter { $0.kind == .setup }
    #expect(setupItems.isEmpty)
    let none = try await verb(server, token: agent, ["brief", "--id", "setup-shop"])
    #expect(none.stdout.contains("None."), "\(none.stdout)")
  }
}

@Test func aBinaryIsDeclaredListedAndUndeclaredByTheAdminAlone() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await waitForTheStartPasses(server)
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
    #expect(tools.contains(#""name":"findings""#), "\(tools)")
    #expect(!tools.contains(#""name":"binary"#), "\(tools)")

    try await launches(
      server, key: key, version: "1.0", count: 4, exits: [try nativeCrash(pid: 1)])
    try await waitForJournal(server, #""msg":"worker: symbolicated""#)
    #expect(try await groupEvents(server, token: agent) == ["1:1"])

    let undone = try await server.run(["binary", "undeclare", "shop", vendorBinary])
    #expect(undone.end == .exited(0), "\(undone.stderr)")
    try await waitForJournal(server, #""msg":"binary: undeclared""#)
    // not retroactive either way: the group made meanwhile stays, and the next crash lacks its file again
    try await launches(
      server, key: key, version: "1.0", count: 1, exits: [try nativeCrash(pid: 2)])
    try await waitForJournal(server, #""msg":"worker: symbolicated""#, count: 2)
    #expect(try await groupEvents(server, token: agent) == ["1:1"])
    #expect(try await work(server, token: agent).map(\.id).contains("setup-shop"))
  }
}
