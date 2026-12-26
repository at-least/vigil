import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

// What serve does by its clock: the sweep, a failed read's next try, and what it tells systemd.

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
      #expect(try await sendAppBatch(server, key: key, appBatch([])).status == 200)
      let last = try stored(server, "SELECT max(received_at) / 1000 FROM batches")
      receivedAt.append(last.first.flatMap { Int64($0) })
      try await Task.sleep(for: .milliseconds(1_100))
    }
    let second = start - start % 1_000
    #expect(receivedAt == [second, second, second + 1_000])
  }
}

@Test func theSweepDeletesAReportPastRetention() async throws {
  try await withFolder { folder in
    func sendCrashAndRun(_ server: Server, key: String, pid: Int32) async throws {
      let batch = try appBatch([appRun(), appExit(javaCrash(pid: pid, message: "x"))])
      #expect(try await sendAppBatch(server, key: key, batch).status == 200)
      try await waitForTheWorker(server)
    }
    let (key, agent) = try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await sendCrashAndRun(server, key: key, pid: 1)
      return (key, try await createToken(server, "daily-agent"))
    }
    let first = try await withServer(in: folder, clockOffsetSeconds: daySeconds) { server in
      try await sendCrashAndRun(server, key: key, pid: 2)
      return try blobFiles(server)
    }
    // the two reports' bodies; the runs are rows
    #expect(first.count == 2)
    try await withServer(in: folder, clockOffsetSeconds: 31 * daySeconds) { server in
      try await waitForTheStartPasses(server)
      let gone = try await server.run(
        ["report", "--id", "1"], environment: ["VIGIL_TOKEN=\(agent)"])
      #expect(try errors(Data(gone.stdout.utf8)).map(\.code) == ["NOT_FOUND"])
      #expect(try await answeredReport(server, token: agent, 2).isRead)
      // the first day's report body went with its day's directory, the runs with their
      // rows, which are of the first day both, and a batch's id is kept for less
      let left = try blobFiles(server)
      #expect(left.count == 1)
      #expect(Set(left).isSubset(of: Set(first)))
      let sweeps = try server.journal().filter { $0.contains(#""msg":"sweep""#) }
      let sweep = try #require(sweeps.first)
      for deleted in [
        #""reports":1"#, #""runs":2"#, #""batches":2"#, #""days":1"#,
      ] {
        #expect(sweep.contains(deleted), "\(sweep)")
      }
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
        try await sendAppBatch(server, key: key, appBatch([appExit(try nativeCrash(pid: 7))]))
          .status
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

/// Waits until serve told systemd `state` `count` times. Its listener says READY=1 and its ticks WATCHDOG=1, beside each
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
/// sweep wait in its midst, where no tick feeds it, as a tick does so only once its sweep has ended.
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
