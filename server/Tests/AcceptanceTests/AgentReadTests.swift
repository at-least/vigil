import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

@Test func theSetupBriefNamesTheKeptReportsThatLackedEachFile() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    // the release keeps its first three unsymbolicated bodies; a named crash beside them lacked nothing
    try await send(
      server, key: key,
      (1...4).map { obfuscatedCrash(pid: $0, mapID: otherMapID) }
        + [javaCrash(pid: 5, message: "x")])
    let markdown = try await brief(server, token: agent, "setup-shop")
    #expect(
      markdown.contains("`vigil report --id <id>` reads each: 3, 2, 1"), "\(markdown)")
    let newest = try await answeredReport(server, token: agent, 3)
    #expect(newest.body != nil)
  }
}

@Test func theStatusShowsADeployWhateverItsAge() async throws {
  try await withFolder { folder in
    let agent = try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await launches(server, key: key, version: "1.0", count: 4)
      return try await createToken(server, "daily-agent")
    }
    // the deploy's row is never swept, and the findings still name it: past the kept days it is shown, and compared with
    // nothing once a part of the day before it is swept
    for (hours, isKept) in [(28 * 24, true), (29 * 24 + 12, false), (34 * 24, false)] {
      try await withServer(in: folder, clockOffsetSeconds: Int64(hours) * hourSeconds) { server in
        try await waitForTheStartPasses(server)
        #expect(try deploys(server).map(\.version) == ["1.0"])
        let status = try await lines(server, token: agent, ["status"])
        let row = try #require(status.records("services").first)
        #expect(try row.value("release") == "1.0 (1.0)")
        #expect(
          try row.value("sessions_or_roots/sampled") == (isKept ? "none>none" : "not_kept"),
          "\(hours) hours")
        #expect(status.head.contains("not_kept: ") == !isKept, "\(status.head)")
      }
    }
  }
}

@Test func aGroupsReportsPageByHowManyWereRead() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await send(server, key: key, (1...25).map { javaCrash(pid: Int32($0), message: "x") })
    let group = try #require(try await groups(server, token: agent).first?.id)
    let first = try await reports(server, token: agent, group: group)
    let shown = try first.records("reports").map { try $0.value("report") }
    #expect(shown == (6...25).reversed().map(String.init))
    #expect(first.head.contains("; cut: the newest 20 reports shown"), "\(first.head)")
    let next = try #require(first.next.first)
    #expect(next.hasSuffix(" --group \(group) --skip 20"), "\(next)")
    let second = try await lines(
      server, token: agent, next.split(separator: " ").dropFirst().map(String.init))
    #expect(
      try second.records("reports").values("report") == ["5", "4", "3", "2", "1"])
    #expect(second.next == [])
    #expect(second.records("group").isEmpty, "a later page holds its reports alone")
  }
}

@Test func aSymbolFileDeclaredPastTheLimitIsRefusedUnread() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let limit = 500 << 20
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
