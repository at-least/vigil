import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

/// RUNBOOK.md's queries are what an operator runs on the box when something is wrong: each runs here with the
/// sqlite3 CLI on a database the server made (a crash in a group, an unsymbolicated one, a run, a symbol file), so a query naming a table or column the schema no longer has fails here.
@Test func theRunbooksQueriesRunOnADatabaseTheServerMade() async throws {
  guard try outcome(["sqlite3", "-version"]).end == .exited(0) else {
    throw HarnessError(
      description: "no sqlite3 CLI is on the PATH, which runs RUNBOOK.md's queries here as on the "
        + "box: install it, on Debian by sudo apt-get install sqlite3")
  }
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      try await registerRelease(server, ci: ci, "2.0", [c2, c1])
      let uploaded = try await uploadSymbolFile(
        server, ci: ci, project: "shop", mappingNamed(anrMapID, "a.b.C -> a:\n"))
      #expect(uploaded.status == 200)
      let batch = try appBatch(
        [
          appRun(), appExit(javaCrash(pid: 1, message: "x")), appExit(try nativeCrash(pid: 7)),
        ], launch: appLaunch(version: "2.0", build: "2.0"), launchStart: true)
      #expect(try await sendAppBatch(server, key: key, batch).status == 200)
      try await waitForTheWorker(server)
      let agent = try await createToken(server, "daily-agent")
      _ = try await status(server, token: agent)
    }

    let queries = try runbookQueries()
    // the key's INSERT, the deploy check's read and the twelve of Diagnosis
    #expect(queries.count == 14)
    // those that answer no row here: no deploy check was sent, no report waits or failed, an INSERT prints none, and the
    // query of a trace runs with `<trace id>` as it stands there, which is no trace's
    let emptyHere = [
      "dec0de00-0000-4000-8000-000000000001", "next_try_at IS NOT NULL", "INSERT INTO",
      "unhex('<trace id>')",
    ]
    for query in queries {
      // the project's id, which query 1 answers
      let ran = try outcome([
        "sqlite3", "-bail", folder.appending(path: "vigil.db").path,
        query.replacingOccurrences(of: "?", with: "1"),
      ])
      #expect(ran.end == .exited(0), "\(query)\n\(ran.text)")
      let readsNothingHere = emptyHere.contains { query.contains($0) }
      #expect(ran.text.isEmpty == readsNothingHere, "\(query)\nanswered: \(ran.text)")
    }
  }
}

/// The page's deploy check as it is given, but for the names in <> and the address: what it says of the answer, of the row and of the
/// journal is so, and `vigil status` has the check's release, which the release smoke looks for too.
@Test func theRunbooksDeployCheckIsStoredAsThePageSays() async throws {
  let version = "0123abc"
  let page = try String(contentsOf: checkout.appending(path: "RUNBOOK.md"), encoding: .utf8)
  let section = try #require(
    page.firstMatch(of: #/### 7\. The deploy check\n([\s\S]*?)\n## /#)?.output.1)
  let blocks = section.split(separator: /\n```(?:sql)?\n/).map(String.init)
  let call = try #require(blocks.first { $0.hasPrefix("curl -X POST ") })
  let query = try #require(blocks.first { $0.hasPrefix("SELECT ") })
  let row = try #require(blocks.first { $0.hasPrefix("1|") })
  try await withServer { server in
    let key = try await createProject(server, "android")
    let batchID = UUID().uuidString.lowercased()
    let now = try server.clock.milliseconds()
    var lines = call
    for (name, value) in [
      ("https://vigil.example.com", server.url.absoluteString), ("<the app ingest key>", key),
      ("<a lowercase UUID>", batchID), ("<now in ms>", "\(now)"), ("<vigil version>", version),
    ] {
      try #require(lines.contains(name), "\(lines)")
      lines = lines.replacing(name, with: value)
    }
    #expect(
      try command(["bash", "-c", "\(lines) --silent --show-error"]) == #"{"batchID":"\#(batchID)"}"#
    )
    try await waitForTheWorker(server)
    #expect(try stored(server, query) == [row])
    let line = try await lastLine(server, "ingest: batch stored")
    #expect(line.contains(#""launches":0"#), "\(line)")
    #expect(line.contains(#""reports":1"#), "\(line)")
    _ = try await lastLine(server, "worker: symbolicated")
    let agent = try await createToken(server, "shop-agent")
    let answer = try await verb(server, token: agent, ["status"]).stdout
    let wanted = #"android android "deploy-check (\#(version))" "#
    let hasTheRelease = answer.split(separator: "\n").contains { $0.hasPrefix(wanted) }
    #expect(hasTheRelease, "\(answer)")
  }
}
