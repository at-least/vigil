import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

// server/SPEC.md 4 says what vigil does once a file of its database was lost.

/// What a test reads of a journal line `database: …`.
private struct Line: Decodable {
  var msg: String
  var level: String
  var found: String?
  var error: String?
  var fix: String?
  var file: String?
  var doubt: String?
}

private func databaseLines(_ server: Server) throws -> [Line] {
  try server.journal().filter { $0.contains(#""msg":"database: "#) }
    .map { try JSONDecoder().decode(Line.self, from: Data($0.utf8)) }
}

/// Stores three crashes, two of them before a stop, which leaves those in the file itself and the third in the log.
private func withThreeStored(
  environment: [String] = [], _ body: (Server, _ key: String) async throws -> Void
) async throws {
  try await withFolder { folder in
    try await withThreeStored(in: folder, environment: environment, body)
  }
}

private func withThreeStored(
  in folder: URL, environment: [String], _ body: (Server, _ key: String) async throws -> Void
) async throws {
  var key = ""
  try await withServer(in: folder) { server in
    key = try await createProject(server, "shop")
    try await store([1, 2], server, key: key)
  }
  let made = key
  try await withServer(in: folder, environment: environment) { server in
    try await waitForTheStartPasses(server)
    try await store([3], server, key: made, isRead: !environment.contains("WORKER_OFF=1"))
    try await body(server, made)
  }
}

private func crash(_ pid: Int32) throws -> Data {
  try makeBatch(start: true, exits: [javaCrash(pid: pid, message: "x")])
}

/// Stores the crashes, and waits until the worker, where the server has one, has read them.
private func store(
  _ pids: [Int32], _ server: Server, key: String, isRead: Bool = true
) async throws {
  for pid in pids {
    try #require(try await sendRecords(server, key: key, crash(pid)).status == 200)
  }
  guard isRead else { return }
  try await waitForTheWorker(server)
  try await waitForJournal(server, #""msg":"worker: symbolicated""#, count: pids.count)
}

/// Runs a line of the shell in the folder of the server's database, as somebody does beside vigil.
private func run(_ line: String, in folder: URL) throws {
  try command(["bash", "-euc", line], in: folder)
}

/// The folder's files of a copy, whole or not.
private func copies(in folder: URL) throws -> [String] {
  try FileManager.default.contentsOfDirectory(atPath: folder.path)
    .filter { $0.hasPrefix("saved-") }.sorted()
}

/// Whether the file at `path` is whole by itself, its batches and its reports, as sqlite3 tells of it, which `immutable` keeps
/// from making a log beside it.
private func told(of path: String) throws -> String {
  try command([
    "sqlite3", "-init", "/dev/null", "-readonly", "file:\(path)?immutable=1",
    "PRAGMA integrity_check; SELECT count(*) FROM batches; SELECT count(*) FROM reports",
  ])
}

/// Where vigil has no copy that is surely whole, its lines say this of it and nothing of what goes back.
private let theMaintainerIsAsked = "do not stop vigil, and ask its maintainer"

/// The same of a line that vigil writes as it ends.
private let theMaintainerIsAskedOfTheFiles =
  "vigil has ended, so leave every file as it is, and ask its maintainer"

/// What `told(of:)` answers of a whole database that has the three crashes.
private let theThree = "ok\n3\n3\n"

/// What somebody does to the files of a running vigil's database, a line of the shell.
struct Loss: CustomTestStringConvertible {
  let testDescription: String
  let line: String
  /// The words by which each answer and the journal tell of it.
  let found: String
  /// The line that puts back what was there.
  var back = ":"
  /// Whether the copy is said to be in doubt, as a file is at the database's path.
  var isInDoubt = false

  static let deleted = Loss(
    testDescription: "deleted", line: "rm vigil.db*",
    found: "vigil.db was deleted or moved")
  static let moved = Loss(
    testDescription: "moved", line: "mv vigil.db away.db", found: "vigil.db was deleted or moved",
    back: "mv away.db vigil.db")
  static let replaced = Loss(
    testDescription: "replaced by another database",
    line:
      "sqlite3 -init /dev/null new.db 'CREATE TABLE t(a); INSERT INTO t VALUES (1)'; mv new.db vigil.db",
    found: "vigil.db was replaced by another file", isInDoubt: true)
  static let ofItsLog = Loss(
    testDescription: "its log deleted", line: "rm vigil.db-wal",
    found: "vigil.db-wal was deleted or moved", isInDoubt: true)
}

/// Every row that was answered 200 is in the one copy that vigil makes, and nothing that writes is taken from then on.
@Test(arguments: [Loss.deleted, .moved, .replaced, .ofItsLog])
func aLostDatabaseIsSavedInOneCopyAndTakesNoReport(_ loss: Loss) async throws {
  try await withThreeStored { server, key in
    let agent = try await createToken(server, "daily-agent")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let serverKey = try await createServerKey(server, "shop")
    let bearer = { (token: String) in [(name: "Authorization", value: "Bearer \(token)")] }
    try run(loss.line, in: server.folder)
    let before = try? Data(contentsOf: server.folder.appending(path: "vigil.db"))

    let refused = try await sendRecords(server, key: key, crash(4))
    #expect(refused.status == 503)
    let words = String(decoding: refused.body, as: UTF8.self)
    #expect(words.contains("while vigil had its database open, "), "\(words)")
    #expect(words.contains(loss.found), "\(words)")
    #expect(
      words.contains(
        "do not stop it or restart its machine, move and open none of its files, and put nothing at the path. RUNBOOK.md's"
      ),
      "\(words)")
    try server.clock.advance(seconds: 1)
    let health = try await server.send(.get, "/health")
    #expect(health.status == 503)
    #expect(String(decoding: health.body, as: UTF8.self).contains(loss.found))

    try await waitForJournal(server, #""msg":"database: copied""#)
    let lines = try databaseLines(server)
    #expect(lines.map(\.msg) == ["database: lost", "database: copying", "database: copied"])
    #expect(lines.map(\.level) == ["error", "info", "warning"])
    #expect(lines.first?.found?.contains(loss.found) == true)
    #expect(lines.first?.fix?.contains("A log without its database") == true)
    #expect((lines.last?.doubt != nil) == loss.isInDoubt)
    let copy = try #require(lines.last?.file)
    #expect(try copies(in: server.folder) == [URL(filePath: copy).lastPathComponent])
    #expect(try told(of: copy) == theThree)

    // each other kind of call that writes
    let settings = try await getSettings(server, key: key, settingsCall())
    #expect(settings.status == 503)
    for (path, body) in [
      (sendServerRecordsPath, try serversBatch(textOf: 1)),
      (getServerSettingsPath, try serversSettingsCall()),
    ] {
      let answer = try await server.send(.post, "/" + path, headers: bearer(serverKey), body: body)
      #expect(answer.status == 503, "\(path)")
    }
    let release = try await server.send(
      .post, "/api/v1/releases?project=shop&service=android&version=1&build=1", headers: bearer(ci),
      body: Data(String(repeating: "a", count: 40).utf8))
    #expect(release.status == 503)
    let symbols = try await uploadSymbolFile(
      server, ci: ci, project: "shop", mappingNamed(anrMapID, "a.b -> c:\n"))
    #expect(symbols.status == 503)
    let note = try await server.send(
      .post, "/api/v1/findings/note", headers: bearer(agent),
      body: Data(#"{"id":"1","text":"x"}"#.utf8))
    #expect(note.status == 503)
    // a refusal is JSON whole: the line on the loss, with which a read's answer begins, would leave it unread
    #expect(try errors(note.body).map(\.code) == ["SERVICE_UNAVAILABLE"])
    // a read's answer stands, though its count is written no more
    let status = try await server.send(.get, "/api/v1/status", headers: bearer(agent))
    #expect(status.status == 200)

    // what the tools read is no news from then on, and each answer says so first, as /health does
    let told = try #require(try errors(health.body).first?.detail)
    let called = try await mcpCall(
      server, token: agent, #"{"name":"findings","arguments":{}}"#)
    for answer in [String(decoding: status.body, as: UTF8.self), called.text] {
      let lines = answer.split(separator: "\n", omittingEmptySubsequences: false)
      #expect(lines.first.map(String.init) == told, "\(answer)")
      #expect(lines.dropFirst().first?.isEmpty == false, "\(answer)")
    }

    // what comes back lacks what was written since
    try run(loss.back, in: server.folder)
    #expect(try await sendRecords(server, key: key, crash(4)).status == 503)
    try server.clock.advance(seconds: 1)
    #expect(try await server.send(.get, "/health").status == 503)
    // a refusal is told once, by the line of the loss
    let others = try server.journal().filter {
      $0.contains("api: unexpected") || $0.contains("ingest: refused")
        || $0.contains("api: refused") || $0.contains(": stopped")
    }
    #expect(others.isEmpty, "\(others)")
    #expect(try databaseLines(server).count == 3)

    try server.askToStop()
    #expect(try await server.end() == .exited(0))
    #expect(try copies(in: server.folder) == [URL(filePath: copy).lastPathComponent])
    if loss.back == ":" {
      let after = try? Data(contentsOf: server.folder.appending(path: "vigil.db"))
      #expect(after == before, "the file at the path is another's")
    }
  }
}

/// A call that brings a body.
enum BringsABody: CaseIterable {
  case batch, serversBatchWithAnError, symbolFile
}

/// The copy needs the room of the disk that the body would take. The call is the first to come after the loss, and the folder of
/// the bodies takes no file, so one that is written before the look at the database's files fails with a 500.
@Test(arguments: BringsABody.allCases)
func aBodyThatComesOnceTheDatabaseIsLostIsWrittenNowhere(_ call: BringsABody) async throws {
  try await withThreeStored { server, key in
    let ci = try await createToken(server, "release-step", scope: "ci")
    let serverKey = try await createServerKey(server, "shop")
    try run("chmod -R a-w blobs; rm vigil.db*", in: server.folder)
    let answer: Response
    do {
      answer =
        switch call {
        case .batch: try await sendRecords(server, key: key, crash(4))
        case .serversBatchWithAnError:
          try await server.send(
            .post, "/" + sendServerRecordsPath,
            headers: [(name: "Authorization", value: "Bearer \(serverKey)")],
            body: try serversBatch(textOf: 1, isAnError: true))
        case .symbolFile:
          try await uploadSymbolFile(
            server, ci: ci, project: "shop", mappingNamed(anrMapID, "a.b -> c:\n"))
        }
    } catch {
      try run("chmod -R u+w blobs", in: server.folder)
      throw error
    }
    try run("chmod -R u+w blobs", in: server.folder)
    let words = String(decoding: answer.body, as: UTF8.self)
    #expect(answer.status == 503, "\(words)")
    #expect(words.contains("vigil.db was deleted or moved"), "\(words)")
  }
}

/// Of a file whose pages are gone vigil makes no copy that has less, and has its maintainer asked. Where a read or a write failed
/// of it none is begun, as that would let go of the rows in the memory of the connection that writes it; one that a person asks
/// for then fails.
@Test(arguments: [
  Loss(
    testDescription: "emptied", line: "truncate -s 0 vigil.db", found: "vigil.db was emptied"),
  Loss(
    testDescription: "written over",
    line: "head -c $(stat -c %s vigil.db) /dev/urandom > noise; cp noise vigil.db",
    found: "whose file was written over or cut"),
  Loss(
    testDescription: "cut", line: "truncate -s 8192 vigil.db",
    found: "whose file was written over or cut"),
])
func aDatabaseWhosePagesAreGoneIsSaidToBeSoAndNoSmallerCopyIsMade(_ loss: Loss) async throws {
  try await withThreeStored { server, key in
    try run(loss.line, in: server.folder)
    let refused = try await sendRecords(server, key: key, crash(4))
    #expect(refused.status == 503)
    #expect(String(decoding: refused.body, as: UTF8.self).contains(loss.found))
    try server.clock.advance(seconds: 1)
    #expect(try await server.send(.get, "/health").status == 503)

    try await waitForJournal(server, #""msg":"database: not copied""#)
    let lines = try databaseLines(server)
    let isBegun = lines.first?.error == nil
    #expect(
      lines.map(\.msg) == ["database: lost"] + (isBegun ? ["database: copying"] : [])
        + ["database: not copied"])
    #expect(lines.first?.found?.contains(loss.found) == true)
    // a copy's name is of its second
    try server.clock.advance(seconds: 1)
    try server.askForACopy()
    try await waitForJournal(server, #""msg":"database: not copied""#, count: 2)
    let asked = try databaseLines(server).dropFirst(lines.count)
    #expect(asked.map(\.msg) == ["database: copying", "database: not copied"])
    for line in [lines.last, asked.last] {
      let fix = try #require(line?.fix)
      #expect(fix.contains(theMaintainerIsAsked), "\(fix)")
      #expect(!fix.contains("systemctl kill"), "\(fix)")
    }
    #expect(try copies(in: server.folder) == [])
  }
}

/// What became of a file that was written over, before a read met that.
enum AfterItWasWrittenOver: CaseIterable {
  case itStayed, itWasMoved
  /// And vigil found it and made its copy, whose line says no doubt.
  case itWasFoundMoved
  /// And vigil found it, and its copy still waits for the writes under way, as the lever has it.
  case itWasFoundMovedAndNoCopyIsBegun

  var isFoundFirst: Bool { self == .itWasFoundMoved || self == .itWasFoundMovedAndNoCopyIsBegun }

  /// What vigil's journal says by itself before the read that fails.
  var linesBefore: [String] {
    switch self {
    case .itStayed, .itWasMoved: ["database: lost"]
    case .itWasFoundMoved: ["database: lost", "database: copying", "database: copied"]
    case .itWasFoundMovedAndNoCopyIsBegun: ["database: lost", "database: copying"]
    }
  }
}

/// What has vigil make the copy that it left out.
enum HasACopyMade: CaseIterable {
  case aPerson, aStop
}

/// Where a file is written over by an older one that is sound, a copy succeeds and lacks rows, and only a read that met it
/// shows it. vigil makes none by itself from then on, runs on, and its last line and /health say so, also after a copy of which
/// nothing was said, and where it had begun to wait for one. One is made where a person asks, or where vigil is stopped, as its memory ends with it, and its line says
/// the doubt, and so it does where the file was moved after that.
@Test(arguments: AfterItWasWrittenOver.allCases, HasACopyMade.allCases)
func ofAFileThatWasWrittenOverACopyIsMadeWhereAPersonAsksOrAtTheStopAndIsInDoubt(
  _ then: AfterItWasWrittenOver, _ by: HasACopyMade
) async throws {
  let isMoved = then != .itStayed
  try await withFolder { folder in
    let database = folder.appending(path: "vigil.db").path
    func rows(_ file: String, _ sql: String) throws -> String {
      try command(["sqlite3", "-init", "/dev/null", "-readonly", file, sql])
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var token = ""
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await store([1, 2], server, key: key)
      token = try await createToken(server, "daily-agent")
    }
    let agent = [(name: "Authorization", value: "Bearer \(token)")]
    let pages = try rows(
      database,
      "SELECT rootpage - 1 FROM sqlite_schema WHERE name IN ('api_tokens', 'reports') AND type = 'table' "
        + "AND 4096 = (SELECT page_size FROM pragma_page_size)"
    ).split(separator: "\n")
    try #require(pages.count == 2, "the tables' pages are \(pages)")
    let lever = folder.appending(path: "lever")
    let settings = ["DATABASE_FAILS_WHILE=\(lever.path)"]
    try await withServer(in: folder, environment: settings) { server in
      try await waitForTheStartPasses(server)
      // the pages as they were before the token and the reports: a table's, of no row, while an index names each row still
      for page in pages {
        try run(
          #"(printf '\r\0\0\0\0\20\0\0'; head -c 4088 /dev/zero) | dd of=vigil.db bs=4096 "#
            + "seek=\(page) conv=notrunc iflag=fullblock status=none", in: folder)
      }
      if isMoved { try run("mv vigil.db away.db", in: folder) }
      if then.isFoundFirst {
        if then == .itWasFoundMovedAndNoCopyIsBegun {
          try Data("copy held".utf8).write(to: lever)
        }
        try server.clock.advance(seconds: 1)
        #expect(try await server.send(.get, "/health").status == 503)
        let last = try #require(then.linesBefore.last)
        try await waitForJournal(server, "\"msg\":\"\(last)\"")
        #expect(try databaseLines(server).last?.doubt == nil)
      }
      #expect(try await server.send(.get, "/api/v1/status", headers: agent).status == 503)
      if then == .itWasFoundMovedAndNoCopyIsBegun {
        try FileManager.default.removeItem(at: lever)
      }
      try await waitForJournal(server, #""msg":"database: not copied""#)
      let byItself = try databaseLines(server)
      #expect(byItself.map(\.msg) == then.linesBefore + ["database: not copied"])
      #expect(try copies(in: folder).count == (then == .itWasFoundMoved ? 1 : 0))
      // SQLite's own words, which `database: lost` has only where the read failed first
      let error = try #require(byItself.last?.error)
      #expect(error.contains("malformed"), "\(error)")
      let fix = try #require(byItself.last?.fix)
      #expect(fix.contains(theMaintainerIsAsked), "\(fix)")
      #expect(!fix.contains("systemctl kill"), "\(fix)")

      switch by {
      case .aPerson:
        // an answer of /health stands for its second, and a copy that a person asks for has the name of its own
        try server.clock.advance(seconds: 1)
        let health = try await server.send(.get, "/health")
        #expect(health.status == 503)
        let told = String(decoding: health.body, as: UTF8.self)
        #expect(
          told.contains("and makes no copy by itself, as that lets go of these rows"), "\(told)")
        try server.askForACopy()
        try await waitForJournal(
          server, #""msg":"database: copied""#, count: then == .itWasFoundMoved ? 2 : 1)
      case .aStop:
        // in the second of the copy before, where one was made
        try server.askToStop()
        #expect(try await server.end() == .exited(0))
      }
      let lines = try databaseLines(server)
      #expect(lines.first?.found?.contains("vigil.db was deleted or moved") == isMoved)
      if !then.isFoundFirst {
        #expect(lines.first?.found?.contains("whose file was written over or cut") == true)
        #expect(lines.first?.error?.contains("malformed") == true, "\(lines)")
      }
      #expect(
        lines.dropFirst(byItself.count).map(\.msg) == ["database: copying", "database: copied"])
      let copied = try #require(lines.last)
      let doubt = try #require(copied.doubt, "\(copied)")
      let why =
        isMoved
        ? "a read or a write failed as on a file that was written over or cut"
        : "the database's file is still at its path and may have been written over or cut"
      #expect(doubt.hasPrefix("\(why), so this copy may lack rows"), "\(doubt)")
      let isAsked = by == .aStop ? theMaintainerIsAskedOfTheFiles : theMaintainerIsAsked
      #expect(doubt.contains("it does not go back: \(isAsked)"), "\(doubt)")
      let copy = try #require(copied.file)
      #expect(try rows(copy, "SELECT count(*) FROM api_tokens NOT INDEXED") == "0")
      let named = lines.filter { $0.msg == "database: copied" }.compactMap(\.file)
        .map { URL(filePath: $0).lastPathComponent }
      #expect(try copies(in: folder) == named, "each copy stays, the newest last")
    }
  }
}

/// When another file comes to the path of a database that was found gone.
enum AnotherFileComes: CaseIterable {
  case beforeTheCopyIsMade, beforeASecondCopyIsAskedFor
}

/// What is left of vigil's log once a program that read another file at the database's path with it has closed. One build of
/// `sqlite3` deletes the log as it closes and another leaves it, so the tests have each leave it, by `no_ckpt_on_close`, and
/// delete it themselves for the other state.
enum LogAfterAnotherProgram: CaseIterable {
  case stays, isDeleted

  /// The line of the shell, given in the database's folder, that has the program move the log's rows into the file there. It
  /// fails where the log or its index did not outlast the program.
  var line: String {
    "sqlite3 -init /dev/null -cmd '.dbconfig no_ckpt_on_close on' vigil.db 'PRAGMA wal_checkpoint' && "
      + (self == .stays
        ? "test -e vigil.db-wal -a -e vigil.db-shm" : "rm vigil.db-wal vigil.db-shm")
  }
}

/// A program that opens that file moves the log's rows into it, and leaves the log or deletes it as it closes: the copy made after
/// that lacks them, whole by its check. What was found first says nothing of that file. The lever keeps vigil waiting with the copy.
@Test(arguments: AnotherFileComes.allCases, LogAfterAnotherProgram.allCases)
func aCopyIsInDoubtByAFileThatComesOnceTheLossWasFound(
  _ comes: AnotherFileComes, _ log: LogAfterAnotherProgram
) async throws {
  try await withFolder { outer in
    let lever = outer.appending(path: "lever")
    try await withThreeStored(in: outer, environment: ["DATABASE_FAILS_WHILE=\(lever.path)"]) {
      server, key in
      if comes == .beforeTheCopyIsMade { try Data("copy held".utf8).write(to: lever) }
      try run("mv vigil.db away.db", in: server.folder)
      #expect(try await sendRecords(server, key: key, crash(4)).status == 503)
      if comes == .beforeASecondCopyIsAskedFor {
        try await waitForJournal(server, #""msg":"database: copied""#)
        let first = try #require(try databaseLines(server).last)
        #expect(first.doubt == nil)
        #expect(try told(of: try #require(first.file)) == theThree)
      } else {
        try await waitForJournal(server, #""msg":"database: copying""#)
      }
      try run("cp away.db vigil.db; \(log.line)", in: server.folder)
      if comes == .beforeASecondCopyIsAskedFor {
        // a copy's name is of its second
        try server.clock.advance(seconds: 1)
        try server.askForACopy()
        try await waitForJournal(server, #""msg":"database: copied""#, count: 2)
      } else {
        try FileManager.default.removeItem(at: lever)
        try await waitForJournal(server, #""msg":"database: copied""#)
      }
      let copied = try #require(try databaseLines(server).last)
      #expect(
        copied.doubt?.hasPrefix(
          "another file is at the database's path, and a program that opened it may have taken rows of the log, so this copy may"
        ) == true, "\(copied)")
      #expect(try told(of: try #require(copied.file)) == "ok\n2\n2\n")
    }
  }
}

/// A file that is lost while a stop waits for a request under way, after which nothing writes but the close.
@Test func aDatabaseLostDuringAStopIsSavedBeforeItIsClosed() async throws {
  // the worker's own write at the signal would find the loss
  try await withThreeStored(environment: ["WORKER_OFF=1"]) { server, key in
    let headers = [(name: "Authorization", value: "Bearer \(key)")]
    try await server.whilePosting("/v1/SendRecords", declaringBytes: 1_000, headers: headers) {
      try server.askToStop()
      try run("rm vigil.db*", in: server.folder)
    }
    #expect(try await server.end() == .exited(0))
    let last = try #require(try databaseLines(server).last)
    #expect(last.msg == "database: copied")
    #expect(try told(of: try #require(last.file)) == theThree)
  }
}

/// A folder that takes no file, as a full disk, is not tried again until the operator asks, by the line's own command.
@Test func aCopyThatFailedIsMadeAgainWhereTheOperatorAsks() async throws {
  try await withThreeStored { server, key in
    let folder = server.folder
    try run("mkdir away; mv vigil.db away; chmod 0555 .", in: folder)
    do {
      #expect(try await sendRecords(server, key: key, crash(4)).status == 503)
      try await waitForJournal(server, #""msg":"database: not copied""#)
    } catch {
      try run("chmod 0755 .", in: folder)
      throw error
    }
    try run("chmod 0755 .", in: folder)
    let failed = try #require(try databaseLines(server).last)
    #expect(failed.level == "error")
    #expect(failed.fix?.contains("`systemctl kill --signal=SIGUSR1 vigil`") == true, "\(failed)")
    #expect(try copies(in: folder) == [])

    // nothing tries again by itself: a refused batch neither
    #expect(try await sendRecords(server, key: key, crash(4)).status == 503)
    #expect(try databaseLines(server).count == 3)

    for made in 1...2 {
      // the copy's name is of the clock's second, and no name is written over
      try server.clock.advance(seconds: 1)
      try server.askForACopy()
      try await waitForJournal(server, #""msg":"database: copied""#, count: made)
    }
    let whole = try databaseLines(server).filter { $0.msg == "database: copied" }.compactMap(\.file)
    #expect(Set(whole).count == 2)
    for copy in whole { #expect(try told(of: copy) == theThree) }

    // one more in the second of the last: that copy stays, and is no fault to mend
    try server.askForACopy()
    try await waitForJournal(server, #""msg":"database: not copied""#, count: 2)
    let refused = try #require(try databaseLines(server).last)
    let last = try #require(whole.last)
    #expect(refused.error == "something is at \(last) already, and is not written over")
    let fix = try #require(refused.fix)
    #expect(fix.contains("leave that file as it is"), "\(fix)")
    #expect(fix.contains("`systemctl kill --signal=SIGUSR1 vigil` given again"), "\(fix)")
    #expect(!fix.contains("mend"), "\(fix)")
    #expect(try told(of: last) == theThree)
  }
}

/// A vigil whose database is whole makes no copy by the signal, says so, and goes on.
@Test func aSignalToAWholeDatabaseMakesNoCopy() async throws {
  try await withThreeStored { server, key in
    try server.askForACopy()
    try await waitForJournal(server, #""msg":"database: not copied""#)
    #expect(try databaseLines(server).map(\.msg) == ["database: not copied"])
    #expect(try copies(in: server.folder) == [])
    #expect(try await sendRecords(server, key: key, crash(4)).status == 200)
  }
}

/// systemd's kill would end the last that has the lost file: while a copy is under way, and after it, the watchdog is fed, and
/// a stop asks for the time that the copy takes. The lever keeps vigil waiting with the copy before it is written.
@Test func aLongCopyFeedsTheWatchdogAndAStopWaitsForIt() async throws {
  try await withFolder { folder in
    let lever = folder.appending(path: "lever")
    try await withFakeNotifySocket(in: folder) { notify in
      let settings = ["NOTIFY_SOCKET=\(notify.path)", "DATABASE_FAILS_WHILE=\(lever.path)"]
      try await withServer(in: folder, environment: settings) { server in
        let key = try await createProject(server, "shop")
        let agent = try await createToken(server, "daily-agent")
        try await store([1, 2, 3], server, key: key)
        try Data("copy held".utf8).write(to: lever)
        try run("rm vigil.db", in: folder)
        #expect(try await sendRecords(server, key: key, crash(4)).status == 503)

        let ofACopy = "EXTEND_TIMEOUT_USEC=60000000\nWATCHDOG=1"
        func waitForMore(_ state: String) async throws {
          let had = notify.taken.count { $0 == state }
          let isFed = try await becomesTrue { notify.taken.count { $0 == state } >= had + 2 }
          #expect(isFed, "\(notify.taken)")
        }
        try await waitForMore(ofACopy)
        let status = try await server.send(
          .get, "/api/v1/status", headers: [(name: "Authorization", value: "Bearer \(agent)")])
        #expect(status.status == 200, "a read while the copy waits")
        try server.askToStop()
        try await waitForMore(ofACopy)
        #expect(try databaseLines(server).map(\.msg) == ["database: lost", "database: copying"])

        try FileManager.default.removeItem(at: lever)
        #expect(try await server.end() == .exited(0))
        let last = try #require(try databaseLines(server).last)
        #expect(last.msg == "database: copied")
        #expect(try told(of: try #require(last.file)) == theThree)
      }
    }
  }
}

/// A copy that was left out is made last, once the requests under way have ended, which can take longer than systemd waits for a
/// stop: it is asked for the time from the first. Of a file whose pages are gone that copy fails, and what a person does then is
/// said of a vigil that has ended.
@Test func aStopWaitsForTheCopyThatWasLeftOutFromItsSignalOn() async throws {
  try await withFolder { folder in
    try await withFakeNotifySocket(in: folder) { notify in
      try await withServer(in: folder, environment: ["NOTIFY_SOCKET=\(notify.path)"]) { server in
        let key = try await createProject(server, "shop")
        try await waitForTheStartPasses(server)
        let headers = [(name: "Authorization", value: "Bearer \(key)")]
        try await server.whilePosting("/v1/SendRecords", declaringBytes: 1_000, headers: headers) {
          try run(
            "head -c $(stat -c %s vigil.db) /dev/urandom > noise; cp noise vigil.db", in: folder)
          #expect(try await sendRecords(server, key: key, crash(4)).status == 503)
          try await waitForJournal(server, #""msg":"database: not copied""#)
          try server.askToStop()
          let ofACopy = "EXTEND_TIMEOUT_USEC=60000000\nWATCHDOG=1"
          let had = notify.taken.count { $0 == ofACopy }
          let isAsked = try await becomesTrue { notify.taken.count { $0 == ofACopy } >= had + 2 }
          #expect(isAsked, "\(notify.taken)")
          #expect(
            try databaseLines(server).map(\.msg) == ["database: lost", "database: not copied"])
        }
        #expect(try await server.end() == .exited(0))
        let lines = try databaseLines(server).dropFirst(2)
        #expect(lines.map(\.msg) == ["database: copying", "database: not copied"])
        let fix = try #require(lines.last?.fix)
        #expect(fix.contains(theMaintainerIsAskedOfTheFiles), "\(fix)")
        #expect(!fix.contains("do not stop vigil"), "\(fix)")
      }
    }
  }
}

/// The copy being there, the ticks go on feeding the watchdog, and neither they nor the worker write a line.
@Test func theWatchdogIsFedAndTheJournalStillOnceTheCopyIsThere() async throws {
  try await withFolder { folder in
    try await withFakeNotifySocket(in: folder) { notify in
      try await withServer(in: folder, environment: ["NOTIFY_SOCKET=\(notify.path)"]) { server in
        let key = try await createProject(server, "shop")
        try await waitForTheStartPasses(server)
        try await store([1, 2, 3], server, key: key)
        try run("rm vigil.db", in: folder)
        // the daily pass is due by then, whose write finds the loss where no call comes
        try server.clock.advance(seconds: 25 * hourSeconds)
        try await waitForJournal(server, #""msg":"database: copied""#)
        let had = (
          lines: try server.journal().count, fed: notify.taken.count { $0 == "WATCHDOG=1" }
        )
        let isFed = try await becomesTrue {
          notify.taken.count { $0 == "WATCHDOG=1" } >= had.fed + 3
        }
        #expect(isFed, "\(notify.taken)")
        let since = Array(try server.journal().dropFirst(had.lines))
        #expect(since == [])
      }
    }
  }
}

/// A copy of a lost database would go unseen in a folder whose names vigil cannot read, so a start on one is refused by words,
/// whether a database is there or not.
@Test(arguments: [true, false])
func aStartInAFolderWhoseNamesCannotBeReadIsRefusedByWords(_ hasADatabase: Bool) async throws {
  try await withServer { server in
    let folder = server.folder.appending(path: "unread")
    let files = FileManager.default
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    let path = folder.appending(path: "vigil.db").path
    let settings = ["DATABASE_PATH=\(path)", "BLOB_DIR="]
    if hasADatabase {
      let made = try await server.run(["init"], environment: settings)
      #expect(made.end == .exited(0), "\(made.stderr)")
    }
    try run("chmod 0300 unread", in: server.folder)
    let refused = try await server.run(["serve"], environment: settings)
    try run("chmod 0700 unread", in: server.folder)
    #expect(refused.end == .exited(2), "\(refused.stderr)")
    #expect(
      refused.stderr.contains(
        "vigil: DATABASE_PATH is \(path), and the names in its directory cannot be read ("),
      "\(refused.stderr)")
    #expect(refused.stderr.contains("(chmod u+rwx)"), "\(refused.stderr)")
  }
}

/// The rows of a saved copy may name files that the database made since does not, and whose project's id is another's there: no
/// start deletes one and no `project delete` runs until the copy is gone from beside the database.
@Test func theSymbolFilesOfASavedCopyStayAsLongAsItLiesThere() async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      _ = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      let upload = try await uploadSymbolFile(
        server, ci: ci, project: "shop", mappingNamed(anrMapID, "a.b -> c:\n"))
      #expect(upload.status == 200)
      try run("rm vigil.db*", in: folder)
      try server.clock.advance(seconds: 1)
      #expect(try await server.send(.get, "/health").status == 503)
      try await waitForJournal(server, #""msg":"database: copied""#)
    }
    let copy = try #require(try copies(in: folder).first)
    try await withServer(in: folder, clockOffsetSeconds: 1) { server in
      #expect(try blobFiles(server).count == 1)
      #expect(
        try databaseLines(server).map(\.msg) == ["database: copy not restored"], "a new database")
      _ = try await createProject(server, "another")
      let refused = try await server.run(["project", "delete", "another"])
      #expect(refused.end == .exited(2), "\(refused.stdout)")
      let start = "vigil: nothing of another is deleted: a vigil that lost its database saved "
      #expect(refused.stderr.hasPrefix(start), "\(refused.stderr)")
      #expect(refused.stderr.contains("/\(copy), whose rows may name files"), "\(refused.stderr)")
      #expect(
        refused.stderr.contains(
          "; the copy may hold another's data too, which this command never deletes: the copy itself is deleted by hand once "
            + "nobody goes back to it"), "\(refused.stderr)")
      #expect(try blobFiles(server).count == 1)
      #expect(try await server.run(["key", "list", "another"]).end == .exited(0))

      // a part of a copy, as one that is being written has
      try run("mv \(copy) \(copy).unfinished", in: folder)
      let isRefusedStill = try await server.run(["project", "delete", "another"])
      #expect(isRefusedStill.stderr.contains("\(copy).unfinished,"), "\(isRefusedStill.stderr)")
      #expect(try blobFiles(server).count == 1)
    }
    try await withServer(in: folder, clockOffsetSeconds: 1) { server in
      #expect(try blobFiles(server).count == 1)
      #expect(try databaseLines(server).map(\.msg) == ["database: copy not restored"])
      try run("rm \(copy).unfinished", in: folder)
      let deleted = try await server.run(["project", "delete", "another"])
      #expect(deleted.end == .exited(0), "\(deleted.stderr)")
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
    let database = folder.appending(path: "vigil.db").path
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
