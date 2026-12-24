import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

func exitRecord(
  reason: Int32, importance: Int32 = 100, pid: Int32, trace: Data? = nil,
  javaStackTrace: String? = nil
) -> API.AndroidExit {
  API.AndroidExit(
    reason: Int(reason), status: 0, importance: Int(importance), pssKB: 0, rssKB: 0,
    at: at(runStartMilliseconds - 60_000 - Int64(pid)), processName: "app.vigil.e2e", pid: Int(pid),
    traceBase64: trace?.base64EncodedString(), javaStackTrace: javaStackTrace)
}

func javaCrash(pid: Int32, message: String, method: String = "load") -> API.AndroidExit {
  exitRecord(
    reason: 4, pid: pid,
    javaStackTrace: """
      java.lang.IllegalStateException: \(message)
      \tat app.shop.Cart.\(method)(Cart.kt:8)
      \tat app.shop.Main.onCreate(Main.kt:20)

      """)
}

/// Sends each exit record, then each MetricKit diagnostic, in a batch of its own from one production install, and
/// waits for the worker.
func send(
  _ server: Server, key: String, _ exits: [API.AndroidExit] = [], diagnostics: [String] = [],
  install: UUID = UUID()
) async throws {
  let batches =
    try exits.map { try makeBatch(exits: [$0], install: install) }
    + diagnostics.map { try makeBatch(diagnostics: [$0], install: install) }
  for batch in batches {
    let response = try await sendRecords(server, key: key, batch)
    guard response.status == 200 else {
      throw HarnessError(description: "a batch: \(response.status)")
    }
  }
  try await waitForTheWorker(server)
}

@Test func aLaunchIsOneSessionWhateverItsBatches() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let install = UUID()
    let line = log(runStartMilliseconds, .info, "x")
    for start in [true, false, false] {
      #expect(
        try await sendRecords(
          server, key: key, makeBatch(start: start, logs: [line], install: install)
        ).status == 200)
    }
    #expect(try sessions(server) == (1, 0))
  }
}

@Test func aBatchSentAgainCountsItsSessionOnce() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let batch = try makeBatch(start: true)
    #expect(try await sendRecords(server, key: key, batch).status == 200)
    #expect(try await sendRecords(server, key: key, batch).status == 200)
    #expect(try sessions(server) == (1, 0))
  }
}

@Test func aLaunchOfAnotherEnvironmentThanProductionCountsNothingAndKeepsNoBody() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    // a debug build's, and a word this server does not know, whose batch is stored all the same
    for environment in [API.Environment.debug, API.Environment(rawValue: "a later SDK's word")] {
      let batch = try makeBatch(
        start: true, exits: [javaCrash(pid: 1, message: "x")], environment: environment)
      #expect(try await sendRecords(server, key: key, batch).status == 200)
    }
    try await waitForTheWorker(server)
    #expect(try sessions(server) == (0, 0))
    #expect(try await groups(server, token: token) == [])
    for id in [Int64(1), 2] {
      #expect(try await answeredReport(server, token: token, id).outcome == "crash")
    }
    // the worker deletes a body after its transaction, then writes its line
    try await waitForJournal(server, #""msg":"worker: symbolicated""#, count: 2)
    let bodies = try blobFiles(server).filter { $0.hasPrefix("reports/") }
    #expect(bodies.isEmpty, "\(bodies)")
  }
}

@Test func anANRIsAHangGroupedByItsMainThread() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    let ci = try await createToken(server, "release-step", scope: "ci")
    // the dump's frame in the app's code carries its build's map id
    #expect(
      try await uploadSymbolFile(server, ci: ci, project: "shop", cartMapping(anrMapID)).status
        == 200)
    let dump = try fixture("android/anr.txt")
    let elsewhere = Data(
      String(decoding: dump, as: UTF8.self).replacingOccurrences(
        of: "at java.lang.Thread.sleep(Native method)", with: "at app.shop.Cart.wait(Cart.kt:3)"
      ).utf8)
    #expect(elsewhere != dump)
    try await send(
      server, key: key,
      [
        exitRecord(reason: 6, pid: 1, trace: dump), exitRecord(reason: 10, pid: 2, trace: dump),
        exitRecord(reason: 6, pid: 3, trace: elsewhere),
      ])
    let groups = try await groups(server, token: token)
    #expect(groups.map(\.events) == [2, 1])
    let others = groups.filter {
      !$0.title.hasPrefix("ANR: Input dispatching timed out")
    }
    #expect(others.isEmpty, "\(groups)")
    #expect(try sessions(server) == (0, 3))
  }
}

@Test func aVisibleKillIsACrashedSessionAndNoGroup() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    try await send(
      server, key: key,
      [
        exitRecord(reason: 3, importance: 100, pid: 1),
        exitRecord(reason: 3, importance: 400, pid: 2),
        exitRecord(reason: 10, importance: 100, pid: 3),
      ])
    #expect(try sessions(server) == (0, 1))
    #expect(try await groups(server, token: token) == [])
  }
}

@Test func reportsPastTheKeptOnesAreStillCounted() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    try await send(
      server, key: key, (1...5).map { javaCrash(pid: $0, message: "cart \($0) is empty") })
    let groups = try await groups(server, token: token)
    #expect(groups.map(\.events) == [5])
    #expect(groups.map(\.seen) == ["1"])
    let group = try #require(groups.first?.id)
    #expect(groups.map(\.outcome) == ["crash"])
    let listed = try await reports(server, token: token, group: group).records("reports")
    #expect(try listed.values("report") == ["5", "4", "3", "2", "1"])
    #expect(try listed.values("body") == ["gone", "gone", "kept", "kept", "kept"])
    try await waitForJournal(server, #""msg":"worker: symbolicated""#, count: 5)
    let bodies = try blobFiles(server).filter { $0.hasPrefix("reports/") }
    #expect(bodies.count == 3)
    #expect(try sessions(server) == (0, 5))
  }
}

@Test func anExitRecordWithAJavaStackIsACrashGroupedByIt() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    try await send(
      server, key: key,
      [
        javaCrash(pid: 1, message: "cart 1 is empty"),
        // killed for memory while its crash dialog showed: still the crash its stack says
        exitRecord(
          reason: 3, importance: 400, pid: 2,
          javaStackTrace:
            "java.lang.IllegalStateException: cart 2 is empty\n\tat app.shop.Cart.load(Cart.kt:9)\n"
            + "\tat app.shop.Main.onCreate(Main.kt:20)\n"),
        javaCrash(pid: 3, message: "cart 3 is empty", method: "save"),
      ])
    let groups = try await groups(server, token: token)
    #expect(groups.map(\.events) == [2, 1])
    #expect(
      groups.map(\.title) == [
        "java.lang.IllegalStateException: cart 1 is empty",
        "java.lang.IllegalStateException: cart 3 is empty",
      ])
    #expect(try sessions(server) == (0, 3))
  }
}

@Test func aQuestionSaysNoDataAndRefusesWhatIsNotKept() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    try await send(server, key: key, [javaCrash(pid: 1, message: "x")])
    let group = try #require(try await groups(server, token: token).first?.id)
    let longAgo = shownTime(runStartMilliseconds - 40 * 86_400_000)
    let hourAgo = shownTime(runStartMilliseconds - 7_200_000)
    let ofShop = ["--project", "shop", "--service", "android"]
    for question in [
      ["groups"] + ofShop, ["groups"] + ofShop + ["--group", String(group)],
      ["operations"] + ofShop, ["logs"] + ofShop,
    ] {
      let quiet = try await lines(
        server, token: token, question + ["--from", hourAgo, "--to", hourAgo])
      #expect(quiet.head.contains(noData), "\(question): \(quiet.head)")
      let rows = quiet.tables.filter { $0.name != "group" }
      #expect(rows.isEmpty, "\(question)")
      let old = try await server.run(
        question + ["--from", longAgo, "--to", longAgo], environment: ["VIGIL_TOKEN=\(token)"])
      if question[0] == "logs" {
        // a line's time is its instance's, whose clock may be that far behind
        let read = try Lines(old.stdout)
        #expect(read.head.contains(noData), "\(read.head)")
        #expect(read.head.contains("; a line is kept 30 days from its arrival, "), "\(read.head)")
        #expect(!read.head.contains("partial: "), "\(read.head)")
        continue
      }
      #expect(old.end == .exited(2), "\(question)")
      #expect(try errors(Data(old.stdout.utf8)).map(\.code) == ["PARAMETER_ERROR.OUT_OF_RETENTION"])
    }
    let trace = try await lines(
      server, token: token,
      ["trace", "--project", "shop", "--id", String(repeating: "0a", count: 16)])
    #expect(trace.head.contains(noData), "\(trace.head)")
    #expect(trace.tables.isEmpty)
    for unknown in [
      ["groups"] + ofShop + ["--group", "99"], ["operations"] + ofShop + ["--name", "checkout"],
      ["report", "--id", "99"], ["groups", "--project", "shop", "--service", "ios"],
      ["trace", "--project", "nosuch", "--id", String(repeating: "0a", count: 16)],
    ] {
      let other = try await server.run(unknown, environment: ["VIGIL_TOKEN=\(token)"])
      #expect(try errors(Data(other.stdout.utf8)).map(\.code) == ["NOT_FOUND"], "\(unknown)")
    }
  }
}

/// An answer with every time left out, which differs between runs.
func timeless(_ text: String) -> String {
  text.replacing(/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z/, with: "<time>")
}

@Test func answersAndRowIdsAreTheSameInTwoProcesses() async throws {
  var answers: [[String]] = []
  for _ in 0..<2 {
    answers.append(
      try await withServer { server in
        let key = try await createProject(server, "shop")
        let token = try await createToken(server, "daily-agent")
        let install = try #require(UUID(uuidString: "0F8E2D4C-1B6A-4E7F-9C3D-2A5B8E1F6C70"))
        try await send(
          server, key: key,
          [
            javaCrash(pid: 1, message: "a"), javaCrash(pid: 2, message: "b", method: "save"),
            exitRecord(reason: 6, pid: 3, trace: try fixture("android/anr.txt")),
            javaCrash(pid: 4, message: "c"), exitRecord(reason: 3, pid: 5),
          ], install: install)
        var texts: [String] = []
        let ofShop = ["--project", "shop", "--service", "android"]
        for question in [
          ["groups"] + ofShop + wholeRun, ["groups"] + ofShop + ["--group", "1"] + wholeRun,
          ["report", "--id", "3"],
        ] {
          let run = try await server.run(question, environment: ["VIGIL_TOKEN=\(token)"])
          texts.append(timeless(run.stdout))
        }
        return texts
      })
  }
  #expect(answers[0] == answers[1])
  #expect(answers[0][0].contains("\n1 crash 2 1 "), "\(answers[0][0])")
}
