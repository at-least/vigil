import CraftedInputs
import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

// What an app sends by SendBatch, from its key to the rows and the counts. A batch says when it was sent, and unless a test
// says otherwise that is `runStartMilliseconds`, as are the times in it: all is then of the time at which it arrives, whatever
// the server's clock stands at. What a test holds to an hour it times by the server's clock.

private let dayMilliseconds = 24 * hourMilliseconds

func appLaunch(
  _ install: UUID = UUID(), startedAt: Int64 = runStartMilliseconds,
  environment: API.Environment = .production, version: String = "3.1"
) -> API.AppLaunch {
  API.AppLaunch(
    installID: install.uuidString.lowercased(), version: version, build: "310",
    environment: environment, osVersion: "16", deviceModel: "Pixel 10",
    platform: .android(r8MapID: nil), startedAt: at(startedAt))
}

func appRun(
  _ name: String = "checkout", _ outcome: API.Outcome = .ok, word: String? = nil,
  start: Int64 = runStartMilliseconds, microseconds: Int64 = 120_000,
  before: [API.LineBefore] = []
) -> API.AppRecord {
  .operation(
    API.AppOperation(
      name: name, traceID: "4bf92f3577b34da6a3ce929d0e0e4736", spanID: "00f067aa0ba902b7",
      start: at(start), durationMicroseconds: microseconds, outcome: outcome, word: word,
      before: before))
}

private func lineBefore(_ message: String, _ time: Int64 = runStartMilliseconds) -> API.LineBefore {
  API.LineBefore(
    at: at(time), severity: .info, message: message,
    attributes: [API.Attribute(key: "screen", value: "cart")])
}

func appBatch(
  _ records: [API.AppRecord], launch: API.AppLaunch = appLaunch(), launchStart: Bool = false,
  sentAt: Int64 = runStartMilliseconds, id: UUID = UUID()
) throws -> Data {
  try OneRPCWire.json(
    of: API.SendBatch.Input(
      batchID: id.uuidString.lowercased(), sentAt: at(sentAt), launch: launch,
      launchStart: launchStart, records: records), nameOfTheWhole: "the batch")
}

let sendAppBatchPath = API.SendBatch.path

func sendAppBatch(_ server: Server, key: String, _ body: Data) async throws -> Response {
  try await server.send(
    .post, "/" + API.SendBatch.path, headers: [(name: "Authorization", value: "Bearer \(key)")],
    body: body)
}

/// An app's logged error of a time, with a line before it.
func appBatchOfALoggedError(_ time: Int64, sentAt: Int64) throws -> Data {
  try appBatch(
    [
      .loggedError(
        API.AppError(
          at: at(time), severity: .error, message: "cannot open", attributes: [], count: 1,
          site: .jvm(
            API.JVMSite(
              frames: [
                API.JVMFrame(className: "app.shop.Cart", method: "save", file: "Cart.kt", line: 8)
              ])), traceID: "0af7651916cd43dd8448eb211c80319c", spanID: "00f067aa0ba902b7",
          before: [lineBefore("tapped", time)]))
    ], sentAt: sentAt)
}

/// Sends a batch that is to be stored.
private func store(_ server: Server, key: String, _ body: Data) async throws {
  let answer = try await sendAppBatch(server, key: key, body)
  try #require(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
}

private func errors(_ answer: Response) throws -> [API.ErrorEntry] {
  try JSONDecoder().decode(API.ErrorBody.self, from: answer.body).errors
}

/// Each hour of a day some installs send runs of every outcome, with words and without, of times in every one of the hour's
/// quarters, and begin launches: what is counted is what was sent, by the hour of each run, and what today's methods fill
/// stays empty. A debug build's runs have rows and are counted in nothing.
@Test func whatAnAppSendsInADayIsWhatIsCounted() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let now = try server.clock.milliseconds()
    let firstHour = (now / hourMilliseconds - 48) * hourMilliseconds
    let installs = [UUID(), UUID(), UUID()]
    var tally = RunTally()
    // lookup: the launches by their hour
    var launches: [Int64: Int] = [:]
    let ends: [(name: String, outcome: API.Outcome, word: String?)] = [
      ("checkout", .ok, nil), ("checkout", .ok, "asNew"), ("checkout", .refused, "noStock"),
      ("checkout", .failed, "noAnswer"), ("open", .ok, nil), ("open", .failed, nil),
      ("sync", .refused, nil),
    ]
    for hour in Int64(0)..<24 {
      for (place, install) in installs.enumerated() {
        let begin = firstHour + hour * hourMilliseconds
        var records: [API.AppRecord] = []
        // of each hour and install another number of each end, so that no two sums are alike by chance
        for (number, end) in ends.enumerated() {
          for run in 0..<(Int(hour) + place + number) % 5 {
            let start = begin + Int64(run) * hourMilliseconds / 5
            records.append(
              appRun(
                end.name, end.outcome, word: end.word, start: start,
                microseconds: Int64(run * 700_000 + number)))
            tally.add(
              end.name, kind: "app", outcome: end.outcome.rawValue, word: end.word ?? "",
              atMilliseconds: start)
          }
        }
        let isStart = (Int(hour) + place).isMultiple(of: 3)
        if isStart { launches[begin / hourMilliseconds, default: 0] += 1 }
        try await store(
          server, key: key,
          try appBatch(
            records, launch: appLaunch(install, startedAt: begin + 60_000), launchStart: isStart,
            sentAt: now))
      }
    }
    #expect(try countedRuns(server) == tally.rows)
    try requireRows(server, "SELECT count(*) FROM runs", is: ["\(tally.count)"])
    try requireRows(
      server, "SELECT hour, launches, crashed FROM launch_hours ORDER BY hour",
      is: launches.sorted { $0.key < $1.key }.map { "\($0.key)|\($0.value)|0" })
    try requireRows(
      server, "SELECT DISTINCT caller FROM runs ORDER BY 1",
      is: installs.map { "device:\($0.uuidString.lowercased())" }.sorted())
    try requireRows(
      server, "SELECT name, last_ok_at IS NOT NULL FROM run_names ORDER BY name",
      is: ["checkout|1", "open|1", "sync|0"])

    try await store(
      server, key: key,
      try appBatch(
        [appRun(), appRun("debugAlone", .failed)], launch: appLaunch(environment: .debug),
        launchStart: true))
    #expect(try countedRuns(server) == tally.rows)
    try requireRows(
      server, "SELECT counts, count(*) FROM runs GROUP BY counts", is: ["0|2", "1|\(tally.count)"])
    #expect(try filledByToday(server) == [])
  }
}

/// A batch that an app sends again, as it heard no answer, changes nothing, and neither do two that come at the same time.
@Test func aBatchThatComesTwiceCountsOnce() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let crash = API.AppRecord.androidExit(
      API.AppExit(exit: javaCrash(pid: 7, message: "gone"), before: [lineBefore("opened")]))
    func rows() throws -> [String] {
      try stored(
        server,
        """
        SELECT (SELECT count(*) FROM runs), (SELECT sum(runs) FROM run_hours), (SELECT count(*) FROM reports),
        (SELECT sum(launches) || ',' || sum(crashed) FROM launch_hours), (SELECT sum(events) FROM group_hours),
        (SELECT rows FROM sender_days), (SELECT count(*) FROM batches)
        """)
    }
    let first = try appBatch([appRun(), appRun("open"), crash], launchStart: true)
    try await store(server, key: key, first)
    try await waitForTheWorker(server)
    let once = ["2|2|1|1,1|1|4|1"]
    #expect(try rows() == once)
    try await store(server, key: key, first)
    #expect(try rows() == once)
    #expect(try blobFiles(server).count == 1, "the file of the one sent again is gone")

    let second = try appBatch(
      [
        appRun(), appRun("open"),
        .androidExit(API.AppExit(exit: javaCrash(pid: 8, message: "gone"), before: [])),
      ], launchStart: true)
    let answers = try await withThrowingTaskGroup(of: Int.self) { group in
      for _ in 0..<8 {
        group.addTask { try await sendAppBatch(server, key: key, second).status }
      }
      return try await group.reduce(into: []) { $0.append($1) }
    }
    #expect(answers == Array(repeating: 200, count: 8))
    try await waitForTheWorker(server)
    #expect(try rows() == ["4|4|2|2,2|2|8|2"])
    #expect(try blobFiles(server).count == 2)
  }
}

/// The key says which of the two methods it may call: an app's is in every copy of the app, and a server's sends no phone's
/// records. Nothing of the refused is stored.
@Test func aServersKeySendsNoAppsBatch() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let serversKey = try await createServerKey(server, "shop")
    let refused = try await sendAppBatch(server, key: serversKey, try appBatch([appRun()]))
    #expect(refused.status == 403)
    let words = try errors(refused).first?.detail ?? ""
    #expect(words.contains("which an app's call is refused with"), "\(words)")
    let nobodys = try await sendAppBatch(server, key: "vk_nobodys", try appBatch([appRun()]))
    #expect(nobodys.status == 401)
    try requireRows(server, "SELECT count(*) FROM services", is: ["0"])
  }
}

/// A batch whose id, clock, release or install cannot be read is refused in its field's words; a record that cannot be read
/// costs itself alone.
@Test func aBatchThatNamesNothingIsRefusedAndABadRecordIsLeftOut() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    var nameless = appLaunch()
    nameless.version = ""
    var buildless = appLaunch()
    buildless.build = ""
    var ofNoInstall = appLaunch()
    ofNoInstall.installID = "a phone"
    func changed(_ field: String, to value: String) throws -> Data {
      let whole = String(decoding: try appBatch([]), as: UTF8.self)
      let found = try #require(try whole.firstMatch(of: Regex("\"\(field)\":(\"[^\"]*\"|[0-9]+)")))
      return Data(whole.replacingCharacters(in: found.range, with: "\"\(field)\":\(value)").utf8)
    }
    for (batch, parameter) in [
      (try appBatch([], launch: nameless), "launch.version"),
      (try appBatch([], launch: buildless), "launch.build"),
      (try appBatch([], launch: ofNoInstall), "launch.installID"),
      (try changed("batchID", to: "\"seven\""), "batchID"),
      (try changed("sentAt", to: "\"soon\""), "sentAt"),
    ] {
      let refused = try await sendAppBatch(server, key: key, batch)
      #expect(refused.status == 400, "\(parameter)")
      #expect(try errors(refused).first?.source?.parameter == parameter)
    }
    try requireRows(server, "SELECT count(*) FROM services", is: ["0"])
    var bad = API.AppOperation(
      name: "checkout", traceID: "no trace", spanID: "00f067aa0ba902b7",
      start: at(runStartMilliseconds), durationMicroseconds: 1, outcome: .ok, before: [])
    var records: [API.AppRecord] = [.operation(bad)]
    bad.traceID = "4bf92f3577b34da6a3ce929d0e0e4736"
    bad.durationMicroseconds = -1
    records.append(.operation(bad))
    records.append(appRun("checkout", API.Outcome(rawValue: "lost")))
    records.append(appRun(""))
    records.append(
      .loggedError(
        API.AppError(
          at: at(runStartMilliseconds), severity: API.ErrorSeverity(rawValue: "warn"), message: "m",
          attributes: [], count: 1,
          site: .swift(API.SwiftSite(fileID: "a/b.swift", function: "f()", line: 1)), before: [])))
    records.append(
      .dropped(API.Dropped(at: at(runStartMilliseconds), what: .records, count: 12)))
    records.append(appRun())
    try await store(server, key: key, try appBatch(records))
    #expect(try countedRuns(server).count == 1)
    let line = try await lastLine(server, "ingest: batch stored")
    for field in [#""unreadable":5"#, #""runs":1,"#, #""dropped_records":12,"#] {
      #expect(line.contains(field), "\(field): \(line)")
    }
  }
}

/// What a launch named past its bounds and a diagnostic whose own release does not read cost their batch nothing, and its line
/// counts them, as it counts what an app's SDK threw away: such a record of too long ago is left out as any other.
@Test func whatIsCutOfABatchIsSaid() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    var launch = appLaunch()
    launch.platform = .ios(
      API.IOSBuild(
        executableUUID: UUID().uuidString,
        appBinaries: (0..<maxAppBinariesKept + 3).map { "Kit\($0)" }))
    launch.osVersion = String(repeating: "1", count: 300)
    launch.deviceModel = launch.osVersion
    let dropped = { (count: Int, time: Int64) in
      API.AppRecord.dropped(API.Dropped(at: at(time), what: .batches, count: count))
    }
    try await store(
      server, key: key,
      try appBatch(
        [
          .metricKitDiagnostic(
            API.AppDiagnostic(
              at: at(runStartMilliseconds),
              diagnostic: API.MetricKitDiagnostic(payloadJSON: "no JSON"),
              before: [])), appRun(), dropped(2, runStartMilliseconds),
          dropped(-1, runStartMilliseconds),
          dropped(5, runStartMilliseconds - 8 * dayMilliseconds),
        ], launch: launch))
    let line = try await lastLine(server, "ingest: batch stored")
    for field in [
      #""runs":1,"#, #""reports":1,"#, #""releases_unread":1,"#, #""app_binaries_left_out":3,"#,
      #""device_texts_cut":2,"#, #""dropped_batches":2,"#, #""too_old":1,"#, #""unreadable":1"#,
    ] {
      #expect(line.contains(field), "\(field): \(line)")
    }
  }
}

/// The clock's error is what a batch says of its sending against its arrival, and comes off every time in it: that of a
/// phone an hour ahead and one a year behind count in the hour in which the runs were. What would lie ahead of the arrival is
/// of the arrival.
@Test(arguments: [hourMilliseconds, -365 * dayMilliseconds])
func aPhonesClockIsSetRight(ahead: Int64) async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let now = try server.clock.milliseconds()
    let started = now - 3 * hourMilliseconds
    let ran = now - 2 * hourMilliseconds
    let line = lineBefore("before it", ran - 1_000 + ahead)
    try await store(
      server, key: key,
      try appBatch(
        [
          appRun(.init("checkout"), .failed, start: ran + ahead, before: [line]),
          appRun("early", start: now + 5_000 + ahead),
        ], launch: appLaunch(startedAt: started + ahead), launchStart: true,
        sentAt: now + ahead))
    func hour(_ time: Int64) -> Int64 { time / hourMilliseconds }
    try requireRows(server, "SELECT hour, launches FROM launch_hours", is: ["\(hour(started))|1"])
    try requireRows(
      server,
      """
      SELECT name, at / 1000, hour, before ->> '$[0].at' / 1000 FROM runs JOIN run_hours USING (end_id)
      JOIN run_ends ON run_ends.id = end_id JOIN run_names ON run_names.id = name_id ORDER BY name
      """,
      is: [
        "checkout|\(ran)|\(hour(ran))|\(ran - 1_000)",
        "early|\(now)|\(hour(now))|",
      ])
  }
}

/// A batch that lay on a phone for 6 days counts in the hours of its records, and of one of 8 days, what is younger than 7
/// days by the corrected clock: the rest is left out and counted.
@Test func aBatchThatLayOnAPhoneCountsWhatIsOfSevenDays() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let now = try server.clock.milliseconds()
    let sixDays = now - 6 * dayMilliseconds
    // sent as it left the phone: what lay is its records
    try await store(
      server, key: key,
      try appBatch(
        [appRun(start: sixDays)], launch: appLaunch(startedAt: sixDays), launchStart: true,
        sentAt: now))
    try requireRows(
      server, "SELECT hour, runs FROM run_hours", is: ["\(sixDays / hourMilliseconds)|1"])
    try requireRows(
      server, "SELECT hour, launches FROM launch_hours", is: ["\(sixDays / hourMilliseconds)|1"])
    let bound = now - 7 * dayMilliseconds
    let exit = { (time: Int64, pid: Int32) in
      var record = javaCrash(pid: pid, message: "gone")
      record.at = at(time)
      return API.AppRecord.androidExit(API.AppExit(exit: record, before: []))
    }
    try await store(
      server, key: key,
      try appBatch(
        [
          appRun("both", start: bound - 1), appRun("both", start: bound - dayMilliseconds),
          appRun("both", start: bound + 60_000), exit(bound - 1, 1), exit(bound + 60_000, 2),
        ], launch: appLaunch(startedAt: bound - 1), launchStart: true, sentAt: now))
    let line = try await lastLine(server, "ingest: batch stored")
    #expect(line.contains(#""too_old":4,"#), "two runs, an exit and the launch: \(line)")
    #expect(line.contains(#""runs":1,"#), "\(line)")
    #expect(line.contains(#""reports":1,"#), "\(line)")
    try requireRows(
      server,
      """
      SELECT runs FROM run_hours JOIN run_ends ON run_ends.id = end_id
      JOIN run_names ON run_names.id = name_id WHERE name = 'both'
      """, is: ["1"])
    try requireRows(server, "SELECT sum(launches) FROM launch_hours", is: ["1"])
  }
}

/// An error, an exit and a diagnostic go through the worker into their groups, counted by the hour in which they happened, a
/// crash in its launch too, and stand with their lines. Today's counts of groups stay empty.
@Test func anAppsReportsAreGroupedAndCountedByTheirHour() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let now = try server.clock.milliseconds()
    let ran = now - 5 * hourMilliseconds
    var crash = javaCrash(pid: 1, message: "gone")
    crash.at = at(ran)
    func error(_ message: String, _ time: Int64) -> API.AppRecord {
      .loggedError(
        API.AppError(
          at: at(time), severity: .error, message: message,
          attributes: [API.Attribute(key: "cart", value: "3 items")], count: 40,
          site: .jvm(
            API.JVMSite(
              frames: [
                API.JVMFrame(className: "app.shop.Cart", method: "save", file: "Cart.kt", line: 8)
              ])), traceID: "4bf92f3577b34da6a3ce929d0e0e4736", spanID: "00f067aa0ba902b7",
          before: (1...60).map { lineBefore("line \($0)", time) }))
    }
    try await store(
      server, key: key,
      try appBatch(
        [
          .androidExit(API.AppExit(exit: crash, before: [lineBefore("opened", ran - 5)])),
          error("cannot save 1", ran), error("cannot save 2", ran + hourMilliseconds),
        ], sentAt: now))
    let diagnosed = ran + 2 * hourMilliseconds
    var iPhones = appLaunch()
    // its frames are in no binary of the app's, so they lack no symbol file
    iPhones.platform = .ios(
      API.IOSBuild(executableUUID: UUID().uuidString, appBinaries: ["Shop"]))
    try await store(
      server, key: key,
      try appBatch(
        [
          .metricKitDiagnostic(
            API.AppDiagnostic(
              at: at(diagnosed),
              diagnostic: API.MetricKitDiagnostic(payloadJSON: Crafted.metricKitPayload(frames: 2)),
              before: [lineBefore("shown", diagnosed - 5), lineBefore("tapped", diagnosed - 4)]))
        ], launch: iPhones, sentAt: now))
    try await waitForTheWorker(server)
    let hour = ran / hourMilliseconds
    let attributes = #"[{"key":"cart","value":"3 items"}]"#
    try requireRows(
      server,
      "SELECT outcome, hour, events FROM group_hours JOIN groups ON groups.id = group_id ORDER BY 1, 2",
      is: [
        "crash|\(hour)|1", "crash|\(hour + 2)|1", "loggedError|\(hour)|1",
        "loggedError|\(hour + 1)|1",
      ])
    try requireRows(
      server, "SELECT hour, launches, crashed FROM launch_hours ORDER BY hour",
      is: ["\(hour)|0|1", "\(hour + 2)|0|1"])
    try requireRows(
      server,
      """
      SELECT kind, at / 1000, group_id IS NOT NULL, json_array_length(before), before ->> '$[0].message', span_id,
      blob_key IS NOT NULL, logged ->> 'message', attributes FROM reports ORDER BY id
      """,
      is: [
        "crash|\(ran)|1|1|opened||1||".replacing("crash|", with: "androidExit|"),
        "loggedError|\(ran)|1|50|line 11|00f067aa0ba902b7|0|cannot save 1|\(attributes)",
        "loggedError|\(ran + hourMilliseconds)|1|50|line 11|00f067aa0ba902b7|0|cannot save 2|\(attributes)",
        "metricKitDiagnostic|\(diagnosed)|1|2|shown||1||",
      ])
    #expect(try filledByToday(server) == [])
  }
}

/// The lines kept on a phone are one report of no group, one an install in ten minutes and a hundred a day of a project: what
/// comes past either is left out, and its batch answered as stored.
@Test func aPhonesKeptLinesAreAReportAtMostEveryTenMinutes() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let install = UUID()
    func send(from install: UUID, _ message: String = "a") async throws -> Int {
      let now = try server.clock.milliseconds()
      return try await sendAppBatch(
        server, key: key,
        try appBatch(
          [
            .lines(
              API.KeptLines(
                at: at(now), lines: [lineBefore(message, now), lineBefore("b", now)], leftOut: 7))
          ], launch: appLaunch(install), sentAt: now)
      ).status
    }
    func kept() throws -> [String] {
      try stored(server, "SELECT count(*) FROM reports WHERE kind = 'lines' AND group_id IS NULL")
    }
    // past midnight (UTC), so that the day does not turn while the test goes on
    try server.clock.advance(
      seconds: (dayMilliseconds - (try server.clock.milliseconds()) % dayMilliseconds) / 1_000 + 60)
    #expect(try await send(from: install) == 200)
    #expect(try kept() == ["1"])
    let bodies = try blobFiles(server).map {
      try String(contentsOf: server.folder.appending(path: "blobs/\($0)"), encoding: .utf8)
    }
    #expect(bodies.count == 1)
    #expect(
      bodies[0].contains(#""count":9"#), "two and the seven that did not read")
    try server.clock.advance(seconds: 599)
    #expect(try await send(from: install) == 200)
    #expect(try kept() == ["1"])
    let line = try await lastLine(server, "ingest: batch stored")
    #expect(line.contains(#""kept_lines_left_out":1,"#), "\(line)")
    #expect(try await send(from: UUID()) == 200, "another install's")
    try server.clock.advance(seconds: 1)
    #expect(try await send(from: install) == 200)
    #expect(try kept() == ["3"])
    for _ in 3..<100 { #expect(try await send(from: UUID()) == 200) }
    #expect(try kept() == ["100"])
    #expect(try await send(from: UUID()) == 200)
    #expect(try kept() == ["100"])
    #expect(try blobFiles(server).count == 100)
    try server.clock.advance(seconds: daySeconds)
    #expect(try await send(from: UUID()) == 200)
    #expect(try kept() == ["101"])
  }
}

/// Fills the day of the project's apps by an app's key: to three quarters of `most` rows and then to `most`, all but the last
/// of each put in by hand. From the first on a batch has its problems alone stored, and from the second on nothing, while
/// each of its runs and its crash are counted.
func fillTheAppsDay(_ server: Server, key: String, to most: Int) async throws {
  func batch(pid: Int32) throws -> Data {
    try appBatch([
      appRun(), appRun("checkout", .failed),
      .androidExit(API.AppExit(exit: javaCrash(pid: pid, message: "gone"), before: [])),
    ])
  }
  func rows() throws -> [String] {
    try stored(
      server,
      "SELECT outcome, sum(runs) FROM run_hours JOIN run_ends ON run_ends.id = end_id GROUP BY 1")
      + stored(
        server,
        "SELECT outcome, count(*) FROM runs JOIN run_ends ON run_ends.id = end_id GROUP BY 1")
      + stored(server, "SELECT count(*) FROM reports")
      + stored(
        server, "SELECT sum(events), (SELECT sum(crashed) FROM launch_hours) FROM group_hours")
  }
  try await store(server, key: key, try batch(pid: 1))
  try await waitForTheWorker(server)
  try #require(try rows() == ["failed|1", "ok|1", "failed|1", "ok|1", "1", "1|1"])
  // two runs, the crash and the launch that it stands with: the batch that reaches a bound is stored whole
  try change(server, "UPDATE sender_days SET rows = \(most * 3 / 4 - 4)")
  try await store(server, key: key, try batch(pid: 2))
  try #require(
    try await lastLine(server, "ingest: sender's day full").contains(#""stores":"problemsAlone""#))
  try await store(server, key: key, try batch(pid: 3))
  try await waitForTheWorker(server)
  try #require(try rows() == ["failed|3", "ok|3", "failed|3", "ok|2", "3", "3|3"])
  try change(server, "UPDATE sender_days SET rows = \(most - 3)")
  try await store(server, key: key, try batch(pid: 4))
  try await store(server, key: key, try batch(pid: 5))
  try await waitForTheWorker(server)
  try #require(try rows() == ["failed|5", "ok|5", "failed|4", "ok|2", "4", "5|5"])
  let line = try await lastLine(server, "ingest: batch stored")
  try #require(line.contains(#""past_day":3,"#), "\(line)")
}
