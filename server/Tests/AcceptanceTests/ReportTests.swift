import Foundation
import Testing
import VigilHarness
import VigilWire

/// Waits until the worker has read every stored report. The last one's journal line comes after its read is stored, so a
/// test that reads the line waits for it (`waitForJournal`).
func waitForTheWorker(_ server: Server) async throws {
  guard try await becomesTrue({ try backlog(server).waiting == 0 })
  else {
    throw HarnessError(
      description: "reports still wait after \(waitedBeforeGivingUp): \(try server.journal())")
  }
}

/// Waits until no report waits and none's read failed: a failed read due again is read by the worker after the start's
/// passes, which do not wait for it.
func waitForTheFailedReads(_ server: Server) async throws {
  guard try await becomesTrue({ try backlog(server) == (0, 0) }) else {
    throw HarnessError(
      description: "a read still fails after \(waitedBeforeGivingUp): \(try server.journal())")
  }
}

/// The reports no worker has read, and those whose read failed, as they are stored: `/health` says them too, but its answer
/// stands for a second of the server's clock, which stands still.
func backlog(_ server: Server) throws -> (waiting: Int, failed: Int) {
  let counts = try command([
    "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path,
    #"SELECT count(*) FILTER (WHERE symbolication = '{"waiting":{}}'), count(next_try_at) FROM reports"#,
  ]).split { !$0.isNumber }.compactMap { Int($0) }
  guard counts.count == 2 else {
    throw HarnessError(description: "the reports' counts are \(counts)")
  }
  return (counts[0], counts[1])
}

/// Waits for `count` journal lines holding `text`.
func waitForJournal(_ server: Server, _ text: String, count: Int = 1) async throws {
  guard try await becomesTrue({ try server.journal().count { $0.contains(text) } >= count }) else {
    throw HarnessError(
      description:
        "fewer than \(count) journal lines hold \(text) after \(waitedBeforeGivingUp): \(try server.journal())"
    )
  }
}

/// A native crash's exit record, its tombstone the recorded one, of the process `pid`.
func nativeCrash(pid: Int32) throws -> API.AndroidExit {
  API.AndroidExit(
    reason: 5, status: 0, importance: 100, pssKB: 0, rssKB: 0,
    at: at(runStartMilliseconds - 60_000),
    description: "crash", processName: "app.vigil.e2e", pid: Int(pid),
    traceBase64: try fixture("android/tombstone.pb").base64EncodedString())
}

let libcrasher = "ebd996d6f8168c0919d9d8c41867b9bf28f72a65"

/// The debug id of ios/MXProbe.dwarf, the executable the recorded MetricKit payloads are of.
let mxProbe = "3aa44474-dc71-3f3c-aded-94c8db9fbbbb"

@Test func aReportLeftWaitingByAStopIsSymbolicatedAtStart() async throws {
  // a stop between the batch's answer and the worker's reading leaves the reports waiting: a server without its
  // worker stores them, whatever the machine's speed
  let reports = 3
  try await withFolder { folder in
    try await withServer(in: folder, environment: ["WORKER_OFF=1"]) { server in
      let key = try await createProject(server, "shop")
      let crashes = (1...reports).map { javaCrash(pid: Int32($0), message: "cart \($0) is empty") }
      #expect(try await sendRecords(server, key: key, makeBatch(exits: crashes)).status == 200)
      try await waitForTheStartPasses(server)
      let health = String(decoding: try await server.send(.get, "/health").body, as: UTF8.self)
      #expect(health.hasPrefix("ok, \(reports) reports waiting"), "\(health)")
    }
    try await withServer(in: folder) { server in
      try await waitForJournal(server, #""msg":"worker: symbolicated""#, count: reports)
      let read = try server.journal().filter { $0.contains(#""msg":"worker: symbolicated""#) }
      #expect(read.count == reports, "\(read)")
      let token = try await createToken(server, "daily-agent")
      for id in 1...reports {
        #expect(try await event(server, token: token, Int64(id)).isRead)
      }
    }
  }
}

@Test func aLateSymbolFileLeavesStoredReportsAlone() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let token = try await createToken(server, "daily-agent")
    #expect(
      try await sendRecords(server, key: key, makeBatch(exits: [try nativeCrash(pid: 7)])).status
        == 200)
    try await waitForTheWorker(server)
    #expect(
      try await uploadSymbolFile(
        server, ci: ci, project: "shop", fixture("symbolicate/libcrasher.so")
      )
      .status == 200)
    #expect(
      try await sendRecords(server, key: key, makeBatch(exits: [try nativeCrash(pid: 8)])).status
        == 200)
    try await waitForTheWorker(server)
    let before = try await event(server, token: token, 1)
    #expect(before.lacked.first == "\(libcrasher) missing")
    #expect(before.frames.first?.contains("write_through_null") == false)
    let after = try await event(server, token: token, 2)
    #expect(after.frames.first?.contains(" write_through_null") == true, "\(after.frames)")
    #expect(after.lacked.first == .some(nil))
  }
}

@Test func anEventIsItsBodyBesideItsFrames() async throws {
  try await withServer { server in
    let key = try await createProject(server, "probe")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let token = try await createToken(server, "daily-agent")
    #expect(
      try await uploadSymbolFile(server, ci: ci, project: "probe", fixture("ios/MXProbe.dwarf"))
        .status
        == 200)
    let payload = String(decoding: try fixture("ios/crash-diagnostic.json"), as: UTF8.self)
    let ios = API.Platform.ios(
      executableUUID:
        try #require(UUID(uuidString: mxProbe)),
      appBinaries: ["MXProbe"])
    let batch = try makeBatch(diagnostics: [payload], platform: ios)
    #expect(try await sendRecords(server, key: key, batch).status == 200)
    try await waitForTheWorker(server)
    let crash = try await event(server, token: token, 1)
    #expect(crash.outcome == "crash")
    #expect(crash.types == ["EXC_BAD_ACCESS"])
    let thrown = try #require(crash.answer.records("exceptions").first)
    #expect(try thrown.value("message") == "SIGSEGV")
    let frame = try #require(crash.frames.first)
    #expect(frame.contains(" writeThroughNull() ("), "\(frame)")
    #expect(frame.hasSuffix("main.swift:17)"), "\(frame)")
    try await waitForJournal(server, #""msg":"worker: symbolicated","named":3"#)
    // the parts of the answer and those of the calls it names, end to end, are the body
    var body = try #require(crash.body)
    var next = crash.answer.next.first
    while let call = next {
      let page = try await lines(
        server, token: token, call.split(separator: " ").dropFirst().map(String.init))
      #expect(page.records("frames").isEmpty, "a later page holds parts alone")
      body += try page.records("body").map { try $0.value("text") ?? "" }.joined()
      next = page.next.first
    }
    #expect(body == payload)
    // what the client sent or a symbol file named is marked so
    #expect(
      crash.answer.tables.map(\.fields) == [
        ["e", "type(untrusted)", "message(untrusted)"],
        ["f", "kind", "debug_id(untrusted)", "state"],
        ["e", "f", "frame(untrusted)"],
        ["part", "text(untrusted)"],
      ])
  }
}

@Test func anUnreadableReportHoldsNoOther() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let token = try await createToken(server, "daily-agent")
    #expect(
      try await uploadSymbolFile(
        server, ci: ci, project: "shop", fixture("symbolicate/libcrasher.so")
      )
      .status == 200)
    let file = server.folder.appending(path: "blobs/symbols/1/elf/\(libcrasher)")
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
    #expect(
      try await sendRecords(
        server, key: key,
        makeBatch(exits: [try nativeCrash(pid: 7), javaCrash(pid: 8, message: "x")])
      ).status == 200)
    try await waitForTheWorker(server)
    let failed = try await event(server, token: token, 1).answer.head
    #expect(
      failed.contains(
        "; not read: an unstripped ELF library of its release could not be read 1 times"),
      "\(failed)")
    #expect(try await event(server, token: token, 2).isRead)
    try await waitForJournal(server, #""msg":"worker: failed""#)
    let journaled = try server.journal().filter { $0.contains(#""msg":"worker: failed""#) }
    let others = journaled.filter { !$0.contains(libcrasher) }
    #expect(others.isEmpty, "\(others)")
  }
}

@Test func aReportWhoseBodyIsGoneIsRaw() async throws {
  // a server without its worker stores the report, its body is deleted, and the next server's worker reads it
  try await withFolder { folder in
    try await withServer(in: folder, environment: ["WORKER_OFF=1"]) { server in
      let key = try await createProject(server, "shop")
      let crash = javaCrash(pid: 1, message: "cart 1 is empty")
      #expect(try await sendRecords(server, key: key, makeBatch(exits: [crash])).status == 200)
      let bodies = try blobFiles(server).filter { $0.hasPrefix("reports/") }
      #expect(bodies.count == 1, "\(bodies)")
      for file in bodies {
        try FileManager.default.removeItem(at: server.folder.appending(path: "blobs/\(file)"))
      }
    }
    try await withServer(in: folder) { server in
      try await waitForTheWorker(server)
      let token = try await createToken(server, "daily-agent")
      let read = try await event(server, token: token, 1)
      #expect(
        read.answer.head.contains("; not read, and never will be: bodyMissing"),
        "\(read.answer.head)")
      #expect(read.body == nil)
    }
  }
}

@Test func anEventIsCutToItsBounds() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    let long = String(repeating: "é", count: 3_000)
    let stack =
      "java.lang.Error: \(long)\n\tat a.B.c(B.kt:1)\n"
      + String(repeating: "Caused by: java.lang.Error: y\n\tat a.B.c(B.kt:1)\n", count: 20)
    try await send(server, key: key, [exitRecord(reason: 4, pid: 1, javaStackTrace: stack)])
    let crash = try await event(server, token: token, 1)
    #expect(crash.types.count == 8)
    #expect(
      crash.answer.head.contains(
        "; cut: 8 of 21 exceptions shown, each cause after what it caused; the body has all as they were sent; cut: 8 of 21 frames shown"
      ),
      "\(crash.answer.head)")
    let message = try #require(crash.answer.tables.first?.records.first?.last)
    #expect(message.hasSuffix("\"+4976_bytes"), "\(message.suffix(40))")
  }
}
