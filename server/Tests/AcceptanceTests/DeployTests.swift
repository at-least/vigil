import Foundation
import Testing
import VigilHarness
import VigilWire

let hourSeconds: Int64 = 3_600

/// Sends a batch of the release from an install, again a second of the server's clock later when the rate limit answers
/// 429.
func sendRelease(
  _ server: Server, key: String, version: String, start: Bool = false, logs: [API.LogLine] = [],
  exits: [API.AndroidExit] = [], diagnostics: [String] = [], logged: [API.LoggedError] = [],
  install: UUID, platform: API.Platform = .android(r8MapID: nil)
) async throws {
  let batch = try makeBatch(
    start: start, logs: logs, exits: exits, diagnostics: diagnostics, logged: logged,
    install: install, platform: platform, version: version, build: version)
  var response = try await sendRecords(server, key: key, batch)
  if response.status == 429 {
    try server.clock.advance(seconds: 1)
    response = try await sendRecords(server, key: key, batch)
  }
  guard response.status == 200 else {
    throw HarnessError(description: "a batch of \(version): \(response.status)")
  }
}

/// The release step of the app `key` is of, where the test has not registered the release itself: its commits are one of
/// its own, then those of the release registered last, so the range of each deploy is known.
func releaseStep(
  _ server: Server, key: String, version: String, build: String? = nil,
  platform: API.Platform = .android(r8MapID: nil)
) async throws {
  struct Registered: Decodable {
    var slug: String
    var service: String?
    var version: String?
    var build: String?
    var commits: String?
  }
  let build = build ?? version
  let service =
    switch platform {
    case .ios: "ios"
    case .android: "android"
    }
  let rows = try JSONDecoder().decode(
    [Registered].self,
    from: Data(
      try command([
        "sqlite3", "-bail", "-json", server.folder.appending(path: "vigil.db").path,
        """
        SELECT projects.slug, services.name AS service, releases.version, releases.build,
        json(releases.commits) AS commits
        FROM ingest_keys JOIN projects ON projects.id = ingest_keys.project_id
        LEFT JOIN services ON services.project_id = projects.id AND services.name = '\(service)'
        LEFT JOIN releases ON releases.service_id = services.id AND releases.registered_at IS NOT NULL
        WHERE ingest_keys.key = '\(key)' ORDER BY releases.registered_at, releases.id
        """,
      ]).utf8))
  let project = try #require(rows.first).slug
  guard !rows.contains(where: { $0.version == version && $0.build == build }) else { return }
  let before = try rows.last?.commits.map {
    try JSONDecoder().decode([String].self, from: Data($0.utf8))
  }
  let own = (UUID().uuidString + UUID().uuidString).lowercased().filter(\.isHexDigit).prefix(40)
  let ci = try await createToken(
    server, "release-step-\(UUID().uuidString.lowercased().prefix(8))", scope: "ci")
  // a version is any text a client sent, a newline and a `&` among it
  let (escapedVersion, escapedBuild) = (
    try #require(version.addingPercentEncoding(withAllowedCharacters: .alphanumerics)),
    try #require(build.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
  )
  let response = try await server.send(
    .post,
    "/api/v1/releases?project=\(project)&service=\(service)&version=\(escapedVersion)&build=\(escapedBuild)",
    headers: [(name: "Authorization", value: "Bearer \(ci)")],
    body: Data(([String(own)] + (before ?? [])).joined(separator: "\n").utf8))
  guard response.status == 200 else {
    throw HarnessError(
      description:
        "the release step of \(version): \(response.status) \(String(decoding: response.body, as: UTF8.self))"
    )
  }
}

/// `count` sessions of the release, after its release step, from four installs, which deploys it at the third; the exit records, then the
/// diagnostics, then the logged errors, ride in the launches after those three, one a launch, so each arrives in the deploy's window (one sent
/// before the deploy's minute is outside it), or from the first when there are too few launches for that. The first two
/// sessions count in the deploy's window only in its minute, which the server's clock, standing still, stays in.
func launches(
  _ server: Server, key: String, version: String, count: Int, exits: [API.AndroidExit] = [],
  diagnostics: [String] = [], logged: [API.LoggedError] = [],
  platform: API.Platform = .android(r8MapID: nil)
) async throws {
  try await releaseStep(server, key: key, version: version, platform: platform)
  let installs = (0..<4).map { _ in UUID() }
  typealias Ride = (exits: [API.AndroidExit], diagnostics: [String], logged: [API.LoggedError])
  let reports: [Ride] =
    exits.map { ([$0], [], []) } + diagnostics.map { ([], [$0], []) }
    + logged.map { ([], [], [$0]) }
  let first = max(0, min(liveInstallsInTests, count - reports.count))
  for index in 0..<count {
    let rides = index >= first && index - first < reports.count
    let report: Ride = rides ? reports[index - first] : ([], [], [])
    try await sendRelease(
      server, key: key, version: version, start: true, exits: report.exits,
      diagnostics: report.diagnostics, logged: report.logged,
      install: installs[index % installs.count], platform: platform)
  }
  try await waitForTheWorker(server)
}

/// A session of the release from as many installs as deploy one, whose release step never registered it, so it is none.
func launchesUnregistered(_ server: Server, key: String, version: String) async throws {
  for _ in 0..<liveInstallsInTests {
    try await sendRelease(server, key: key, version: version, start: true, install: UUID())
  }
}

/// The installs that deploy a registered release, as the server counts them.
let liveInstallsInTests = 3

func kill(pid: Int32) -> API.AndroidExit {
  exitRecord(reason: 3, importance: 100, pid: pid)
}

@Test func aRegisteredReleaseIsDeployedByThreeProductionInstalls() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    try await releaseStep(server, key: key, version: "1.0")
    for _ in 0..<2 {
      try await sendRelease(server, key: key, version: "1.0", install: UUID())
    }
    let debug = try makeBatch(environment: .debug, version: "1.0", build: "1.0")
    #expect(try await sendRecords(server, key: key, debug).status == 200)
    #expect(try deploys(server).isEmpty)
    try await sendRelease(server, key: key, version: "1.0", install: UUID())
    let rows = try deploys(server)
    #expect(rows.map(\.version) == ["1.0"])
    #expect(rows.map(\.verification.state) == ["watching"])
  }
}

@Test func theFirstDeployIsABaseline() async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await launches(
        server, key: key, version: "1.0", count: 4, exits: [javaCrash(pid: 1, message: "x")])
    }
    try await withServer(in: folder, clockOffsetSeconds: hourSeconds) { server in
      try await waitForJournal(server, #""msg":"serve: caught up""#)
      let rows = try deploys(server)
      #expect(rows.map(\.verification.verdict) == ["inconclusive"])
      #expect(rows.map(\.verification.reason) == ["baseline"])
      #expect(rows.map(\.findings) == [[]])
      #expect(rows.map(\.range.unknown) == ["baseline"])
    }
  }
}

/// Deploys 1.0 now with its launches, 2.0 an hour later with its, and answers the deploys two hours later.
func twoDeploys(first: (Int, [API.AndroidExit]), second: (Int, [API.AndroidExit])) async throws
  -> [StoredDeploy]
{
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await launches(server, key: key, version: "1.0", count: first.0, exits: first.1)
    }
    try await withServer(in: folder, clockOffsetSeconds: hourSeconds) { server in
      let key = try #require(try await keyOf(server))
      try await launches(server, key: key, version: "2.0", count: second.0, exits: second.1)
    }
    return try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      try await waitForJournal(server, #""msg":"serve: caught up""#)
      return try deploys(server)
    }
  }
}

/// What every test here that counts on one second, one minute or one hour of the server rests on.
@Test func aServersClockStandsStillUntilTheTestMovesIt() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let start = try server.clock.milliseconds()
    var receivedAt: [Int64?] = []
    for move in [0, 0, 1] as [Int64] {
      if move > 0 {
        try server.clock.advance(seconds: move)
      }
      try await sendRelease(server, key: key, version: "1.0", install: UUID())
      receivedAt.append(try lastBatchAt(server))
      try await Task.sleep(for: .milliseconds(1_100))
    }
    let second = start - start % 1_000
    #expect(receivedAt == [second, second, second + 1_000])
  }
}

/// When the server took shop's newest batch, in milliseconds since the epoch of a whole second, as RUNBOOK.md's query of
/// a project's last batch says it.
private func lastBatchAt(_ server: Server) throws -> Int64? {
  struct Project: Decodable {
    var lastBatch: String?

    enum CodingKeys: String, CodingKey { case lastBatch = "last_batch" }
  }
  let rows = try JSONDecoder().decode(
    [Project].self, from: try runbookRows(server, "AS last_batch", [])[0])
  return try rows.first?.lastBatch.map { shown in
    let time = try Date(shown.replacing(" ", with: "T") + "Z", strategy: .iso8601)
    return Int64(time.timeIntervalSince1970) * 1_000
  }
}

/// A slow machine, or a loaded one, sends a release's first launches in two of its own minutes. They are in one of the
/// server's, so 2.0 has the hundred sessions that decide it, and not the ninety-nine from its deploy's minute on.
@Test func aReleasesFirstLaunchesCountInItsWindowThoughTheMachinesMinuteEndsBetweenThem()
  async throws
{
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await launches(
        server, key: key, version: "1.0", count: 100, exits: (1...4).map { kill(pid: $0) })
    }
    // 57 s into a minute, so a clock that ran would end it between the launches
    let offset = hourSeconds + 57
    try await withServer(in: folder, clockOffsetSeconds: offset) { server in
      let key = try #require(try await keyOf(server))
      try await releaseStep(server, key: key, version: "2.0")
      try await sendRelease(server, key: key, version: "2.0", start: true, install: UUID())
      try await Task.sleep(for: .seconds(5))
      try await launches(server, key: key, version: "2.0", count: 99)
    }
    try await withServer(in: folder, clockOffsetSeconds: offset + hourSeconds) { server in
      try await waitForTheStartPasses(server)
      let rows = try deploys(server)
      #expect(rows.first?.version == "2.0")
      #expect(rows.first?.verification.verdict == "pass", "\(rows)")
    }
  }
}

/// The shop's newest ingest key, through the CLI.
func keyOf(_ server: Server) async throws -> String? {
  let run = try await server.run(["key", "list", "shop"])
  return run.stdout.split(separator: "\n").first?.split(separator: " ").first.map(String.init)
}

@Test func aNewCrashInTheReleaseIsNewError() async throws {
  let rows = try await twoDeploys(
    first: (4, []), second: (4, [javaCrash(pid: 1, message: "x", method: "save")]))
  let second = try #require(rows.first)
  #expect(second.version == "2.0")
  // found at its first event, while the release still waits for the sessions its verdict needs
  #expect(second.verification.state == "watching")
  #expect(second.findings == [1])
}

@Test func aRisingGroupIsErrorRate() async throws {
  let rows = try await twoDeploys(
    first: (100, [javaCrash(pid: 1, message: "x")] + (2...4).map { kill(pid: $0) }),
    second: (100, (1...10).map { javaCrash(pid: $0, message: "x") }))
  let second = try #require(rows.first)
  #expect(second.verification.verdict == "regressed")
  #expect(second.verification.regressions == [.init(rule: "errorRate", group: 1)])
  // the group crashed in the baseline, and the daily pass opened its untracked finding: the rise is logged there, as
  // a group has one finding to work on
  #expect(second.findings.isEmpty)
}

@Test func aDoubledCrashRateIsCrashRate() async throws {
  let rows = try await twoDeploys(
    first: (100, (1...4).map { kill(pid: $0) }), second: (100, (1...20).map { kill(pid: $0) }))
  let second = try #require(rows.first)
  #expect(second.verification.verdict == "regressed")
  #expect(second.verification.regressions == [.init(rule: "crashRate", group: nil)])
  #expect(second.findings.count == 1)
}

/// Deploys 1.0 now with four launches, then 2.0 an hour later by three installs each sending a batch, its launch's
/// first when `start`, and answers the deploys fifteen days on.
func deployAndWaitPastTheDeadline(start: Bool) async throws -> [StoredDeploy] {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await launches(server, key: key, version: "1.0", count: 4)
    }
    try await withServer(in: folder, clockOffsetSeconds: hourSeconds) { server in
      let key = try #require(try await keyOf(server))
      try await releaseStep(server, key: key, version: "2.0")
      for _ in 0..<3 {
        try await sendRelease(server, key: key, version: "2.0", start: start, install: UUID())
      }
    }
    return try await withServer(in: folder, clockOffsetSeconds: 15 * 24 * hourSeconds) { server in
      try await waitForJournal(server, #""msg":"serve: caught up""#)
      return try deploys(server)
    }
  }
}

@Test func aHaltedRolloutEndsInconclusive() async throws {
  let rows = try await deployAndWaitPastTheDeadline(start: true)
  #expect(rows.first?.verification.verdict == "inconclusive")
  #expect(rows.first?.verification.reason == "deadline")
  #expect(rows.first?.verification.unsymbolicated == nil)
}

@Test func aVerdictInconclusiveForTooFewSessionsStillNamesItsUnsymbolicatedErrors() async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await launches(server, key: key, version: "1.0", count: 4)
    }
    try await withServer(in: folder, clockOffsetSeconds: hourSeconds) { server in
      let key = try #require(try await keyOf(server))
      // three sessions are too few to decide on, and each crashed in a library whose file was never uploaded
      try await launches(
        server, key: key, version: "2.0", count: 3,
        exits: try (1...3).map { try nativeCrash(pid: $0) })
    }
    try await withServer(in: folder, clockOffsetSeconds: 15 * 24 * hourSeconds) { server in
      try await waitForJournal(server, #""msg":"serve: caught up""#)
      let rows = try deploys(server)
      let second = try #require(rows.first)
      #expect(second.verification.reason == "deadline")
      #expect(second.verification.unsymbolicated?.errors == 3)
    }
  }
}

@Test func noDataIsNeverAPass() async throws {
  let rows = try await deployAndWaitPastTheDeadline(start: false)
  #expect(rows.first?.verification.verdict == "inconclusive")
  #expect(rows.first?.verification.reason == "noData")
}

/// Three installs of a release nobody registered are what anyone can send who has a copy of the app: it is a deploy, and
/// the deploy before the next one, only from its registration on.
@Test func anAppsReleaseThatRanUnregisteredIsADeployFromItsRegistrationOn() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    func register(_ version: String, _ commits: [String]) async throws -> Int {
      try await server.send(
        .post, "/api/v1/releases?project=shop&service=android&version=\(version)&build=\(version)",
        headers: [(name: "Authorization", value: "Bearer \(ci)")],
        body: Data(commits.joined(separator: "\r\n").utf8)
      ).status
    }
    #expect(
      try await register(
        "1.0",
        [
          c3, c2,
          c1,
        ]) == 200)
    try await launches(server, key: key, version: "1.0", count: 3)
    let agent = try await createToken(server, "daily-agent")
    try await launchesUnregistered(server, key: key, version: "2.0")
    #expect(try deploys(server).map(\.version) == ["1.0"])
    let standing = try await status(server, token: agent).standing
    #expect(standing.map(\.line) == ["unregistered", "setupGap"])
    #expect(standing.first?.names == "2.0 (2.0)")
    #expect(
      standing.first?.words.contains("/api/v1/releases?project=shop&service=android&") == true)
    #expect(
      try await register(
        "2.0",
        [
          c5, c4,
          c3,
        ]) == 200)
    let rows = try deploys(server)
    #expect(
      rows.map(\.range.commits) == [
        [c5, c4],
        nil,
      ])
    #expect(rows.map(\.range.unknown) == [nil, "baseline"])
    #expect(rows.map(\.version) == ["2.0", "1.0"])
    let journal = try server.journal().filter { $0.contains(#""msg":"releases: registered""#) }
    let isDeployed = journal.map { $0.contains(#""deploy":2"#) }
    #expect(isDeployed == [false, true], "\(journal)")
    #expect(try await status(server, token: agent).standing.isEmpty)
  }
}
