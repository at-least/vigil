import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

@Test func aGroupsReportsPageByHowManyWereRead() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await send(server, key: key, (1...25).map { javaCrash(pid: Int32($0), message: "x") })
    let group = try #require(try await groups(server, token: agent).first?.id)
    let first = try await reports(server, token: agent, group: group)
    let shown = try first.records("reports").map { try $0.value("report") }
    // the more a crash's pid is, the earlier it was
    #expect(shown == (1...20).map(String.init))
    #expect(first.head.contains("; cut: the newest 20 reports shown"), "\(first.head)")
    let next = try #require(first.next.first)
    #expect(next.hasSuffix(" --group \(group) --skip 20"), "\(next)")
    let second = try await lines(
      server, token: agent, next.split(separator: " ").dropFirst().map(String.init))
    #expect(
      try second.records("reports").values("report") == ["21", "22", "23", "24", "25"])
    #expect(second.next == [])
    #expect(second.records("group").isEmpty, "a later page holds its reports alone")
  }
}

@Test func aSymbolFileDeclaredPastTheLimitIsRefusedUnread() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let limit = 96 << 20
    let status = try server.statusOfPost(
      "/api/v1/symbols?project=shop", declaringBytes: limit + 1,
      headers: [(name: "Authorization", value: "Bearer \(ci)")])
    #expect(status == 400)
    let journal = try server.journal()
    let refusals = journal.filter {
      $0.contains(#""msg":"api: refused""#) && $0.contains("past the \(limit)-byte limit")
    }
    #expect(refusals.count == 1, "\(journal)")
  }
}

@Test func noAnswerShowsACharacterItWouldActOn() async throws {
  // a bell, an escape sequence, a zero-width space, the bidirectional override and isolate, a line separator
  let acting = "\u{7}bel \u{1B}[31mred \u{200B}zw \u{202E}gnp.exe\u{2066} \u{2028}ls \\u001b"
  let scalars: [Unicode.Scalar] = [
    "\u{0}", "\u{7}", "\u{1B}", "\u{200B}", "\u{202E}", "\u{2066}", "\u{2028}",
  ]
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let batch = try appBatch(
      [
        appExit(javaCrash(pid: 1, message: "nul\u{0} \(acting)")),
        appError(
          acting, attributes: [API.Attribute(key: acting, value: acting)],
          before: [lineBefore(acting)]),
      ], launch: appLaunch(version: "2.0\u{202E}"))
    #expect(try await sendAppBatch(server, key: key, batch).status == 200)
    try await waitForTheWorker(server)
    let ofShop = ["--project", "shop", "--service", "android"] + wholeRun
    for (tool, showsTheText) in [
      (["groups"] + ofShop, true), (["groups"] + ofShop + ["--group", "1"], true),
      (["report", "--id", "1"], true), (["report", "--id", "2"], true), (["status"], false),
    ] {
      let run = try await verb(server, token: agent, tool)
      #expect(run.end == .exited(0), "\(tool): \(run.stderr) \(run.stdout)")
      let found = run.stdout.unicodeScalars.filter { scalars.contains($0) }.map(\.value)
      #expect(found == [], "\(tool)")
      if showsTheText {
        // the text beside them stands, and what a client wrote as six plain characters is no escape
        #expect(run.stdout.contains("gnp.exe"), "\(tool): \(run.stdout)")
        #expect(run.stdout.contains(#"\\u001b"#), "\(tool): \(run.stdout)")
      }
    }
  }
}
