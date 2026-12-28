import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

// server/SPEC.md 4 says what vigil does once a file of its database was lost.

/// What a test reads of the journal's line on the loss.
private struct Line: Decodable {
  var msg: String
  var level: String
  var found: String?
  var error: String?
  var fix: String?
}

/// The most that serve may take to its end from the answer that tells of the loss: `answersAfterALoss` in server/Sources/vigil, a
/// second, and what a busy machine adds. It is less than the 15 s after which a body that brings nothing is ended (`bodyStretch`).
private let mostToTheEnd = Duration.seconds(10)

/// Stores three crashes, two of them before a stop, which leaves those in the file itself and the third in the log.
private func withThreeStored(
  in folder: URL, environment: [String] = [],
  _ body: (Server, _ key: String) async throws -> Void
) async throws {
  var key = ""
  try await withServer(in: folder) { server in
    key = try await createProject(server, "shop")
    try await store([1, 2], server, key: key)
  }
  let made = key
  try await withServer(in: folder, environment: environment) { server in
    try await waitForTheStartsSweep(server)
    let isRead = !environment.contains { $0 == "WORKER_OFF=1" }
    try await store([3], server, key: made, isRead: isRead)
    try await body(server, made)
  }
}

private func crash(_ pid: Int32) throws -> Data {
  try appBatch([appExit(javaCrash(pid: pid, message: "x"))], launchStart: true)
}

/// Stores the crashes, and waits until the worker, where the server has one, has read them.
private func store(
  _ pids: [Int32], _ server: Server, key: String, isRead: Bool = true
) async throws {
  for pid in pids {
    try #require(try await sendAppBatch(server, key: key, crash(pid)).status == 200)
  }
  guard isRead else { return }
  try await waitForTheWorker(server)
  try await waitForJournal(server, #""msg":"worker: symbolicated""#, count: pids.count)
}

/// Runs a line of the shell in the folder of the server's database, as somebody does beside vigil.
private func run(_ line: String, in folder: URL) throws {
  try command(["bash", "-euc", line], in: folder)
}

/// The bytes of each file in the folder and under it, but of what a process of the test's writes there. The -shm is left out too: a
/// read that began before the loss was found marks its place in it, and an open makes it anew.
private func files(in folder: URL) throws -> [String: Data] {
  var found: [String: Data] = [:]
  for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
    let isTheHarness = path.hasPrefix("serve.") || path.hasPrefix("run-") || path == "clock"
    let file = folder.appending(path: path)
    guard !isTheHarness, !path.hasSuffix("-shm"),
      try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
    else { continue }
    found[path] = try Data(contentsOf: file)
  }
  return found
}

/// What somebody does to the files of a running vigil's database, a line of the shell.
struct Loss: CustomTestStringConvertible {
  let testDescription: String
  let line: String
  /// The words by which each answer and the journal tell of it.
  let found: String
  /// Whether SQLite meets it, and not the look at the files; nil where either may be first.
  var isDamage: Bool? = false

  static let deleted = Loss(
    testDescription: "deleted", line: "rm vigil.db*", found: "vigil.db was deleted or moved")
  static let emptied = Loss(
    testDescription: "emptied", line: "truncate -s 0 vigil.db", found: "vigil.db was emptied",
    isDamage: nil)
  static let writtenOver = Loss(
    testDescription: "written over",
    line: "head -c $(stat -c %s vigil.db) /dev/urandom > noise; cp noise vigil.db",
    found: "whose file was written over or cut", isDamage: true)

  static let all = [
    deleted, emptied, writtenOver,
    Loss(
      testDescription: "moved", line: "mv vigil.db away.db", found: "vigil.db was deleted or moved"),
    Loss(
      testDescription: "replaced by another database",
      line:
        "sqlite3 -init /dev/null new.db 'CREATE TABLE t(a); INSERT INTO t VALUES (1)'; mv new.db vigil.db",
      found: "vigil.db was replaced by another file"),
    Loss(
      testDescription: "its log deleted", line: "rm vigil.db-wal",
      found: "vigil.db-wal was deleted or moved"),
    Loss(
      testDescription: "deleted, and its log not", line: "rm vigil.db vigil.db-shm",
      found: "vigil.db-shm was deleted or moved"),
    Loss(
      testDescription: "cut", line: "truncate -s 8192 vigil.db",
      found: "whose file was written over or cut", isDamage: true),
  ]
}

/// The file by which vigil remembers that it lost the database `vigil.db`, beside it.
private let markOfALoss = "vigil.db-lost"

/// What is wrong with the end of a serve that lost its database: it ends by itself, with its one line and the status after which
/// systemd starts no other, the one new file is the mark that tells of the loss, and each other file stands as `files` had it. Nothing
/// is, where the list is empty.
private func whatIsWrong(
  withTheEndOf server: Server, for loss: Loss, files before: [String: Data]
) async throws -> [String] {
  var wrong: [String] = []
  let end = try await server.end()
  if end != .exited(66) {
    wrong.append("it ended as \(String(describing: end)), not by the status 66")
  }
  let journal = try server.journal()
  let ofTheDatabase = journal.filter { $0.contains(#""msg":"database: "#) }
  let lines = try ofTheDatabase.map { try JSONDecoder().decode(Line.self, from: Data($0.utf8)) }
  if lines.map(\.msg) != ["database: lost"] {
    wrong.append("not one line database: lost: \(ofTheDatabase)")
  }
  for line in lines {
    let isDamage = line.error != nil
    if line.level != "error" || line.found?.contains(loss.found) != true
      || isDamage != loss.isDamage ?? isDamage
      || line.fix?.contains("RUNBOOK.md's \"A log without its database\"") != true
    {
      wrong.append("the line does not tell of the loss: \(line)")
    }
  }
  // the loss is told once, whatever was refused for it
  wrong += journal.filter {
    $0.contains(#""level":"error""#) && !$0.contains(#""msg":"database: lost""#)
      || $0.contains("refused")
  }.map { "a line beside it: \($0)" }
  var after = try files(in: server.folder)
  let mark = after.removeValue(forKey: markOfALoss).map { String(decoding: $0, as: UTF8.self) }
  if mark?.contains(loss.found) != true || mark?.contains("A log without its database") != true {
    wrong.append("the mark does not tell of the loss: \(mark ?? "none is there")")
  }
  wrong += Set(after.keys).union(before.keys).sorted().filter { after[$0] != before[$0] }
    .map { "\($0) is not as it was at the loss" }
  return wrong
}

/// Whose call finds the loss: a batch, by its write, /health, or a tool's.
enum FindsTheLoss: CaseIterable {
  case batch, health, toolCall
}

/// The call that finds the loss, or that comes after it was found, is answered 503 with what was found and what is done.
@Test(arguments: Loss.all, FindsTheLoss.allCases)
func aLostDatabaseEndsVigilWithOneLineAndNoFileIsChanged(_ loss: Loss, _ finder: FindsTheLoss)
  async throws
{
  try await withFolder { folder in
    try await withThreeStored(in: folder) { server, key in
      let agent = try await createToken(server, "daily-agent")
      try run(loss.line, in: folder)
      let before = try files(in: folder)
      let answer: Response
      switch finder {
      case .batch: answer = try await sendAppBatch(server, key: key, crash(4))
      case .health:
        // an answer stands for a second
        try server.clock.advance(seconds: 1)
        answer = try await server.send(.get, "/health")
      case .toolCall:
        answer = try await server.send(
          .get, "/api/v1/status", headers: [(name: "Authorization", value: "Bearer \(agent)")])
      }
      let answered = ContinuousClock.now
      #expect(answer.status == 503)
      let refusal = try #require(try errors(answer.body).first)
      #expect(refusal.code == "SERVICE_UNAVAILABLE")
      #expect(refusal.detail.contains(loss.found), "\(refusal)")
      #expect(refusal.detail.contains("RUNBOOK.md's \"A log without its database\""), "\(refusal)")
      #expect(try await whatIsWrong(withTheEndOf: server, for: loss, files: before) == [])
      let ended = try #require(server.endedAt)
      #expect(ended - answered < mostToTheEnd)
    }
  }
}

/// What is run once a loss has ended vigil: the start that systemd makes after a reboot, and what a person gives.
private let runAfterALoss = [
  ["serve"], ["project", "create", "android"], ["token", "list"], ["init"],
]

/// Runs vigil on the database in `folder`, and answers how it ended and what it said. A serve that goes through is stopped after a
/// while, which `timeout` answers with the status 124.
private func started(_ arguments: [String], in folder: URL) async throws -> (
  end: ChildEnd, text: String
) {
  try await onThreadsOfItsOwn {
    try outcome(
      ["timeout", "20", checkout.appending(path: "server/.build/debug/vigil").path] + arguments,
      in: folder,
      environment: [
        "DATABASE_PATH": folder.appending(path: "vigil.db").path,
        "BLOB_DIR": folder.appending(path: "blobs").path, "LISTEN_ADDR": "127.0.0.1:0",
        "PUBLIC_URL": "http://127.0.0.1",
      ])
  }
}

/// A start after the loss, as after a reboot, is refused before it opens, makes or deletes anything, also where the files that are left
/// would open as if nothing was lost, and so is every command of an admin's.
@Test(arguments: Loss.all)
func nothingStartsOnWhatALossLeft(_ loss: Loss) async throws {
  try await withFolder { folder in
    try await withThreeStored(in: folder) { server, key in
      try run(loss.line, in: folder)
      #expect(try await sendAppBatch(server, key: key, crash(4)).status == 503)
      #expect(try await server.end() == .exited(66))
      let left = try files(in: folder)
      let mark = try realPath(of: folder) + "/" + markOfALoss
      let isThere = FileManager.default.fileExists(atPath: folder.appending(path: "vigil.db").path)
      for command in runAfterALoss {
        let refused = try await started(command, in: folder)
        #expect(refused.end == noDatabaseIsThere, "\(command): \(refused.text)")
        for part in [
          "\(mark) is there", "It says: vigil lost its database", loss.found,
          isThere ? "file is at " : "No file is at ", "RUNBOOK.md's \"A log without its database\"",
          "`runuser -u <user> -- rm \(mark)`",
        ] {
          #expect(refused.text.contains(part), "\(command) lacks \(part): \(refused.text)")
        }
        #expect(try files(in: folder) == left, "\(command)")
      }
      // nothing is asked of the blob directory before the mark, no trial file either
      try run("mv blobs away", in: folder)
      let first = try await started(["serve"], in: folder)
      #expect(first.end == noDatabaseIsThere)
      #expect(first.text.contains("\(mark) is there"), "\(first.text)")
    }
  }
}

/// The first loss is the one to know, so its mark is not written over, and nothing is said of that.
@Test func theMarkOfTheFirstLossStaysAtASecond() async throws {
  try await withFolder { folder in
    try await withThreeStored(in: folder) { server, key in
      let mark = folder.appending(path: markOfALoss)
      try Data("the first".utf8).write(to: mark)
      try run("rm vigil.db", in: folder)
      #expect(try await sendAppBatch(server, key: key, crash(4)).status == 503)
      #expect(try await server.end() == .exited(66))
      #expect(try Data(contentsOf: mark) == Data("the first".utf8))
      let unremembered = try server.journal().filter { $0.contains("not remembered") }
      #expect(unremembered == [])
    }
  }
}

/// Where the mark cannot be made, vigil ends by the same status, and its journal says that a start would go through. RunbookCommandsTests'
/// `filesThatStandWholeAgainAreStartedOn` has a folder that is gone.
@Test func aLossThatCannotBeRememberedIsSaid() async throws {
  try await withFolder { folder in
    try await withThreeStored(in: folder) { server, key in
      try run("rm vigil.db*; chmod 0500 .", in: folder)
      let answer = try await sendAppBatch(server, key: key, crash(4))
      let end = try await server.end()
      try run("chmod 0700 .", in: folder)
      #expect(answer.status == 503)
      #expect(end == .exited(66))
      #expect(try files(in: folder)[markOfALoss] == nil)
      let lines = try server.journal().filter { $0.contains(#""msg":"database: "#) }
        .map { try JSONDecoder().decode(Line.self, from: Data($0.utf8)) }
      #expect(Set(lines.map(\.msg)) == ["database: lost", "database: loss not remembered"])
      let first = lines.first { $0.msg.contains("not remembered") }
      let unremembered = try #require(first)
      #expect(unremembered.level == "error")
      #expect(unremembered.error?.contains("Permission denied") == true, "\(unremembered)")
      #expect(
        unremembered.fix?.contains("nothing keeps the next start") == true, "\(unremembered)")
    }
  }
}

/// DATABASE_PATH may be a link: the mark is beside what it leads to, where the log is, and stops a start by the link and by the file's
/// own path, also once the link leads to nothing.
@Test func theMarkOfADatabaseBehindALinkIsBesideItsFile() async throws {
  try await withFolder { folder in
    try run("mkdir disk", in: folder)
    try await withThreeStored(in: folder) { _, _ in }
    try run("mv vigil.db disk/kept.db; ln -s disk/kept.db vigil.db", in: folder)
    try await withServer(in: folder) { server in
      try run("rm disk/kept.db*", in: folder)
      try server.clock.advance(seconds: 60)
      #expect(try await server.end() == .exited(66))
    }
    let mark = folder.appending(path: "disk/kept.db-lost").path
    #expect(FileManager.default.fileExists(atPath: mark))
    #expect(!FileManager.default.fileExists(atPath: folder.appending(path: markOfALoss).path))
    let refused = try await started(["serve"], in: folder)
    #expect(refused.end == noDatabaseIsThere, "\(refused.text)")
    #expect(refused.text.contains("disk/kept.db-lost is there"), "\(refused.text)")
  }
}

/// What becomes of a link on the way to the database while serve has it open.
enum LinkOnTheWay: CaseIterable {
  case isPointedElsewhere, isRemoved
}

/// The mark is in the folder that the database was opened in: a link on the way to it that is changed since takes the mark neither to
/// a sound database nor away from the lost one.
@Test(arguments: LinkOnTheWay.allCases)
func theMarkIsInTheFolderThatTheDatabaseWasOpenedIn(_ link: LinkOnTheWay) async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { _ in }
    try run(
      """
      mkdir -p disk1 disk2/blobs
      cp vigil.db disk1; cp vigil.db disk2; ln -s disk1 link
      """, in: folder)
    let throughTheLink = "DATABASE_PATH=\(folder.path)/link/vigil.db"
    try await withServer(in: folder, environment: [throughTheLink]) { server in
      try run("rm disk1/vigil.db-wal", in: folder)
      switch link {
      case .isPointedElsewhere: try run("ln -sfn disk2 link", in: folder)
      case .isRemoved: try run("rm link", in: folder)
      }
      try server.clock.advance(seconds: 60)
      #expect(try await server.end() == .exited(66))
      let unremembered = try server.journal().filter { $0.contains("not remembered") }
      #expect(unremembered == [])
    }
    let ofTheLost = try await started(["token", "list"], in: folder.appending(path: "disk1"))
    #expect(ofTheLost.end == noDatabaseIsThere, "\(ofTheLost.text)")
    #expect(ofTheLost.text.contains("/disk1/vigil.db-lost is there"), "\(ofTheLost.text)")
    let ofTheSound = try await started(["token", "list"], in: folder.appending(path: "disk2"))
    #expect(ofTheSound.end == .exited(0), "\(ofTheSound.text)")
  }
}

/// How a server ends, or an open is refused, that lost nothing.
enum NoLoss: CaseIterable {
  case aStop, aKill, anOpenThatMayHaveLostAFile
}

/// Nothing is remembered where nothing was seen to be lost, and the next start goes through. One open that met what may be a loss says
/// so, but would keep the start of a sound database from it.
@Test(arguments: NoLoss.allCases)
func whatIsNoLossLeavesNoMark(_ end: NoLoss) async throws {
  try await withFolder { folder in
    try await withThreeStored(in: folder) { server, _ in
      switch end {
      case .aStop, .anOpenThatMayHaveLostAFile: try server.askToStop()
      case .aKill: try await server.endAtOnce()
      }
      _ = try await server.end()
    }
    if end == .anOpenThatMayHaveLostAFile {
      // SQLite follows no link there, and so cannot tell what became of the file
      try run("rm -f vigil.db-shm; ln -s elsewhere vigil.db-shm", in: folder)
      let refused = try await started(["serve"], in: folder)
      #expect(refused.end == noDatabaseIsThere, "\(refused.text)")
      #expect(refused.text.contains("something may have moved"), "\(refused.text)")
      try run("rm vigil.db-shm", in: folder)
    }
    #expect(try files(in: folder)[markOfALoss] == nil)
    try await withServer(in: folder) { server in
      let health = try await server.send(.get, "/health")
      #expect(health.status == 200)
    }
    #expect(try files(in: folder)[markOfALoss] == nil)
  }
}

/// The minute's look finds the loss where no call does, and says no line of its own: no later look will be made.
@Test func aLookThatFindsTheLossEndsVigilByTheSameLine() async throws {
  try await withFolder { folder in
    try await withThreeStored(in: folder) { server, _ in
      try run(Loss.deleted.line, in: folder)
      let before = try files(in: folder)
      try server.clock.advance(seconds: 60)
      #expect(try await whatIsWrong(withTheEndOf: server, for: .deleted, files: before) == [])
      let stopped = try server.journal().filter { $0.contains("look: stopped") }
      #expect(stopped == [])
    }
  }
}

/// What is under way as the loss is found.
enum UnderWay: CaseIterable {
  /// A batch whose body is still sent, and brings enough that the server does not end it by itself.
  case aBody
  /// The reading of a report, which the lever holds.
  case aReading
  /// The minute's look and a batch, whose writes the lever holds.
  case aLookThatWaits
  /// The day's sweep and a batch, whose writes the lever holds.
  case aSweepThatWaits
}

/// Nothing under way holds up the end: it is cut.
@Test(arguments: UnderWay.allCases)
func whatIsUnderWayDoesNotHoldUpTheEndOfAVigilThatLostItsDatabase(_ held: UnderWay) async throws {
  try await withFolder { outer in
    let folder = outer.appending(path: "server")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let writes = outer.appending(path: "writes")
    let reading = outer.appending(path: "reading")
    let levers = ["DATABASE_FAILS_WHILE=\(writes.path)", "READING_HELD_WHILE=\(reading.path)"]
    try await withThreeStored(in: folder, environment: levers) { server, key in
      func lose() async throws {
        let before = try files(in: folder)
        try run("mv vigil.db ../away.db", in: folder)
        // it looks for the files before it writes, where /health would wait for the writer
        #expect(try await sendAppBatch(server, key: key, crash(5)).status == 503)
        let answered = ContinuousClock.now
        #expect(try await server.end() == .exited(66))
        let ended = try #require(server.endedAt)
        #expect(ended - answered < mostToTheEnd)
        try run("mv ../away.db vigil.db", in: folder)
        #expect(try await whatIsWrong(withTheEndOf: server, for: .deleted, files: before) == [])
      }
      func loseWhileABatchWaits() async throws {
        let bodies = try blobFiles(server).count
        let batch = Task { try await sendAppBatch(server, key: key, crash(4)).status }
        // a batch's bodies are written before it asks for the writer
        let isWaiting = try await becomesTrue { try blobFiles(server).count > bodies }
        #expect(isWaiting)
        // it has its 503 where it is let go on in time, and is cut else
        async let status = batch.result
        try await lose()
        if case .success(let code) = await status { #expect(code == 503) }
      }
      switch held {
      case .aBody:
        let headers = [(name: "Authorization", value: "Bearer \(key)")]
        try await server.whilePosting(
          "/v1/SendBatch", declaringBytes: batchLimitBytes, headers: headers,
          fedUpTo: batchLimitBytes - 1, lose)
      case .aReading:
        try Data().write(to: reading)
        #expect(try await sendAppBatch(server, key: key, crash(4)).status == 200)
        let isBegun = try await becomesTrue { try isBeingRead(server, report: 4) }
        #expect(isBegun)
        try await lose()
      case .aLookThatWaits:
        try Data("held 0".utf8).write(to: writes)
        try server.clock.advance(seconds: 60)
        try await loseWhileABatchWaits()
      case .aSweepThatWaits:
        // a look comes before a sweep that is due with it: one is made half a minute before the day is over, and the next is not due
        let hourly = #""msg":"look: hour""#
        // none at this start, where the server before it had made the hour's
        let made = try server.journal().count { $0.contains(hourly) }
        try server.clock.advance(seconds: 24 * hourSeconds - 30)
        try await waitForJournal(server, hourly, count: made + 1)
        try Data("held 0".utf8).write(to: writes)
        try server.clock.advance(seconds: 45)
        try await loseWhileABatchWaits()
      }
    }
  }
}

/// A stop does not hide a loss, whether the stop's own write or its close is the first to look, and that close moves no log into
/// the file that stands at the path.
@Test(arguments: [Loss.deleted, .emptied], [true, false])
func aLossDuringAStopEndsVigilByTheSameLineAndStatus(_ loss: Loss, _ hasAWorker: Bool) async throws
{
  try await withFolder { folder in
    // the worker's own write at the signal finds the loss
    let settings = hasAWorker ? [] : ["WORKER_OFF=1"]
    try await withThreeStored(in: folder, environment: settings) { server, key in
      let headers = [(name: "Authorization", value: "Bearer \(key)")]
      var before: [String: Data] = [:]
      try await server.whilePosting("/v1/SendBatch", declaringBytes: 1_000, headers: headers) {
        try server.hold()
        try server.askToStop()
        try run(loss.line, in: folder)
        before = try files(in: folder)
        try server.letGo()
      }
      #expect(try await whatIsWrong(withTheEndOf: server, for: loss, files: before) == [])
    }
  }
}

/// A command that has the database open as a file of it goes ends with an error, by the words and the status of serve. The lever
/// holds the second write of a deletion, whose first has taken the rows.
@Test func anAdminCommandWhoseDatabaseIsLostEndsWithAnErrorAndTheStatusOfServe() async throws {
  try await withFolder { outer in
    let (folder, others) = (outer.appending(path: "shop"), outer.appending(path: "other"))
    for made in [folder, others] {
      try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
    }
    try await withServer(in: folder) { server in
      try await store([1], server, key: try await createProject(server, "shop"))
    }
    let database = folder.appending(path: "vigil.db").path
    let held = outer.appending(path: "held")
    try Data("held 1".utf8).write(to: held)
    // no server has that database: this one runs the command
    try await withServer(in: others) { server in
      async let ran = server.run(
        ["project", "delete", "shop"],
        environment: [
          "DATABASE_PATH=\(database)", "BLOB_DIR=\(folder.appending(path: "blobs").path)",
          "DATABASE_FAILS_WHILE=\(held.path)",
        ])
      let isAtItsSecond = try await becomesTrue(within: 600) {
        try command(["sqlite3", "-bail", database, "SELECT count(*) FROM batches"]) == "0\n"
      }
      #expect(isAtItsSecond)
      try run("mv vigil.db away.db", in: folder)
      let before = try files(in: folder)
      try FileManager.default.removeItem(at: held)
      let ended = try await ran
      #expect(ended.end == .exited(66), "\(ended)")
      #expect(!ended.stdout.contains("deleted shop"), "\(ended)")
      #expect(
        ended.stderr.contains(
          "vigil: while vigil had its database open, vigil.db was deleted or moved: vigil ends"),
        "\(ended)")
      #expect(ended.stderr.contains("RUNBOOK.md's \"A log without its database\""), "\(ended)")
      var after = try files(in: folder)
      let left = after.removeValue(forKey: markOfALoss)
      let mark = try #require(left)
      #expect(String(decoding: mark, as: UTF8.self).contains("vigil.db was deleted or moved"))
      #expect(after == before)
    }
  }
}

/// What the database or a caller does that is no loss.
enum OrdinaryError: CaseIterable {
  /// A write waits for another program's in vain.
  case aBusyWriter
  /// A read runs past the time that a tool's call has.
  case aLongRead
  /// A caller goes in the midst of its body.
  case aCutBody
}

/// None of them ends vigil, which serves the next call.
@Test(arguments: OrdinaryError.allCases)
func anOrdinaryErrorDoesNotEndVigil(_ error: OrdinaryError) async throws {
  try await withFolder { folder in
    let lever = lever(in: folder)
    try await withServer(in: folder, environment: [lever.setting]) { server in
      let key = try await createProject(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      switch error {
      case .aBusyWriter:
        try await whileTheWriterIsHeld(server) {
          let refused = try await sendAppBatch(server, key: key, crash(1))
          #expect(refused.status == 500)
        }
      case .aLongRead:
        try Data("late".utf8).write(to: lever.file)
        let asked = try await server.run(
          ["groups", "--project", "shop", "--service", "android"],
          environment: ["VIGIL_TOKEN=\(agent)"])
        #expect(asked.end == .exited(1))
        try FileManager.default.removeItem(at: lever.file)
      case .aCutBody:
        let headers = [(name: "Authorization", value: "Bearer \(key)")]
        try await server.whilePosting(
          "/v1/SendBatch", declaringBytes: 1_000, headers: headers, sending: Data("{".utf8)
        ) {}
      }
      #expect(try await sendAppBatch(server, key: key, crash(2)).status == 200)
      try server.clock.advance(seconds: 1)
      #expect(try await server.send(.get, "/health").status == 200)
      #expect(server.endedAt == nil)
      let ofTheDatabase = try server.journal().filter { $0.contains(#""msg":"database: "#) }
      #expect(ofTheDatabase == [])
    }
  }
}

/// What somebody does to the database's file while a start opens it, and what the start ends with.
enum DuringTheOpen: CaseIterable {
  case itIsReplaced, itIsMoved, itIsLocked
}

/// A start that finds another file at the path, or none, once it has the database open is followed by none, which would open what is
/// there beside a log that may be another file's. One that waited for a lock in vain may well go through the next time. Here another
/// program holds the file, out of WAL, while vigil asks to put it back: vigil has it open by then, and its readers open it after that.
@Test(arguments: DuringTheOpen.allCases)
func aStartWhoseFileGoesWhileItOpensItIsFollowedByNone(_ then: DuringTheOpen) async throws {
  try await withFolder { folder in
    // as the system names a file that is open
    let database = try realPath(of: folder) + "/vigil.db"
    try await withServer(in: folder) { _ in }
    try run("sqlite3 -init /dev/null vigil.db 'PRAGMA journal_mode = DELETE'", in: folder)
    let done = folder.appending(path: "done")
    async let holder: Void = onThreadsOfItsOwn {
      try run(
        "sqlite3 -init /dev/null vigil.db 'BEGIN EXCLUSIVE' "
          + "'.shell touch held; while test ! -e done; do sleep 0.02; done'", in: folder)
    }
    let held = folder.appending(path: "held").path
    let isHeld = try await becomesTrue { FileManager.default.fileExists(atPath: held) }
    #expect(isHeld)
    async let start = onThreadsOfItsOwn {
      try outcome(
        [
          "/bin/sh", "-c", #""$0" serve; status=$?; : > ended; exit $status"#,
          checkout.appending(path: "server/.build/debug/vigil").path,
        ], in: folder,
        environment: ["DATABASE_PATH": database, "LISTEN_ADDR": "127.0.0.1:0"])
    }
    // whatever fails here, both end
    defer { try? Data().write(to: done) }
    // it waits some 10 s for the lock, and one that ended before it was seen is never seen
    let ended = folder.appending(path: "ended").path
    var isOpen = false
    _ = try await becomesTrue {
      isOpen = hasOpen(database, "vigil")
      return isOpen || FileManager.default.fileExists(atPath: ended)
    }
    try #require(isOpen, "vigil ended before it was seen to have \(database) open")
    switch then {
    case .itIsReplaced: try run("mv vigil.db away.db; cp away.db vigil.db", in: folder)
    case .itIsMoved: try run("mv vigil.db away.db", in: folder)
    case .itIsLocked: _ = try await start
    }
    try Data().write(to: done)
    try await holder
    let refused = try await start
    switch then {
    case .itIsReplaced, .itIsMoved:
      #expect(refused.end == noDatabaseIsThere, "\(refused.text)")
      #expect(
        refused.text.contains("A log without its database\" is read. What was found: "),
        "\(refused.text)")
    case .itIsLocked:
      #expect(refused.end == .exited(2), "\(refused.text)")
      #expect(
        refused.text.contains("which SQLite could not open now, and may the next time"),
        "\(refused.text)")
    }
    let mark = try files(in: folder)[markOfALoss].map { String(decoding: $0, as: UTF8.self) }
    if then == .itIsLocked {
      #expect(mark == nil)
    } else {
      #expect(mark?.contains("as vigil opened it something moved") == true, "\(mark ?? "none")")
      let next = try await started(["serve"], in: folder)
      #expect(next.end == noDatabaseIsThere, "\(next.text)")
      #expect(next.text.contains("\(database)-lost is there"), "\(next.text)")
    }
  }
}

/// Whether a process of this account whose program is named `program` has the file at `path` open. It looks at the files of these
/// alone: those of every process take longer than what is waited for may last, while a whole suite runs beside this.
private func hasOpen(_ path: String, _ program: String) -> Bool {
  let files = FileManager.default
  // a process, or a file of one, may be gone as it is looked at
  return ((try? files.contentsOfDirectory(atPath: "/proc")) ?? []).contains { process in
    guard let name = try? String(contentsOfFile: "/proc/\(process)/comm", encoding: .utf8),
      name == program + "\n"
    else { return false }
    let descriptors = (try? files.contentsOfDirectory(atPath: "/proc/\(process)/fd")) ?? []
    return descriptors.contains {
      (try? files.destinationOfSymbolicLink(atPath: "/proc/\(process)/fd/\($0)")) == path
    }
  }
}
