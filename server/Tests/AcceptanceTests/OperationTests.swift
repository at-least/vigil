import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

/// `count` runs of an operation, the first `failed` of them declined, their spans from `firstSpan` up.
func runs(
  _ name: String, _ count: Int, failed: Int = 0, milliseconds: Int64 = 120, firstSpan: Int
) -> [API.Operation] {
  (0..<count).map { index in
    operation(
      name, span: firstSpan + index, outcome: index < failed ? .failed : .ok,
      reason: index < failed ? "card declined" : nil, milliseconds: milliseconds)
  }
}

/// Sends one batch of the release's operations, from an install in the sample unless said.
func sendOperations(
  _ server: Server, key: String, version: String, _ operations: [API.Operation],
  sampled: Bool = true, environment: API.Environment = .production
) async throws {
  let response = try await sendRecords(
    server, key: key,
    try makeBatch(
      operations: operations, environment: environment, version: version, build: version,
      sampled: sampled))
  guard response.status == 200 else {
    throw HarnessError(
      description: "operations of \(version): \(response.status) "
        + String(decoding: response.body, as: UTF8.self))
  }
}

/// 2.0 fails one checkout in five, syncs eight times slower and never shares; 3.0, which holds the fix, does each as 1.0
/// did. Each rule opens a finding of its operation at 2.0's verdict, and 3.0's verifies the three.
@Test func anOperationsRegressionsAreFoundAndTheirFixesVerified() async throws {
  let credentials = Credentials()
  let opened = WorkRows()
  let closed = WorkRows()
  let deployed = DeployRows()
  /// The release's 100 sessions, four of them killed so that 100 decide the next, and its operations.
  func release(
    _ server: Server, _ version: String, _ commits: [String], failed: Int, sync: Int64,
    shares: Int, firstSpan: Int
  ) async throws {
    try await registerRelease(server, ci: await credentials.ci, version, commits)
    try await rateRelease(server, credentials, version, 0, kills: 4)
    try await sendOperations(
      server, key: await credentials.key, version: version,
      runs("checkout", 300, failed: failed, firstSpan: firstSpan)
        + runs("sync", 300, milliseconds: sync, firstSpan: firstSpan + 1_000)
        + runs("share", shares, firstSpan: firstSpan + 2_000))
  }
  try await hourly([
    { server in
      let key = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      let agent = try await createToken(server, "daily-agent")
      await credentials.set(key: key, ci: ci, agent: agent)
      try await release(server, "1.0", [c1], failed: 0, sync: 100, shares: 100, firstSpan: 1)
    },
    { server in
      try await release(
        server, "2.0", [c2, c1], failed: 60, sync: 800, shares: 0, firstSpan: 10_001)
    },
    { server in
      let agent = await credentials.agent
      await opened.set(try await work(server, token: agent).filter { $0.title != nil })
      await deployed.set(try deploys(server).first { $0.version == "2.0" })
      let checkoutRow = await opened.rows.first { $0.title == "checkout" }
      let id = try #require(checkoutRow?.id)
      let checkout = try await brief(server, token: agent, id)
      #expect(
        checkout.contains(
          "failureRate, the operation's runs sampled that failed or passed its time budget: 60 after, 0 before, "
            + "1.0 expected, over 300 runs sampled after."), "\(checkout)")
      #expect(checkout.contains(#"60: "card declined""#), "\(checkout)")
      #expect(checkout.contains(#"outcome: failed "card declined""#), "\(checkout)")
      let further = nextCalls(checkout, name: "checkout")
      #expect(further.map(\.first) == ["operations", "trace", "logs"])
      let runs = try await lines(server, token: agent, further[0])
      #expect(try runs.records("problems").values("reason") == ["card declined"])
      let trace = try await lines(server, token: agent, further[1])
      #expect(try trace.records("operations").values("name").contains("checkout"))
      for row in await opened.rows {
        try await must(server, token: agent, ["fix", "--id", row.id, "--commit", c9])
      }
      try await release(
        server, "3.0", [c9, c2], failed: 0, sync: 100, shares: 100, firstSpan: 20_001)
    },
    { server in
      await closed.set(
        try await work(server, token: await credentials.agent, all: true).filter {
          $0.title != nil
        })
    },
  ])
  let found = await opened.rows
  #expect(found.map(\.title) == ["checkout", "share", "sync"])
  #expect(found.map(\.rule) == ["failureRate", "volume", "duration"])
  #expect(await deployed.row?.verification.verdict == "regressed")
  #expect(await closed.rows.map(\.id) == found.map(\.id))
  #expect(await closed.rows.map(\.state) == ["verified", "verified", "verified"])
}

/// The findings of one operation, 300 runs a release of 100 ms: 2.0 fails 60 and takes `second`, and 3.0, which holds
/// the fix of the failures alone, fails none and takes 900 ms.
func fixedOfItsFailuresAlone(second: Int64) async throws -> [ListedWork] {
  let credentials = Credentials()
  let listed = WorkRows()
  func release(_ server: Server, _ version: String, _ commits: [String], failed: Int, slow: Int64)
    async throws
  {
    try await registerRelease(server, ci: await credentials.ci, version, commits)
    try await rateRelease(server, credentials, version, 0, kills: 4)
    let firstSpan = (try #require(Double(version))) * 10_000
    try await sendOperations(
      server, key: await credentials.key, version: version,
      runs("checkout", 300, failed: failed, milliseconds: slow, firstSpan: Int(firstSpan)))
  }
  try await hourly([
    { server in
      let key = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      let agent = try await createToken(server, "daily-agent")
      await credentials.set(key: key, ci: ci, agent: agent)
      try await release(server, "1.0", [c1], failed: 0, slow: 100)
    },
    { server in try await release(server, "2.0", [c2, c1], failed: 60, slow: second) },
    { server in
      let agent = await credentials.agent
      let failing = try await work(server, token: agent).first { $0.rule == "failureRate" }
      let id = try #require(failing?.id)
      try await must(server, token: agent, ["fix", "--id", id, "--commit", c9])
      try await release(server, "3.0", [c9, c2], failed: 0, slow: 900)
    },
    { server in
      await listed.set(
        try await work(server, token: await credentials.agent, all: true).filter {
          $0.title == "checkout"
        })
    },
  ])
  return await listed.rows
}

/// A fault that went and one that stayed or came are two findings: on one, the fix of the failures would close it with
/// the slowness unsaid, and every later release be compared with the slow one.
@Test(arguments: [100, 900] as [Int64])
func eachFaultOfAnOperationIsAFindingOfItsOwn(second: Int64) async throws {
  let rows = try await fixedOfItsFailuresAlone(second: second)
  #expect(rows.map(\.rule) == ["failureRate", "duration"])
  #expect(rows.map(\.state) == ["verified", "open"])
}

/// What installs outside the sample send is problems alone, so a rate that counted them would be all failures: 2.0's
/// verdict opens nothing on them, nor on a debug build's, and the daily pass finds them, whole.
@Test func aProblemFromOutsideTheSampleCountsInNoRate() async throws {
  let credentials = Credentials()
  try await hourly([
    { server in
      let key = try await createProject(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      await credentials.set(key: key, ci: "", agent: agent)
      try await rateRelease(server, credentials, "1.0", 0, kills: 4)
      try await sendOperations(
        server, key: key, version: "1.0", runs("checkout", 300, firstSpan: 1))
    },
    { server in
      let key = await credentials.key
      try await rateRelease(server, credentials, "2.0", 0)
      try await sendOperations(
        server, key: key, version: "2.0", runs("checkout", 300, firstSpan: 10_001))
      try await sendOperations(
        server, key: key, version: "2.0", runs("checkout", 40, failed: 40, firstSpan: 20_001),
        sampled: false)
      try await sendOperations(
        server, key: key, version: "2.0", runs("checkout", 200, failed: 200, firstSpan: 30_001),
        environment: .debug)
    },
    { server in
      let agent = await credentials.agent
      let second = try deploys(server).first { $0.version == "2.0" }
      #expect(second?.verification.verdict == "pass", "\(String(describing: second))")
      let operations = try await work(server, token: agent).filter { $0.title != nil }
      #expect(operations.isEmpty)
    },
    // the start's daily pass, the first since 2.0's verdict
    { server in
      let agent = await credentials.agent
      let found = try await work(server, token: agent).filter { $0.title != nil }
      #expect(found.map(\.rule) == ["untracked"])
      let id = try #require(found.first?.id)
      let text = try await brief(server, token: agent, id)
      #expect(text.contains(": 40, in 600.0 runs (600 sampled)."), "\(text)")
      // the keep rule keeps the first three's rows, which the reasons are read of
      #expect(text.contains("\n3: \"card declined\"\n"), "\(text)")
    },
  ])
}

/// One failure in a week no finding named is an agent's work, as a crash is; one that only ran is none. A release whose
/// deploy, no baseline, still watches holds its operations back, as its verdict judges them.
@Test func anOperationThatFailsAndNoFindingNamesIsUntracked() async throws {
  let credentials = Credentials()
  try await hourly([
    { server in
      let key = try await createProject(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      await credentials.set(key: key, ci: "", agent: agent)
      try await launches(server, key: key, version: "1.0", count: 4)
      try await sendOperations(
        server, key: key, version: "1.0",
        runs("checkout", 20, failed: 1, firstSpan: 1) + runs("sync", 20, firstSpan: 101))
    },
    { server in
      let found = try await listedFindings(server, token: await credentials.agent)
      #expect(found.map(\.rule) == ["untracked"])
      #expect(found.map(\.title) == ["checkout"])
      let opened = try server.journal().filter { $0.contains(#""msg":"untracked""#) }
      #expect(opened.last?.contains(#""operation":"checkout""#) == true, "\(opened)")
      let key = await credentials.key
      try await launches(server, key: key, version: "2.0", count: 4)
      try await sendOperations(
        server, key: key, version: "2.0", runs("refund", 20, failed: 1, firstSpan: 201))
    },
    { server in
      let found = try await listedFindings(server, token: await credentials.agent)
      #expect(found.map(\.title) == ["checkout"])
    },
  ])
}

/// The 201st name a service sends is counted with every later one as `(other)`, its own name kept, and `status` says
/// so with the newest of them: a name that holds an id would otherwise grow the counts with traffic.
@Test func operationNamesPastTheCapAreCountedAsOther() async throws {
  try await withFolder { folder in
    let agent = try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      try await launches(server, key: key, version: "1.0", count: 4)
      let names = (1...200).map { operation("open \($0)", span: $0) }
      // a debug build's names take no place
      try await sendOperations(
        server, key: key, version: "1.0", [operation("debug only", span: 900)], environment: .debug)
      try await sendOperations(server, key: key, version: "1.0", names)
      let early = try await status(server, token: agent).standing.filter {
        $0.line == "tooManyOperationNames"
      }
      #expect(early.isEmpty)
      try await sendOperations(
        server, key: key, version: "1.0",
        [
          operation("open 201", span: 201, outcome: .failed, reason: "x"),
          operation("open 202", span: 202, outcome: .failed, reason: "x"),
          operation("open 1", span: 203, outcome: .failed, reason: "x"),
        ])
      let line = try await status(server, token: agent).standing.first {
        $0.line == "tooManyOperationNames"
      }
      #expect(line?.names == #""open 202","open 201""#)
      return agent
    }
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      try await waitForTheStartPasses(server)
      let found = try await listedFindings(server, token: agent)
      #expect(found.map(\.title) == ["(other)", "open 1"])
      let text = try await brief(server, token: agent, try #require(found.first?.id))
      #expect(text.contains(#""vigil.operation": "open 201""#), "\(text)")
      #expect(text.contains(": 2, in 2.0 runs (2 sampled)."), "\(text)")
    }
  }
}
