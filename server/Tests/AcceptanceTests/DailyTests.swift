import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

let daySeconds: Int64 = 86_400

/// The findings the work list holds, its setup items left out.
func listedFindings(_ server: Server, token: String) async throws -> [ListedWork] {
  try await work(server, token: token).filter { $0.kind == .finding }
}

/// `count` exit records of the group crashing in `method`, each of a process of its own: the pids from `firstPid` up.
func crashes(_ count: Int, method: String = "save", firstPid: Int32 = 1) -> [API.AndroidExit] {
  (0..<count).map { javaCrash(pid: firstPid + Int32($0), message: "x", method: method) }
}

/// In `folder`: shop deploys 1.0 now, a baseline, with one crash of each of `methods`' groups, in that order; answers
/// the agent's token. No daily pass has seen the groups yet: a server's daily pass runs at its start.
func baselineCrashes(_ folder: URL, methods: [String]) async throws -> String {
  try await withServer(in: folder) { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await launches(
      server, key: key, version: "1.0", count: 4,
      exits: methods.enumerated().map { crashes(1, method: $1, firstPid: Int32(100 * $0))[0] })
    return agent
  }
}

@Test func aGroupNoFindingNamedOpensOneOnTheDailyPass() async throws {
  try await withFolder { folder in
    let agent = try await baselineCrashes(folder, methods: ["save"])
    // one crash of one install, a few hours old: no age, install or event count is waited for
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      try await waitForTheStartPasses(server)
      let rows = try await listedFindings(server, token: agent)
      #expect(rows.map(\.rule) == ["untracked"])
      #expect(try await groupsOf(server, token: agent, rows) == ["1:1"])
      let opened = try server.journal().filter { $0.contains(#""msg":"untracked""#) }
      #expect(!opened.isEmpty)
    }
  }
}

/// What a pass committed is journaled whatever ends it after that: a day of bodies that cannot be deleted stops the pass
/// once its finding is opened, its rows are swept and the day before is deleted, and no later pass does those again.
@Test func whatADailyPassDidIsJournaledThoughItStopsAfterIt() async throws {
  try await withFolder { folder in
    let agent = try await baselineCrashes(folder, methods: ["save"])
    let files = FileManager.default
    let days = folder.appending(path: "blobs/reports/1/2020/01")
    for day in ["01", "02"] {
      try files.createDirectory(
        at: days.appending(path: "\(day)/10"), withIntermediateDirectories: true)
    }
    try Data().write(to: days.appending(path: "02/10/body"))
    let held = days.appending(path: "02/10").path
    try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: held)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: held) }
    // an end of a run that nothing is left of
    try command([
      "sqlite3", "-bail", folder.appending(path: "vigil.db").path,
      """
      INSERT INTO run_names (id, service_id, name, kind, counts)
      SELECT 1, id, 'checkout', 'app', 1 FROM services LIMIT 1;
      INSERT INTO run_ends (name_id, part, outcome, word, counts) VALUES (1, '', 'failed', '', 1);
      """,
    ])
    func lines(_ server: Server) throws -> [String] {
      try server.journal().compactMap { line in
        ["untracked", "sweep", "daily: stopped"].first { line.contains(#""msg":"\#($0)""#) }
      }
    }
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      try await waitForTheStartPasses(server)
      #expect(try lines(server) == ["untracked", "sweep", "daily: stopped"])
      let sweep = try server.journal().first { $0.contains(#""msg":"sweep""#) }
      for said in [#""days":1,"#, #""pages":1,"#, #""run_ends":1,"#] {
        #expect(sweep?.contains(said) == true, "\(said) in \(sweep ?? "-")")
      }
      #expect(try await listedFindings(server, token: agent).map(\.rule) == ["untracked"])
    }
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: held)
    try await withServer(in: folder, clockOffsetSeconds: 3 * hourSeconds) { server in
      try await waitForTheStartPasses(server)
      #expect(try lines(server) == ["sweep"])
      #expect(!files.fileExists(atPath: days.path))
    }
  }
}

/// The same of the looks: one that neither looks nor is put off ends the pass, and the verdict committed before it has
/// its line. The one that ends it is not journaled as `verify: failed`, whose deploy is looked at again an hour later: as
/// no next look of it is written, its deploy is due still, and the next tick looks again.
@Test func aVerdictIsJournaledThoughALaterLookEndsThePass() async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      for (index, slug) in ["shop", "till"].enumerated() {
        try await launches(
          server, key: try await createProject(server, slug), version: "1.\(index)", count: 4)
      }
      // no look of the second deploy can write what it found, nor when to look next
      try command([
        "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path,
        """
        CREATE TRIGGER decided BEFORE UPDATE ON deploys
        WHEN OLD.id = 2 AND json_extract(NEW.verification, '$.watching') IS NULL
        BEGIN SELECT RAISE(ABORT, 'no verdict is written'); END;
        CREATE TRIGGER put_off BEFORE UPDATE ON deploys
        WHEN OLD.id = 2 AND json_extract(NEW.verification, '$.watching') IS NOT NULL
        BEGIN SELECT RAISE(ABORT, 'no next look is written'); END
        """,
      ])
    }
    // past the time an app's deploy is decided by whatever it had
    try await withServer(in: folder, clockOffsetSeconds: 15 * daySeconds) { server in
      try await waitForTheStartPasses(server)
      let lines = try server.journal().compactMap { line in
        ["verdict", "verify: failed", "verify: stopped", "verify: pass"].first {
          line.contains(#""msg":"\#($0)""#)
        }
      }
      #expect(lines.first == "verdict", "\(lines)")
      let rest = Set(lines.dropFirst())
      #expect(rest == ["verify: stopped"], "\(lines)")
      // a pass that stops so each second names the deploy that stops it, and why
      let first = try server.journal().first { $0.contains(#""msg":"verify: stopped""#) }
      let stopped = try #require(first)
      for part in ["deploy 2: ", "no verdict is written", "no next look is written"] {
        #expect(stopped.contains(part), "\(part): \(stopped)")
      }
    }
  }
}

@Test func untrackedKeepsThreeOpenPerProject() async throws {
  try await withFolder { folder in
    let agent = try await baselineCrashes(folder, methods: ["a", "b", "c", "d"])
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      try await waitForTheStartPasses(server)
      let rows = try await listedFindings(server, token: agent)
      #expect(try await groupsOf(server, token: agent, rows) == ["1:1", "2:2", "3:3"])
      let dismissed = try await verb(
        server, token: agent, ["dismiss", "--id", "2", "--reason", "a tester's device"])
      #expect(dismissed.end == .exited(0))
    }
    try await withServer(in: folder, clockOffsetSeconds: 3 * hourSeconds) { server in
      try await waitForTheStartPasses(server)
      let rows = try await listedFindings(server, token: agent)
      #expect(try await groupsOf(server, token: agent, rows) == ["1:1", "3:3", "4:4"])
    }
  }
}

/// A baseline's verdict opens nothing, so its watching holds no group back: half an hour after the project's first
/// deploy, before that deploy's first look, the daily pass opens a finding of the crash it brought.
@Test func aBaselinesGroupsOpenUntrackedFindingsWithoutWaitingForItsVerdict() async throws {
  try await withFolder { folder in
    let agent = try await baselineCrashes(folder, methods: ["save"])
    try await withServer(in: folder, clockOffsetSeconds: hourSeconds / 2) { server in
      try await waitForTheStartPasses(server)
      let rows = try await listedFindings(server, token: agent)
      #expect(rows.map(\.rule) == ["untracked"])
      #expect(try await groupsOf(server, token: agent, rows) == ["1:1"])
    }
  }
}

/// A group with an event in a release whose deploy, no baseline, still watches waits for that verdict, which judges
/// it: its new_error, with the deploy's suspect commits, is the finding that names it.
@Test func anUntrackedGroupWaitsWhileANonBaselineDeployWatchesIt() async throws {
  try await withFolder { folder in
    let agent = try await baselineCrashes(folder, methods: [])
    try await withServer(in: folder, clockOffsetSeconds: hourSeconds) { server in
      let key = try #require(try await keyOf(server))
      try await launches(
        server, key: key, version: "2.0", count: 4, exits: crashes(1, method: "save", firstPid: 500)
      )
    }
    // 2.0's deploy has not looked yet: its first look is an hour after it
    try await withServer(in: folder, clockOffsetSeconds: hourSeconds + hourSeconds / 2) {
      server in
      try await waitForTheStartPasses(server)
      #expect(try await listedFindings(server, token: agent).isEmpty)
    }
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds + 60) { server in
      try await waitForTheStartPasses(server)
      #expect(try await listedFindings(server, token: agent).map(\.rule) == ["newError"])
    }
  }
}

/// In `folder`: shop deploys 1.0 now and 2.0 an hour later bringing a new crash, whose new_error is finding 1 at two
/// hours; answers the agent's token.
func findingOne(_ folder: URL) async throws -> String {
  let (key, agent) = try await withServer(in: folder) { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await launches(server, key: key, version: "1.0", count: 4)
    return (key, agent)
  }
  try await withServer(in: folder, clockOffsetSeconds: hourSeconds) { server in
    try await launches(server, key: key, version: "2.0", count: 4, exits: [crashG(1)])
  }
  try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
    try await waitForTheStartPasses(server)
    let rows = try await listedFindings(server, token: agent)
    guard rows.map(\.id) == ["1"] else {
      throw HarnessError(description: "finding 1 is not the only work: \(rows.map(\.id))")
    }
  }
  return agent
}

@Test func aFixNoDeploySettledIsAStatusLineSayingWhy() async throws {
  try await withFolder { folder in
    let agent = try await findingOne(folder)
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      let fixed = try await verb(server, token: agent, ["fix", "--id", "1", "--commit", c9])
      #expect(fixed.end == .exited(0))
    }
    try await withServer(in: folder, clockOffsetSeconds: 6 * daySeconds + 2 * hourSeconds) {
      server in
      let unsettled = try await unsettledFixes(server, token: agent)
      #expect(unsettled.isEmpty)
    }
    try await withServer(in: folder, clockOffsetSeconds: 7 * daySeconds + 3 * hourSeconds) {
      server in
      let unsettled = try await unsettledFixes(server, token: agent)
      #expect(unsettled.map(\.project) == ["shop"])
      let words = try #require(unsettled.first?.words)
      #expect(words.hasPrefix("finding 1, declared fixed by \(c9.prefix(12)) at "), "\(words)")
      // no deploy's release holds the commit: the question is whether it shipped
      #expect(words.contains("Was it merged and released?"), "\(words)")
      // it stays work of no one's: the work list lists open findings alone
      let listed = try await listedFindings(server, token: agent)
      #expect(listed.isEmpty)
    }
  }
}

@Test func theSweepDeletesAReportPastRetention() async throws {
  try await withFolder { folder in
    func sendCrashWithLines(_ server: Server, key: String, pid: Int32) async throws {
      let batch = try makeBatch(
        logs: [log(runStartMilliseconds, .error, "checkout failed")],
        operations: [operation(span: Int(pid))], exits: [javaCrash(pid: pid, message: "x")])
      #expect(try await sendRecords(server, key: key, batch).status == 200)
      try await waitForTheWorker(server)
    }
    let (key, agent) = try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await sendCrashWithLines(server, key: key, pid: 1)
      return (key, try await createToken(server, "daily-agent"))
    }
    let first = try await withServer(in: folder, clockOffsetSeconds: daySeconds) { server in
      try await sendCrashWithLines(server, key: key, pid: 2)
      return try blobFiles(server)
    }
    // the two reports' bodies; the lines are rows
    #expect(first.count == 2)
    try await withServer(in: folder, clockOffsetSeconds: 31 * daySeconds) { server in
      try await waitForTheStartPasses(server)
      let gone = try await server.run(
        ["report", "--id", "1"], environment: ["VIGIL_TOKEN=\(agent)"])
      #expect(try errors(Data(gone.stdout.utf8)).map(\.code) == ["NOT_FOUND"])
      #expect(try await answeredReport(server, token: agent, 2).isRead)
      // the first day's report body went with its day's directory, its operation and lines with their rows
      let left = try blobFiles(server)
      #expect(left.count == 1)
      #expect(Set(left).isSubset(of: Set(first)))
      let sweeps = try server.journal().filter { $0.contains(#""msg":"sweep""#) }
      let sweep = try #require(sweeps.first)
      for deleted in [
        #""reports":1"#, #""operations":1"#, #""lines":1"#, #""batches":1"#, #""days":1"#,
      ] {
        #expect(sweep.contains(deleted), "\(sweep)")
      }
    }
  }
}

@Test func theSweepKeepsWhatAVerificationReads() async throws {
  try await withFolder { folder in
    let key = try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await launches(server, key: key, version: "1.0", count: 100)
      return key
    }
    try await withServer(in: folder, clockOffsetSeconds: daySeconds) { server in
      try await launches(server, key: key, version: "2.0", count: 4)
    }
    // 2.0 waited out its deadline while serve was stopped: the start's sweep runs before its look, which reads the
    // window before its deploy, 33 days back
    try await withServer(in: folder, clockOffsetSeconds: 33 * daySeconds) { server in
      try await waitForTheStartPasses(server)
      let verdicts = try server.journal().filter { $0.contains(#""msg":"verdict""#) }
      #expect(verdicts.count == 1)
      #expect(verdicts.first?.contains(#""before_sessions_sampled":100"#) == true, "\(verdicts)")
      #expect(verdicts.first?.contains(#""reason":"deadline""#) == true, "\(verdicts)")
    }
  }
}

@Test func aDeployIsLookedAtWhileServeRuns() async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await launches(server, key: key, version: "1.0", count: 3)
    }
    // the deploy's first look is an hour after it, which comes while serve runs
    try await withServer(in: folder, clockOffsetSeconds: hourSeconds - 1) { server in
      try await waitForTheStartPasses(server)
      let verdicts = try server.journal().filter { $0.contains(#""msg":"verdict""#) }
      #expect(verdicts.isEmpty, "\(verdicts)")
      try server.clock.advance(seconds: 1)
      try await waitForJournal(server, #""msg":"verdict""#)
    }
  }
}

@Test func aFailedReadIsReadAgainAMinuteLaterWhileServeRuns() async throws {
  try await withFolder { folder in
    let agent = try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      #expect(
        try await uploadSymbolFile(
          server, ci: ci, project: "shop", fixture("symbolicate/libcrasher.so")
        ).status == 200)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o000], ofItemAtPath: try theSymbolFile(in: folder).path)
      #expect(
        try await sendRecords(server, key: key, makeBatch(exits: [try nativeCrash(pid: 7)])).status
          == 200)
      try await waitForJournal(server, #""msg":"worker: failed""#)
      return try await createToken(server, "daily-agent")
    }
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o644], ofItemAtPath: try theSymbolFile(in: folder).path)
    // the read is due again a minute after it failed, which comes while serve runs
    try await withServer(in: folder, clockOffsetSeconds: 59) { server in
      try await waitForTheStartPasses(server)
      let failed = try await answeredReport(server, token: agent, 1)
      #expect(
        failed.answer.head.contains(" of its release could not be read 1 times"),
        "\(failed.answer.head)")
      try server.clock.advance(seconds: 1)
      try await waitForJournal(server, #""msg":"worker: symbolicated""#)
      #expect(try await answeredReport(server, token: agent, 1).isRead)
    }
  }
}

/// Waits until serve told systemd `state` `count` times. Its listener says READY=1 and its passes WATCHDOG=1, beside each
/// other and so in either order: one that was told says nothing of the other.
private func waitForState(_ notify: FakeNotifySocket, _ state: String, count: Int) async throws {
  guard try await becomesTrue({ notify.taken.count { $0 == state } >= count }) else {
    throw HarnessError(
      description:
        "serve told systemd \(notify.taken), not \(count) \(state), \(waitedBeforeGivingUp) long")
  }
}

@Test func serveTellsSystemdItIsReadyAndFeedsTheWatchdog() async throws {
  try await withFolder { folder in
    try await withFakeNotifySocket(in: folder) { notify in
      try await withServer(in: folder, environment: ["NOTIFY_SOCKET=\(notify.path)"]) { _ in
        try await waitForState(notify, "READY=1", count: 1)
        try await waitForState(notify, "WATCHDOG=1", count: 2)
      }
    }
  }
}

/// A sweep may take longer than the watchdog's time, as after a long stop: serve feeds it after each page. The lever has the
/// sweep wait in its midst, where no tick feeds it, as a tick does so only once its passes have ended.
@Test func eachPageOfTheSweepFeedsTheWatchdog() async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      _ = try await createProject(server, "shop")
      _ = try command([
        "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path,
        """
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 60000)
        INSERT INTO batches (project_id, batch_id, received_at, is_timed) SELECT 1, i, i, 0 FROM n
        """,
      ])
    }
    let lever = lever(in: folder)
    let freeWrites = 10
    try Data("held \(freeWrites)".utf8).write(to: lever.file)
    try await withFakeNotifySocket(in: folder) { notify in
      let settings = ["NOTIFY_SOCKET=\(notify.path)", lever.setting]
      try await withServer(in: folder, environment: settings) { server in
        // the free writes are pages, but for one that the worker may have made
        try await waitForState(notify, "WATCHDOG=1", count: freeWrites - 1)
        let hasSwept = try server.journal().contains { $0.contains(#""msg":"sweep""#) }
        #expect(!hasSwept, "the sweep ended, so ticks may have fed as many")
        try FileManager.default.removeItem(at: lever.file)
        try await waitForTheStartPasses(server)
        let line = try server.journal().first { $0.contains(#""msg":"sweep""#) }
        let sweep = try JSONDecoder().decode(SweepLine.self, from: Data(try #require(line).utf8))
        #expect(sweep.batches == 60_000)
        #expect(sweep.pages > freeWrites)
        #expect(sweep.longestStep > 0)
        #expect(sweep.duration >= sweep.longestStep)
      }
    }
  }
}

/// What a test reads of the journal's line.
private struct SweepLine: Decodable {
  var batches: Int
  var pages: Int
  var duration: Int
  var longestStep: Int

  enum CodingKeys: String, CodingKey {
    case batches, pages
    case duration = "duration_ms"
    case longestStep = "longest_step_ms"
  }
}

@Test func aNotifySocketThatTakesNothingIsJournaledWithItsNameAndWhy() async throws {
  try await withFolder { folder in
    let absent = folder.appending(path: "absent").path
    try await withServer(in: folder, environment: ["NOTIFY_SOCKET=\(absent)"]) { server in
      for state in ["READY=1", "WATCHDOG=1"] {
        let words = #""state":"\#(state)""#
        try await waitForJournal(server, words)
        let line = try server.journal().first { $0.contains(words) }
        let said = try #require(line)
        #expect(said.contains(#""msg":"systemd: notify failed""#), "\(said)")
        #expect(said.contains("No such file or directory"), "\(said)")
        // JSON may write "/" as "\/"
        #expect(said.replacingOccurrences(of: "\\/", with: "/").contains(absent), "\(said)")
      }
    }
  }
}

/// The status tool's lines of the fixes no deploy settled.
func unsettledFixes(_ server: Server, token: String) async throws -> [StatusLine] {
  try await status(server, token: token).standing.filter { $0.line == "unsettledFix" }
}

/// The findings whose fixes no deploy settled, by the status tool.
func unsettledFindings(_ server: Server, _ credentials: Credentials) async throws -> [String] {
  try await unsettledFixes(server, token: await credentials.agent).compactMap {
    $0.words.split(separator: ",").first.map { String($0.dropFirst("finding ".count)) }
  }
}

@Test func aFixADeployBroughtButCouldNotSettleIsAStatusLine() async throws {
  let credentials = Credentials()
  var asked: [[String]] = []
  try await timeline(
    findingOneOfTwo(credentials) { server in
      try await must(server, token: await credentials.agent, ["fix", "--id", "1", "--commit", c9])
      try await registerRelease(server, ci: await credentials.ci, "3.0", [c9, c2])
      // fewer than minSessions: 3.0 holds c9 and decides at its deadline without settling it
      try await launches(server, key: await credentials.key, version: "3.0", count: 60)
    } + [
      (
        8 * daySeconds,
        { server in
          // 3.0 still watches, and may yet settle the fix
          asked.append(try await unsettledFindings(server, credentials))
        }
      ),
      (
        16 * daySeconds,
        { server in asked.append(try await unsettledFindings(server, credentials)) }
      ),
    ])
  #expect(asked == [[], ["1"]], "\(asked)")
}

@Test func aFixRegisteredAfterItsDeploysVerdictIsAStatusLine() async throws {
  let credentials = Credentials()
  var asked: [String] = []
  try await timeline(
    findingOneOfTwo(credentials) { server in
      try await must(server, token: await credentials.agent, ["fix", "--id", "1", "--commit", c9])
      // 3.0's registration names other commits than c9 until its verdict, so that judges no fix by c9
      try await launches(server, key: await credentials.key, version: "3.0", count: 110)
    } + [
      (
        3 * hourSeconds,
        { server in
          try await registerRelease(server, ci: await credentials.ci, "3.0", [c9, c2])
        }
      ),
      (9 * daySeconds, { server in asked = try await unsettledFindings(server, credentials) }),
    ])
  #expect(asked == ["1"], "\(asked)")
}

@Test func aStaleFixSaysWhichDeploysHeldItAndWhyNoneSettledIt() async throws {
  let credentials = Credentials()
  try await withFolder { folder in
    let steps =
      findingOneOfTwo(credentials) { server in
        try await must(
          server, token: await credentials.agent, ["fix", "--id", "1", "--commit", c9])
        // 3.0 and 4.0 hold c9 and have the sessions, but a library whose file was never uploaded crashes in each
        try await registerRelease(server, ci: await credentials.ci, "3.0", [c9, c2])
        try await launches(
          server, key: await credentials.key, version: "3.0", count: 110,
          exits: [try nativeCrash(pid: 7)])
      } + [
        (
          3 * hourSeconds,
          { server in
            try await registerRelease(server, ci: await credentials.ci, "4.0", [ca, c9])
            try await launches(
              server, key: await credentials.key, version: "4.0", count: 110,
              exits: [try nativeCrash(pid: 8)])
          }
        ),
        (4 * hourSeconds, { _ in }),
      ]
    for (offset, step) in steps {
      try await withServer(in: folder, clockOffsetSeconds: offset) { server in
        try await waitForTheStartPasses(server)
        try await step(server)
      }
    }
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds + 8 * daySeconds) {
      server in
      try await waitForTheStartPasses(server)
      let lines = try await unsettledFixes(server, token: await credentials.agent)
      let line = try #require(lines.first?.words)
      let brief = try await brief(server, token: await credentials.agent, "1")
      let held =
        "Deploys 3 and 4 held the commit, but their windows held unsymbolicated errors (a symbol file was "
        + "missing or could not be read, or the error came when the project's day stored counts alone, when no symbol file "
        + "is read, or had made its 1000 new groups), any of which may be the error it fixed: vigil brief --id setup-shop "
        + "lists what the release steps left out."
      for (surface, text) in [("the status tool", line), ("the brief", brief)] {
        #expect(text.contains(held), "\(surface): \(text)")
        #expect(!text.contains("Was it merged and released?"), "\(surface): \(text)")
      }
      #expect(
        brief.contains(
          "```untrusted\ndeploy 3: \"3.0\" (\"3.0\")\ndeploy 4: \"4.0\" (\"4.0\")\n```\n"),
        "\(brief)")
    }
  }
}
