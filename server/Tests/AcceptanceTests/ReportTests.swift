import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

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
      let batch = try appBatch(crashes.map { appExit($0) })
      #expect(try await sendAppBatch(server, key: key, batch).status == 200)
      try await waitForTheStartsSweep(server)
      let health = String(decoding: try await server.send(.get, "/health").body, as: UTF8.self)
      #expect(health.hasPrefix("ok, \(reports) reports waiting"), "\(health)")
    }
    try await withServer(in: folder) { server in
      try await waitForJournal(server, #""msg":"worker: symbolicated""#, count: reports)
      let read = try server.journal().filter { $0.contains(#""msg":"worker: symbolicated""#) }
      #expect(read.count == reports, "\(read)")
      let token = try await createToken(server, "daily-agent")
      for id in 1...reports {
        #expect(try await answeredReport(server, token: token, Int64(id)).isRead)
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
      try await sendAppBatch(server, key: key, appBatch([appExit(try nativeCrash(pid: 7))])).status
        == 200)
    try await waitForTheWorker(server)
    #expect(
      try await uploadSymbolFile(
        server, ci: ci, project: "shop", fixture("symbolicate/libcrasher.so")
      )
      .status == 200)
    #expect(
      try await sendAppBatch(server, key: key, appBatch([appExit(try nativeCrash(pid: 8))])).status
        == 200)
    try await waitForTheWorker(server)
    let before = try await answeredReport(server, token: token, 1)
    #expect(before.lacked.first == "\(libcrasher) missing")
    #expect(before.frames.first?.contains("write_through_null") == false)
    let after = try await answeredReport(server, token: token, 2)
    #expect(after.frames.first?.contains(" write_through_null") == true, "\(after.frames)")
    #expect(after.lacked.first == .some(nil))
  }
}

@Test func aReportIsItsBodyBesideItsFrames() async throws {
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
    let batch = try appBatch([appDiagnostic(payload)], launch: appLaunch(platform: ios))
    #expect(try await sendAppBatch(server, key: key, batch).status == 200)
    try await waitForTheWorker(server)
    let crash = try await answeredReport(server, token: token, 1)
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
    let file = try theSymbolFile(in: server.folder)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
    #expect(
      try await sendAppBatch(
        server, key: key,
        appBatch([appExit(try nativeCrash(pid: 7)), appExit(javaCrash(pid: 8, message: "x"))])
      ).status == 200)
    try await waitForTheWorker(server)
    let failed = try await answeredReport(server, token: token, 1).answer.head
    #expect(
      failed.contains(
        "; not read: an unstripped ELF library of its release could not be read 1 times"),
      "\(failed)")
    #expect(try await answeredReport(server, token: token, 2).isRead)
    try await waitForJournal(server, #""msg":"worker: failed""#)
    let journaled = try server.journal().filter { $0.contains(#""msg":"worker: failed""#) }
    let others = journaled.filter { !$0.contains(libcrasher) }
    #expect(others.isEmpty, "\(others)")
  }
}

/// An upload may replace a symbol file between the worker's look at which file a row names and its opening of that file: that
/// read fails, and the next attempt, a minute later, reads the new file.
@Test func aReportWhoseSymbolFileIsReplacedAsItIsReadIsReadByTheNewOneAMinuteLater() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let token = try await createToken(server, "daily-agent")
    let library = try fixture("symbolicate/libcrasher.so")
    #expect(try await uploadSymbolFile(server, ci: ci, project: "shop", library).status == 200)
    // the file that the row names is gone, as it is once the upload that replaced it has deleted it
    try FileManager.default.removeItem(at: try theSymbolFile(in: server.folder))
    #expect(
      try await sendAppBatch(server, key: key, appBatch([appExit(try nativeCrash(pid: 7))])).status
        == 200)
    try await waitForJournal(server, #""msg":"worker: failed""#)
    let failed = try server.journal().filter { $0.contains(#""msg":"worker: failed""#) }
    #expect(failed.count == 1, "\(failed)")
    #expect(failed.first?.contains("symbol file \(libcrasher)") == true, "\(failed)")

    #expect(try await uploadSymbolFile(server, ci: ci, project: "shop", library).status == 200)
    #expect(try await !answeredReport(server, token: token, 1).isRead)
    try server.clock.advance(seconds: 60)
    try await waitForTheFailedReads(server)
    let read = try await answeredReport(server, token: token, 1)
    let frame = try #require(read.frames.first)
    #expect(frame.contains(" write_through_null"), "\(frame)")
  }
}

@Test func aReportWhoseBodyIsGoneIsRaw() async throws {
  // a server without its worker stores the report, its body is deleted, and the next server's worker reads it
  try await withFolder { folder in
    try await withServer(in: folder, environment: ["WORKER_OFF=1"]) { server in
      let key = try await createProject(server, "shop")
      let crash = javaCrash(pid: 1, message: "cart 1 is empty")
      #expect(try await sendAppBatch(server, key: key, appBatch([appExit(crash)])).status == 200)
      let bodies = try blobFiles(server).filter { $0.hasPrefix("reports/") }
      #expect(bodies.count == 1, "\(bodies)")
      for file in bodies {
        try FileManager.default.removeItem(at: server.folder.appending(path: "blobs/\(file)"))
      }
    }
    try await withServer(in: folder) { server in
      try await waitForTheWorker(server)
      let token = try await createToken(server, "daily-agent")
      let read = try await answeredReport(server, token: token, 1)
      #expect(
        read.answer.head.contains("; not read, and never will be: bodyMissing"),
        "\(read.answer.head)")
      #expect(read.body == nil)
    }
  }
}

@Test func aReportIsCutToItsBounds() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    let long = String(repeating: "é", count: 3_000)
    let stack =
      "java.lang.Error: \(long)\n\tat a.B.c(B.kt:1)\n"
      + String(repeating: "Caused by: java.lang.Error: y\n\tat a.B.c(B.kt:1)\n", count: 20)
    try await send(server, key: key, [exitRecord(reason: 4, pid: 1, javaStackTrace: stack)])
    let crash = try await answeredReport(server, token: token, 1)
    #expect(crash.types.count == 8)
    #expect(
      crash.answer.head.contains(
        "; cut: 8 of 21 exceptions shown, each cause after what it caused; exception 21 is the last, "
          + "the root; cut: 8 of 21 frames shown, "
          + "the innermost first; the body has all as they were sent; cut: "
      ),
      "\(crash.answer.head)")
    let message = try #require(crash.answer.tables.first?.records.first?.last)
    #expect(message.hasSuffix("\"+4976_bytes"), "\(message.suffix(40))")
  }
}

/// It is kept until the worker has read it, which is off here.
@Test func aDiagnosticOfNoTextIsKeptAndSaidToBeEmpty() async throws {
  try await withFolder { folder in
    try await withServer(in: folder, environment: ["WORKER_OFF=1"]) { server in
      let key = try await createProject(server, "shop")
      let token = try await createToken(server, "daily-agent")
      let sent = try await sendAppBatch(server, key: key, appBatch([appDiagnostic("")]))
      #expect(sent.status == 200)
      let head = try await answeredReport(server, token: token, 1).answer.head
      #expect(head.contains("; its kept body is empty"), "\(head)")
    }
  }
}
