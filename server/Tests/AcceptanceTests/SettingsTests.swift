import Foundation
import Testing
import VigilHarness
import VigilServer

@testable import AcceptanceFixtures

/// What a command ends with whose DATABASE_PATH has no database file, an empty one or a log alone: deploy/vigil.service names it
/// for systemd to make no other start.
let noDatabaseIsThere = ChildEnd.exited(66)

@Test func aSettingServeCannotStartOnIsRefusedNamingItAndItsFix() async throws {
  try await withServer { server in
    let folder = server.folder
    let files = FileManager.default
    let closed = folder.appending(path: "closed")
    try files.createDirectory(at: closed, withIntermediateDirectories: true)
    // a database there, so what is refused is the directory SQLite keeps its -wal and -shm in
    try files.copyItem(
      at: folder.appending(path: "vigil.db"), to: closed.appending(path: "vigil.db"))
    try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: closed.path)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed.path) }
    let noDatabase = folder.appending(path: "notes.txt")
    try Data(String(repeating: "these are not a database's pages\n", count: 200).utf8).write(
      to: noDatabase)
    let unmade = folder.appending(path: "unmade.db")
    try Data().write(to: unmade)
    let pipe = folder.appending(path: "pipe")
    try #require(unsafe mkfifo(pipe.path, 0o600) == 0)
    // a link to itself, and one to a file that is gone
    let loop = folder.appending(path: "loop").path
    try files.createSymbolicLink(atPath: loop, withDestinationPath: loop)
    let astray = folder.appending(path: "astray").path
    let gone = folder.appending(path: "gone/vigil.db").path
    try files.createSymbolicLink(atPath: astray, withDestinationPath: gone)
    // a folder that may not be entered, so nobody sees whether a database is in it
    let locked = folder.appending(path: "locked")
    try files.createDirectory(at: locked, withIntermediateDirectories: false)
    try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
    let otherSchema = folder.appending(path: "other-schema.db")
    var database = try Data(contentsOf: folder.appending(path: "vigil.db"))
    // the low byte of PRAGMA user_version in SQLite's file header
    database[63] = 2
    try database.write(to: otherSchema)
    let readOnly = folder.appending(path: "read-only.db")
    try files.copyItem(at: folder.appending(path: "vigil.db"), to: readOnly)
    try files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: readOnly.path)
    // takes the probe file every command writes, and cannot be opened to lock
    let unreadable = folder.appending(path: "unreadable")
    try files.createDirectory(at: unreadable, withIntermediateDirectories: false)
    try files.setAttributes([.posixPermissions: 0o300], ofItemAtPath: unreadable.path)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreadable.path) }
    // a database and blobs no serve runs on: what is refused is the address alone
    let own = folder.appending(path: "own")
    try files.createDirectory(
      at: own.appending(path: "blobs"), withIntermediateDirectories: true)
    try files.copyItem(at: folder.appending(path: "vigil.db"), to: own.appending(path: "vigil.db"))
    let empty = folder.appending(path: "empty")
    try files.createDirectory(at: empty, withIntermediateDirectories: false)
    let alone = ["DATABASE_PATH=\(own.path)/vigil.db", "BLOB_DIR=\(own.path)/blobs"]
    let port = try #require(server.url.port)
    let cases: [(settings: [String], words: [String])] = [
      (["DATABASE_PATH="], ["DATABASE_PATH is required"]),
      (
        ["DATABASE_PATH=\(empty.path)/vigil.db", "BLOB_DIR="],
        ["DATABASE_PATH is \(empty.path)/vigil.db, where no database is", "vigil-admin init"]
      ),
      (
        ["DATABASE_PATH=\(folder.path)/absent/vigil.db"],
        [
          "DATABASE_PATH is \(folder.path)/absent/vigil.db", "where no database is",
          "vigil-admin init",
        ]
      ),
      (
        ["DATABASE_PATH=\(folder.path)"],
        ["DATABASE_PATH is \(folder.path), a directory's path", "\(folder.path)/vigil.db"]
      ),
      (
        ["DATABASE_PATH=\(closed.path)/vigil.db"],
        [
          "DATABASE_PATH is \(closed.path)/vigil.db", "cannot write the directory",
          "chmod u+rwx", "chown this one",
        ]
      ),
      (
        ["DATABASE_PATH=\(noDatabase.path)"],
        [
          "DATABASE_PATH is \(noDatabase.path)", "not a database vigil made",
          "to start on an empty one, move it to another folder, and with it the -wal, the -journal and the -lost",
          "then run `vigil-admin init`",
        ]
      ),
      (
        ["DATABASE_PATH=\(own.path)/vigil.db/"],
        [
          "DATABASE_PATH is \(own.path)/vigil.db/, a directory's path: name the SQLite file in it, "
            + "\(own.path)/vigil.db/vigil.db"
        ]
      ),
      (
        ["DATABASE_PATH=/etc/hosts"],
        [
          "DATABASE_PATH is /etc/hosts",
          "cannot write the file: where it is vigil's database, chown it",
          "or else give that database's path",
        ]
      ),
      (
        ["DATABASE_PATH=\(unmade.path)"],
        [
          "DATABASE_PATH is \(unmade.path), an empty file and no database",
          "Where a database was there, read RUNBOOK.md's",
          "is made or moved. Else name vigil's own file",
          "with it the -wal, the -journal and the -lost where they stand beside it, as the first two may hold a database's last writes",
        ]
      ),
      (
        ["DATABASE_PATH=\(pipe.path)"],
        ["DATABASE_PATH is \(pipe.path)", "a pipe is there", "give the path of a file on disk"]
      ),
      (
        ["DATABASE_PATH=/dev/null"],
        ["DATABASE_PATH is /dev/null", "a device is there", "give the path of a file on disk"]
      ),
      (
        ["DATABASE_PATH=\(noDatabase.path)/vigil.db"],
        [
          "DATABASE_PATH is \(noDatabase.path)/vigil.db",
          "a file stands at \(noDatabase.path), where a directory is wanted",
        ]
      ),
      (
        ["DATABASE_PATH=\(loop)"],
        [
          "DATABASE_PATH is \(loop)", "a link to \(loop), which leads round in a circle",
          "take it away (`rm \(loop)`)",
        ]
      ),
      (
        ["DATABASE_PATH=\(astray)"],
        [
          "DATABASE_PATH is \(astray)",
          "a link to \(gone), which leads to nothing: give the path it was to lead to",
          "is its disk mounted?", "where the link itself is wrong, take it away (`rm \(astray)`)",
        ]
      ),
      (
        ["DATABASE_PATH=\(locked.path)/vigil.db"],
        [
          "DATABASE_PATH is \(locked.path)/vigil.db", "cannot look at \(locked.path)/vigil.db",
          "Permission denied", "`namei -l \(locked.path)/vigil.db`",
          "chown that directory to that user (chmod u+rwx) where it is vigil's alone",
        ]
      ),
      (
        ["BLOB_DIR=\(locked.path)/blobs"],
        [
          "BLOB_DIR is \(locked.path)/blobs", "cannot look at \(locked.path)/blobs",
          "chown that directory to that user (chmod u+rwx)",
        ]
      ),
      (
        ["DATABASE_PATH=\(otherSchema.path)"],
        ["DATABASE_PATH is \(otherSchema.path)", "a database of schema 2", "reads schema 1 alone"]
      ),
      (
        ["DATABASE_PATH=\(readOnly.path)"],
        [
          "DATABASE_PATH is \(readOnly.path)", "cannot write the file",
          "chown it to the user vigil runs as (chmod u+rw)",
        ]
      ),
      (
        ["BLOB_DIR=\(closed.path)"],
        [
          "BLOB_DIR is \(closed.path)", "cannot write", "chmod u+rwx",
          "by ReadWritePaths= in a drop-in of vigil.service, then run `systemctl daemon-reload` (RUNBOOK.md, Install "
            + "step 3)",
        ]
      ),
      (
        ["BLOB_DIR=\(folder.path)/absent-blobs"],
        [
          "BLOB_DIR is \(folder.path)/absent-blobs", "does not exist", "vigil-admin init",
          "`runuser -u <user> -- mkdir -p -m 0750 \(folder.path)/absent-blobs`",
        ]
      ),
      (
        ["BLOB_DIR=\(astray)"],
        [
          "BLOB_DIR is \(astray)", "a link to \(gone), which leads to nothing",
          "is its disk mounted?",
        ]
      ),
      (
        ["BLOB_DIR=\(noDatabase.path)"],
        ["BLOB_DIR is \(noDatabase.path)", "cannot write", "ReadWritePaths="]
      ),
      (
        ["BLOB_DIR=\(unreadable.path)"],
        ["BLOB_DIR is \(unreadable.path)", "cannot lock", "chmod u+rwx"]
      ),
      (["LISTEN_ADDR=127.0.0.1"], ["LISTEN_ADDR is 127.0.0.1, not <host>:<port>"]),
      (["LISTEN_ADDR=:9003"], ["LISTEN_ADDR is :9003, not <host>:<port>"]),
      (["LISTEN_ADDR=127.0.0.1:99999"], ["LISTEN_ADDR is 127.0.0.1:99999", "0 to 65535"]),
      (
        ["LISTEN_ADDR=127.0.0.1:\(port)"] + alone,
        ["LISTEN_ADDR is 127.0.0.1:\(port)", "already listens", "ss -ltnp"]
      ),
      (
        ["LISTEN_ADDR=no-such-host.invalid:0"] + alone,
        ["LISTEN_ADDR is no-such-host.invalid:0", "names no address of this machine"]
      ),
      (
        ["CLOCK_FILE=/nowhere"],
        ["CLOCK_FILE is /nowhere, which cannot be read", "leave CLOCK_FILE"]
      ),
      (["WORKER_OFF=true"], ["WORKER_OFF is true, not 1: leave it out"]),
      (["DATABASE_FAILS_WHILE=relative"], ["DATABASE_FAILS_WHILE is relative, not an absolute"]),
      (["READING_HELD_WHILE=relative"], ["READING_HELD_WHILE is relative, not an absolute"]),
      (
        ["CALLER_ADDRESS_HEADER=Vigil Caller:"] + alone,
        [
          "CALLER_ADDRESS_HEADER is Vigil Caller:, which is no header's name: give the name",
          "(Vigil-Caller; RUNBOOK.md, Install step 4), or leave it out",
        ]
      ),
      (
        ["CALLER_ADDRESS_HEADER=x-forwarded-for"] + alone,
        ["CALLER_ADDRESS_HEADER is x-forwarded-for, which vigil does not read"]
      ),
      (["LOG_LEVEL=verbose"], ["LOG_LEVEL is verbose, not one of trace, debug"]),
    ]
    let withNoDatabase = [
      "\(empty.path)/vigil.db", "\(folder.path)/absent/vigil.db", unmade.path,
      "\(noDatabase.path)/vigil.db", astray,
    ].map { "DATABASE_PATH=\($0)" }
    for (settings, words) in cases {
      let run = try await server.run(["serve"], environment: settings)
      let end = settings.contains(where: withNoDatabase.contains) ? noDatabaseIsThere : .exited(2)
      #expect(run.end == end, "\(settings): \(run.stderr)")
      for part in words {
        #expect(run.stderr.contains(part), "\(settings) lacks \(part): \(run.stderr)")
      }
      #expect(run.stderr.hasPrefix("vigil: "), "\(settings): \(run.stderr)")
    }
    // a start makes no database, and changes none that it refuses
    #expect(try files.contentsOfDirectory(atPath: empty.path) == [])
    #expect(try Data(contentsOf: otherSchema) == database)
    // IPv6's brackets hold the host's colons: the port is what follows the last one, here one past the range
    let bracketed = try await server.run(["serve"], environment: ["LISTEN_ADDR=[::1]:99999"])
    #expect(
      bracketed.stderr.contains("LISTEN_ADDR is [::1]:99999: a port is 0 to 65535"),
      "\(bracketed.stderr)")
  }
}

@Test func projectCreateNeedsAPublicURLAppsCanReach() async throws {
  try await withServer { server in
    for (setting, words) in [
      ("PUBLIC_URL=", "PUBLIC_URL is required"),
      ("PUBLIC_URL=junk", "PUBLIC_URL is junk, not an http or https URL"),
      ("PUBLIC_URL=ftp://vigil.example", "not an http or https URL"),
      ("PUBLIC_URL=https://", "not an http or https URL"),
    ] {
      let run = try await server.run(["project", "create", "shop"], environment: [setting])
      #expect(run.end == .exited(2), "\(setting): \(run.stderr)")
      #expect(run.stderr.contains(words), "\(setting): \(run.stderr)")
    }
    let made = try await server.run(
      ["project", "create", "shop"], environment: ["PUBLIC_URL=https://vigil.example/"])
    #expect(made.end == .exited(0), "\(made.stderr)")
    // beside the upload, what a 413 is: a proxy's, as vigil refuses a file that is too large with a 400
    #expect(
      made.stdout.contains(
        #"""
        "https://vigil.example/api/v1/symbols?project=shop"
          # a 413 is the answer of a proxy in front of vigil, never vigil's own
        """#), "\(made.stdout)")
  }
}

/// The lines are given to bash as they are printed, but for the names in <>, with the machine's curl: each call is answered
/// 200, and no word of curl's holds the token.
@Test func theCallsProjectCreatePrintsAreAnswered() async throws {
  try await withServer { server in
    let ci = try await createToken(server, "release-step", scope: "ci")
    let made = try await server.run(["project", "create", "shop"])
    let sections = made.stdout.split(separator: "\n\n").filter { $0.contains("curl --") }
    #expect(sections.count == 2, "\(made.stdout)")
    var lines = sections.flatMap { $0.split(separator: "\n").drop { !$0.contains("curl --") } }
      .joined(separator: "\n")
    for (name, value) in [
      ("<symbol file>", "server/testdata/debuginfo/names.dSYM"), ("<ios|android>", "ios"),
      ("<version>", "1.0"), ("<build>", "1"), ("<server's name>", "checkout"),
    ] {
      #expect(lines.contains(name), "\(lines)")
      lines = lines.replacing(name, with: value)
    }
    let said = try command(
      [
        "bash", "-c",
        #"curl() { printf 'words: %s\n' "$*"; command curl -sS -w '\nanswered %{http_code}\n' "$@"; }"#
          + "\n\(lines)",
      ], environment: ["VIGIL_TOKEN": ci])
    let answers = said.split(separator: "\n").filter { $0.hasPrefix("answered ") }
    #expect(answers == ["answered 200", "answered 200", "answered 200"], "\(said)")
    #expect(said.contains("words: --fail-with-body -H @/dev/fd/"), "\(said)")
    #expect(!said.contains(ci), "\(said)")
  }
}

/// The code `project create` prints for a server is the code compiled here, but that a URL a test cannot make ends the
/// test alone: a label or a type of the SDK's that changes fails this build.
@Test func theConfigurationProjectCreatePrintsCompiles() async throws {
  try await withServer { server in
    let made = try await server.run(
      ["project", "create", "shop"], environment: ["PUBLIC_URL=https://vigil.example/"])
    #expect(made.end == .exited(0), "\(made.stderr)")
    let compiled = Vigil.Configuration(
      url: try #require(URL(string: "https://vigil.example")),
      key: ProcessInfo.processInfo.environment["VIGIL_KEY"] ?? "",
      service: "<server's name>", version: "<version>", environment: .production)
    #expect(compiled.url.absoluteString == "https://vigil.example")
    let printed = try #require(
      made.stdout.firstRange(of: /Vigil\.Configuration\([\s\S]*?environment: \.production\)/),
      "\(made.stdout)")
    func onOneLine(_ code: some StringProtocol) -> String {
      code.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    let source = onOneLine(try String(contentsOf: URL(filePath: #filePath), encoding: .utf8))
      .replacing(
        #"try #require(URL(string: "https://vigil.example"))"#,
        with: #"URL(string: "https://vigil.example")!"#)
    #expect(
      source.contains("let compiled = " + onOneLine(made.stdout[printed])),
      "\(made.stdout[printed]) is not the code this test compiles")
  }
}

/// SQLite folds the log beside the database into it when the last connection closes: a command that ended without
/// closing would leave its writes in vigil.db-wal, out of a copy of vigil.db alone.
@Test func aCommandThatEndsLeavesEveryWriteInTheDatabasesOwnFile() async throws {
  func besideTheDatabase(_ folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).filter {
      $0.hasPrefix("vigil.db-")
    }
  }
  try await withFolder { folder in
    let other = folder.appending(path: "other")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    let environment = [
      "DATABASE_PATH=\(other.path)/vigil.db", "BLOB_DIR=\(other.path)/blobs",
    ]
    try await withServer(in: folder) { server in
      _ = try await createProject(server, "shop")
      #expect(try !besideTheDatabase(folder).isEmpty)
      for command in [["init"], ["project", "create", "shop"], ["key", "list", "shop"]] {
        let run = try await server.run(command, environment: environment)
        #expect(run.end == .exited(0), "\(run.stderr)")
        #expect(try besideTheDatabase(other) == [], "\(command)")
      }
      // a start refused after the database was opened
      let refused = try await server.run(["serve"], environment: environment + ["LISTEN_ADDR=9003"])
      #expect(refused.end == .exited(2), "\(refused.stderr)")
      #expect(refused.stderr.contains("LISTEN_ADDR is 9003"), "\(refused.stderr)")
      #expect(try besideTheDatabase(other) == [])
    }
    #expect(try besideTheDatabase(folder) == [])
  }
}

@Test func aPathWrittenWrongIsRefusedAndNeverMadeAnEmptyDatabase() async throws {
  try await withServer { server in
    let folder = server.folder
    let files = FileManager.default
    let wrong = folder.appending(path: "crashcrat.db").path
    for command in [["serve"], ["project", "create", "android"], ["token", "list"]] {
      let run = try await server.run(command, environment: ["DATABASE_PATH=\(wrong)"])
      #expect(run.end == noDatabaseIsThere, "\(command): \(run.stderr)")
      #expect(
        run.stderr.contains("DATABASE_PATH is \(wrong), where no database is"),
        "\(command): \(run.stderr)")
      #expect(run.stderr.contains("vigil-admin init"), "\(command): \(run.stderr)")
      #expect(!files.fileExists(atPath: wrong), "\(command) made \(wrong)")
    }
    let wrongBlobs = folder.appending(path: "blbos").path
    let blobs = try await server.run(
      ["project", "create", "android"], environment: ["BLOB_DIR=\(wrongBlobs)"])
    #expect(blobs.end == .exited(2), "\(blobs.stderr)")
    #expect(
      blobs.stderr.contains("BLOB_DIR is \(wrongBlobs), which does not exist"), "\(blobs.stderr)")
    #expect(!files.fileExists(atPath: wrongBlobs), "project create made \(wrongBlobs)")

    // init makes both, refuses a database that is there, and leaves none where it refuses the blob directory
    let new = folder.appending(path: "second/vigil.db").path
    let noFolder = try await server.run(["init"], environment: ["DATABASE_PATH=\(new)"])
    #expect(noFolder.end == .exited(2), "\(noFolder.stderr)")
    // the user and the group too, as vigil cannot write a directory that root makes for itself
    #expect(
      noFolder.stderr.contains("`install -d -o <user> -g <group> -m 0750 \(folder.path)/second`"),
      "\(noFolder.stderr)")
    try files.createDirectory(
      at: folder.appending(path: "second"), withIntermediateDirectories: false)
    let shut = folder.appending(path: "shut")
    try files.createDirectory(at: shut, withIntermediateDirectories: false)
    try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: shut.path)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shut.path) }
    let unwritable = try await server.run(
      ["init"], environment: ["DATABASE_PATH=\(new)", "BLOB_DIR=\(shut.path)/blobs"])
    #expect(unwritable.end == .exited(2), "\(unwritable.stderr)")
    #expect(
      unwritable.stderr.contains("BLOB_DIR is \(shut.path)/blobs, which vigil cannot write"),
      "\(unwritable.stderr)")
    #expect(!files.fileExists(atPath: new), "init refused the blob directory and left \(new)")
    let second = ["DATABASE_PATH=\(new)", "BLOB_DIR="]
    let made = try await server.run(["init"], environment: second)
    #expect(made.end == .exited(0), "\(made.stderr)")
    #expect(files.fileExists(atPath: new), "init made no \(new)")
    #expect(
      files.fileExists(atPath: "\(folder.path)/second/blobs"),
      "init made no \(folder.path)/second/blobs")
    let created = try await server.run(["project", "create", "android"], environment: second)
    #expect(created.end == .exited(0), "\(created.stderr)")
    let again = try await server.run(["init"], environment: second)
    #expect(again.end == .exited(2), "\(again.stderr)")
    #expect(
      again.stderr.contains("DATABASE_PATH is \(new), which already holds a file"),
      "\(again.stderr)")
    #expect(
      again.stderr.contains(
        "to start a new one, move it to another folder, and with it the -wal, the -journal and the -lost"
      ),
      "\(again.stderr)")
  }
}

/// A new database is made beside no mark: the refusal's own move takes the mark along with what the loss left.
@Test(arguments: [[], ["", "-wal"]]) func initGoesThroughOnceTheMarkIsMovedAsItsRefusalSays(
  _ left: [String]
) async throws {
  try await withServer { server in
    let folder = server.folder.appending(path: "second")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let path = folder.appending(path: "vigil.db").path
    for ending in left + ["-lost"] {
      try Data("left".utf8).write(to: URL(filePath: path + ending))
    }
    let settings = ["DATABASE_PATH=\(path)", "BLOB_DIR="]
    let refused = try await server.run(["init"], environment: settings)
    #expect(refused.end == noDatabaseIsThere, "\(refused.stderr)")
    #expect(
      refused.stderr.contains("\(try realPath(of: folder))/vigil.db-lost is there"),
      "\(refused.stderr)")
    let whole = (left + ["-lost"]).map { "vigil.db\($0)" }.sorted()
    #expect(try namesOfWhatIsMoved(by: refused.stderr, in: folder) == whole)
    let made = try await server.run(["init"], environment: settings)
    #expect(made.end == .exited(0), "\(made.stderr)")
  }
}

/// Moves the files that a refusal names to another folder in `folder`, as it asks, and answers their names there.
private func namesOfWhatIsMoved(by refusal: String, in folder: URL) throws -> [String] {
  let upToThem = try #require(
    refusal.components(separatedBy: " to another folder, as the user").first)
  let named = try #require(upToThem.components(separatedBy: "move ").last)
  let away = folder.appending(path: "away")
  try FileManager.default.createDirectory(at: away, withIntermediateDirectories: false)
  try command(["mv"] + named.components(separatedBy: " and ") + [away.path])
  return try FileManager.default.contentsOfDirectory(atPath: away.path).sorted()
}

/// The file of a database was moved, and its log or its journal was not: a new database at the path would delete them, and
/// the last writes they may hold.
@Test(arguments: [["-wal"], ["-journal"], ["-wal", "-journal"]])
func initRefusesAPathWhereADatabaseLeftItsLogOrItsJournal(left: [String]) async throws {
  try await withServer { server in
    let folder = server.folder.appending(path: "moved")
    let files = FileManager.default
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    let path = folder.appending(path: "vigil.db").path
    for ending in left {
      try Data("the last writes".utf8).write(to: URL(filePath: path + ending))
    }
    let settings = ["DATABASE_PATH=\(path)", "BLOB_DIR="]
    let refused = try await server.run(["init"], environment: settings)
    #expect(refused.end == noDatabaseIsThere, "\(refused.stderr)")
    let paths = left.map { path + $0 }
    let names = left.map { "vigil.db\($0)" }.sorted()
    for part in [
      "vigil: DATABASE_PATH is \(path), where no database is, but beside it",
      paths.joined(separator: " and "), "may hold the last writes",
      "last backup goes back, as it says. For a new database, move \(path)",
      "to another folder, as the user vigil runs as and not as root",
      "and then run `vigil-admin init`",
    ] {
      #expect(refused.stderr.contains(part), "lacks \(part): \(refused.stderr)")
    }
    // a database in WAL has no journal, so where one is there more than a move was done; and nothing is moved to where the
    // file is now, which leaves DATABASE_PATH with no database
    for (part, isSaid) in [
      (
        "put every one of them back where it was, \(path) last",
        left == ["-wal"]
      ),
      ("under its name", false),
    ] {
      #expect(refused.stderr.contains(part) == isSaid, "\(part): \(refused.stderr)")
    }
    // nothing was made, nor taken away
    let there = try files.contentsOfDirectory(atPath: folder.path).sorted()
    #expect(there == names)
    for file in paths {
      #expect(try Data(contentsOf: URL(filePath: file)) == Data("the last writes".utf8), "\(file)")
    }

    // the files that are named are all that stands there, and init then makes the database
    #expect(try namesOfWhatIsMoved(by: refused.stderr, in: server.folder) == names)
    let made = try await server.run(["init"], environment: settings)
    #expect(made.end == .exited(0), "\(made.stderr)")
  }
}

/// A log or a journal of no bytes holds no write.
@Test func initTakesAPathWithAnEmptyLogAndAnEmptyJournal() async throws {
  try await withServer { server in
    let path = server.folder.appending(path: "new.db").path
    for ending in ["-wal", "-journal"] {
      try Data().write(to: URL(filePath: path + ending))
    }
    let made = try await server.run(["init"], environment: ["DATABASE_PATH=\(path)"])
    #expect(made.end == .exited(0), "\(made.stderr)")
  }
}

/// A folder there holds no write, but keeps SQLite from making its own file.
@Test(arguments: ["-wal", "-journal"])
func initRefusesAFolderAtTheLogsOrTheJournalsPathBeforeItMakesAnything(_ ending: String)
  async throws
{
  try await withServer { server in
    let folder = server.folder.appending(path: "new")
    let path = folder.appending(path: "vigil.db").path
    try FileManager.default.createDirectory(
      atPath: path + ending, withIntermediateDirectories: true)
    let refused = try await server.run(
      ["init"], environment: ["DATABASE_PATH=\(path)", "BLOB_DIR="])
    #expect(refused.end == noDatabaseIsThere, "\(refused.stderr)")
    #expect(refused.stderr.contains("beside it stands \(path)\(ending)"), "\(refused.stderr)")
    let there = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    #expect(there == ["vigil.db\(ending)"])
  }
}

/// `init` says of a file that it is there, emptied or not, and the way it gives moves the log with the file.
@Test func initLeavesAnEmptiedFileAndItsLog() async throws {
  try await withServer { server in
    let path = server.folder.appending(path: "emptied.db").path
    try Data().write(to: URL(filePath: path))
    try Data("the last writes".utf8).write(to: URL(filePath: path + "-wal"))
    let refused = try await server.run(["init"], environment: ["DATABASE_PATH=\(path)"])
    #expect(refused.end == .exited(2), "\(refused.stderr)")
    #expect(refused.stderr.contains("which already holds a file"), "\(refused.stderr)")
    #expect(refused.stderr.contains("and with it the -wal"), "\(refused.stderr)")
    #expect(try Data(contentsOf: URL(filePath: path)).isEmpty)
    #expect(try Data(contentsOf: URL(filePath: path + "-wal")) == Data("the last writes".utf8))
  }
}

/// What stands at DATABASE_PATH once the database's file is lost.
enum LostDatabase: CaseIterable {
  case nothing, anEmptiedFile, aLinkToAnEmptiedFile, aLinkToAMissingFile
  var isALink: Bool { self == .aLinkToAnEmptiedFile || self == .aLinkToAMissingFile }
  var isEmptied: Bool { self == .anEmptiedFile || self == .aLinkToAnEmptiedFile }
}

/// `serve` and the other commands say of a log whose file is lost what `init` says, and never that `init` makes a database
/// there: its last writes would be lost.
@Test(arguments: LostDatabase.allCases, [false, true])
func everyCommandRefusesALogWithoutItsDatabaseAndKeepsIt(
  _ lost: LostDatabase, besideAJournal: Bool
) async throws {
  try await withServer { server in
    let folder = server.folder.appending(path: "lost")
    let files = FileManager.default
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    let path = folder.appending(path: "vigil.db").path
    // of the link's own name, so that what is moved to one folder cannot be both
    let home = lost.isALink ? folder.appending(path: "target") : folder
    try files.createDirectory(at: home, withIntermediateDirectories: true)
    let file = home.appending(path: "vigil.db").path
    if lost.isEmptied {
      try Data().write(to: URL(filePath: file))
    }
    if lost.isALink {
      try files.createSymbolicLink(atPath: path, withDestinationPath: file)
    }
    try Data("the last writes".utf8).write(to: URL(filePath: file + "-wal"))
    if besideAJournal {
      try Data("a journal".utf8).write(to: URL(filePath: file + "-journal"))
    }
    let before = try files.contentsOfDirectory(atPath: home.path).sorted()
    let whatIsThere = lost.isEmptied ? "an empty file and no database is" : "no database is"
    let stands = besideAJournal ? "stand" : "stands"

    let settings = ["DATABASE_PATH=\(path)"]
    var said = ""
    for command in [["serve"], ["project", "create", "android"], ["token", "list"]] {
      let refused = try await server.run(command, environment: settings)
      said = refused.stderr
      #expect(refused.end == noDatabaseIsThere, "\(command): \(said)")
      let start = "vigil: DATABASE_PATH is \(path), " + (lost.isALink ? "a link to " : "where ")
      #expect(said.hasPrefix(start), "\(command): \(said)")
      for part in [
        // of a link, the place is its target's, as the package names it: on macOS with /private before it
        lost.isALink
          ? "/target/vigil.db, where \(whatIsThere), but beside "
          : "where \(whatIsThere), but beside it \(stands) ",
        "/vigil.db-\(besideAJournal ? "journal" : "wal"), which may hold the last writes",
        "Read RUNBOOK.md's \"A log without its database\" before anything is moved. ",
        "last backup goes back, as it says. For a new database, ",
        "and then run `vigil-admin init`",
        "serve deletes at its start each symbol file that its database does not name",
      ] {
        #expect(said.contains(part), "\(command) lacks \(part): \(said)")
      }
      // a file moved to another disk while a vigil ran is a copy, and the log fits no copy; and an empty file, as a
      // journal, was put there since
      let saysToMoveBack = said.contains(
        "files were only moved, within their disk, and nothing has opened the database since (a start "
          + "that was refused has not, but for one that lost a file as it opened it), put every")
      let isOnlyMoved = !lost.isEmptied && !besideAJournal
      #expect(saysToMoveBack == isOnlyMoved, "\(command): \(said)")
      #expect(!said.contains("`vigil-admin init` makes one"), "\(command): \(said)")
      let hasTheFileNamed = said.contains("For a new database, have DATABASE_PATH name /")
      #expect(hasTheFileNamed == lost.isALink, "\(command): \(said)")
      #expect(try files.contentsOfDirectory(atPath: home.path).sorted() == before)
      let log = try Data(contentsOf: URL(filePath: file + "-wal"))
      #expect(log == Data("the last writes".utf8), "\(command)")
    }

    // the files that are named are all that stands there, and `init` then makes the database
    #expect(try namesOfWhatIsMoved(by: said, in: server.folder) == before)
    let made = try await server.run(["init"], environment: ["DATABASE_PATH=\(file)"])
    #expect(made.end == .exited(0), "\(made.stderr)")
    // the link leads to it again
    let listed = try await server.run(["token", "list"], environment: settings)
    #expect(listed.end == .exited(0), "\(listed.stderr)")
  }
}

/// The database may be whole on a disk that is not mounted, so a log beside the link itself is no word of its loss: the
/// refusal says where the link leads, and no way to a new database that takes the log away.
@Test func aLinkToAMissingFileIsSaidToLeadNowhereWithALogBesideTheLink() async throws {
  try await withServer { server in
    let folder = server.folder.appending(path: "linked")
    let files = FileManager.default
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    let path = folder.appending(path: "vigil.db").path
    let target = "\(server.folder.path)/unmounted/vigil.db"
    try files.createSymbolicLink(atPath: path, withDestinationPath: target)
    for ending in ["-wal", "-journal"] {
      try Data("an old one".utf8).write(to: URL(filePath: path + ending))
    }
    let before = try files.contentsOfDirectory(atPath: folder.path).sorted()
    for command in [["init"], ["serve"], ["token", "list"]] {
      let refused = try await server.run(
        command, environment: ["DATABASE_PATH=\(path)", "BLOB_DIR="])
      let said = refused.stderr
      #expect(refused.end == noDatabaseIsThere, "\(command): \(said)")
      #expect(said.contains("at \(path) stands a link to \(target)"), "\(command): \(said)")
      #expect(said.contains("is its disk mounted?"), "\(command): \(said)")
      #expect(!said.contains("the last writes"), "\(command): \(said)")
      #expect(try files.contentsOfDirectory(atPath: folder.path).sorted() == before)
    }
  }
}

/// A refusal's command is run as it is written, so a path that a shell would take apart is quoted in it.
@Test func theCommandsOfARefusalHoldAPathThatAShellWouldTakeApart() async throws {
  try await withServer { server in
    let folder = server.folder
    let files = FileManager.default
    let loop = folder.appending(path: "a loop").path
    try files.createSymbolicLink(atPath: loop, withDestinationPath: loop)
    let astray = folder.appending(path: "gone astray").path
    try files.createSymbolicLink(atPath: astray, withDestinationPath: "\(folder.path)/gone")
    let locked = folder.appending(path: "a locked one").path
    try files.createDirectory(atPath: locked, withIntermediateDirectories: false)
    try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
    let missing = "\(folder.path)/not made"
    // a quote with a combining mark after it, or a letter that joins what follows it before one, ends a shell's quotes
    let marked = folder.appending(path: "it'\u{301}s \u{D4E}' $(touch run)").path
    try files.createSymbolicLink(atPath: marked, withDestinationPath: marked)
    let markedCommand = "rm '\(folder.path)/it'\\''\u{301}s \u{D4E}'\\'' $(touch run)'"

    for (path, command) in [
      (loop, "rm '\(loop)'"), (astray, "rm '\(astray)'"), (marked, markedCommand),
      ("\(locked)/vigil.db", "namei -l '\(locked)/vigil.db'"),
      ("\(missing)/vigil.db", "install -d -o <user> -g <group> -m 0750 '\(missing)'"),
    ] {
      let refused = try await server.run(["init"], environment: ["DATABASE_PATH=\(path)"])
      #expect(
        refused.end == (path == astray ? noDatabaseIsThere : .exited(2)),
        "\(path): \(refused.stderr)")
      #expect(refused.stderr.contains("`\(command)`"), "lacks \(command): \(refused.stderr)")
    }
    for (link, command) in [
      (loop, "rm '\(loop)'"), (astray, "rm '\(astray)'"), (marked, markedCommand),
    ] {
      let ran = try run(
        "/bin/sh", ["-c", command], environment: ["PATH=/usr/bin:/bin"], in: folder)
      #expect(ran.end == .exited(0), "\(ran.text)")
      #expect(throws: (any Error).self) { try files.destinationOfSymbolicLink(atPath: link) }
    }
    let made = "\(folder.path)/new.db"
    let settings = ["DATABASE_PATH=\(made)", "BLOB_DIR=\(folder.path)/its blobs"]
    #expect(try await server.run(["init"], environment: settings).end == .exited(0))
    try files.removeItem(atPath: "\(folder.path)/its blobs")
    let refused = try await server.run(["token", "list"], environment: settings)
    #expect(refused.end == .exited(2), "\(refused.stderr)")
    #expect(
      refused.stderr.contains(
        "`runuser -u <user> -- mkdir -p -m 0750 '\(folder.path)/its blobs'`"),
      "\(refused.stderr)")
  }
}

/// Vigil's user can write the database's folder, so root makes nothing in it, where that user could have left a link: the
/// command gives the work to that user. A directory that stands elsewhere is made by root.
@Test func aLostBlobDirectoryInTheDatabasesFolderIsMadeByVigilsOwnUser() async throws {
  try await withServer { server in
    let files = FileManager.default
    let own = server.folder.appending(path: "own")
    let elsewhere = server.folder.appending(path: "elsewhere")
    for folder in [own, elsewhere] {
      try files.createDirectory(at: folder, withIntermediateDirectories: false)
    }
    let besideIt = ["DATABASE_PATH=\(own.path)/vigil.db", "BLOB_DIR="]
    #expect(try await server.run(["init"], environment: besideIt).end == .exited(0))
    let blobs = "\(own.path)/blobs"
    try files.removeItem(atPath: blobs)

    let apart = try await server.run(
      ["token", "list"],
      environment: ["DATABASE_PATH=\(own.path)/vigil.db", "BLOB_DIR=\(elsewhere.path)/bodies"])
    #expect(apart.end == .exited(2), "\(apart.stderr)")
    #expect(
      apart.stderr.contains(
        "make an empty one as root, with the user and the group vigil runs as: "
          + "`install -d -o <user> -g <group> -m 0750 \(elsewhere.path)/bodies`; "),
      "\(apart.stderr)")
    #expect(!apart.stderr.contains("runuser"), "\(apart.stderr)")

    let lost = try await server.run(["token", "list"], environment: besideIt)
    #expect(lost.end == .exited(2), "\(lost.stderr)")
    #expect(!lost.stderr.contains("install -d"), "\(lost.stderr)")
    let command = try #require(
      lost.stderr.firstMatch(of: /`(runuser -u <user> -- [^`]+)`/), "\(lost.stderr)")
    // root's program, which runs what is given to it as the user: the tests' account stands for vigil's here
    let bin = elsewhere.appending(path: "bin")
    try writeProgram(
      "#!/bin/sh\n[ \"$1 $2 $3\" = '-u vigil --' ] || exit 9\nshift 3\nexec \"$@\"\n",
      to: bin.appending(path: "runuser"))
    let ran = try run(
      "/bin/sh", ["-c", String(command.1).replacing("<user>", with: "vigil")],
      environment: ["PATH=\(bin.path):/usr/bin:/bin"], in: elsewhere)
    #expect(ran.end == .exited(0), "\(ran.text)")
    let mode = try files.attributesOfItem(atPath: blobs)[.posixPermissions] as? Int
    #expect(mode == 0o750)
    let mended = try await server.run(["token", "list"], environment: besideIt)
    #expect(mended.end == .exited(0), "\(mended.stderr)")
  }
}

/// The two settings may write one folder in two ways, and a path that leads into the database's folder and out of it again
/// passes a name that vigil's user can make a link of.
@Test func aLostBlobDirectoryIsInTheDatabasesFolderByWhateverLinksThePathsGo() async throws {
  try await withServer { server in
    let files = FileManager.default
    // by its real path, as the folder of the run may itself be reached by a link
    let base = server.folder.resolvingSymlinksInPath().path
    let (own, link, elsewhere) = ("\(base)/own", "\(base)/link", "\(base)/elsewhere")
    for folder in [own, elsewhere] {
      try files.createDirectory(atPath: folder, withIntermediateDirectories: false)
    }
    try files.createSymbolicLink(atPath: link, withDestinationPath: own)
    try files.createSymbolicLink(atPath: "\(own)/out", withDestinationPath: elsewhere)
    try files.createSymbolicLink(atPath: "\(own)/up", withDestinationPath: base)
    let made = ["DATABASE_PATH=\(own)/vigil.db", "BLOB_DIR="]
    #expect(try await server.run(["init"], environment: made).end == .exited(0))
    try files.removeItem(atPath: "\(own)/blobs")

    for (database, blobs, isVigilsUsers) in [
      (link, "\(own)/bodies", true), (own, "\(link)/bodies", true),
      (link, "\(own)/not/made/bodies", true), (own, "\(link)/not/made/bodies", true),
      (own, "\(own)/out/bodies", true), (link, "\(elsewhere)/not/../../own/bodies", true),
      (link, "\(elsewhere)/bodies", false), (own, "\(link)-beside/bodies", false),
      (own, "\(base)/bodies", false), ("\(own)/up/own", "\(elsewhere)/bodies", false),
    ] {
      let refused = try await server.run(
        ["token", "list"],
        environment: ["DATABASE_PATH=\(database)/vigil.db", "BLOB_DIR=\(blobs)"])
      let said = "\(database), \(blobs): \(refused.stderr)"
      #expect(refused.end == .exited(2), "\(said)")
      let command =
        isVigilsUsers
        ? "as the user vigil runs as, who can write \(database), so that root writes nothing there; from a root "
          + "shell: `runuser -u <user> -- mkdir -p -m 0750 \(blobs)`"
        : "as root, with the user and the group vigil runs as: `install -d -o <user> -g <group> -m 0750 \(blobs)`"
      #expect(refused.stderr.contains(command), "\(said)")
    }
  }
}

/// What stands at a path or on the way to it is named with its own fix: `install -d` of a file's path fails, and a device
/// is not moved away.
@Test func initNamesWhatStandsWhereTheDatabaseIsWanted() async throws {
  try await withServer { server in
    let folder = server.folder
    let files = FileManager.default
    let file = folder.appending(path: "a-file").path
    try Data("a file\n".utf8).write(to: URL(filePath: file))
    let pipe = folder.appending(path: "pipe").path
    try #require(unsafe mkfifo(pipe, 0o600) == 0)
    let loop = folder.appending(path: "loop").path
    try files.createSymbolicLink(atPath: loop, withDestinationPath: loop)
    let astray = folder.appending(path: "astray").path
    let gone = folder.appending(path: "gone").path
    try files.createSymbolicLink(atPath: astray, withDestinationPath: gone)
    let through = folder.appending(path: "through").path
    try files.createSymbolicLink(atPath: through, withDestinationPath: "\(file)/deeper")
    let long = "\(folder.path)/\(String(repeating: "a", count: 300))"
    let shut = folder.appending(path: "shut").path
    let locked = folder.appending(path: "locked").path
    for (path, mode) in [(shut, 0o555), (locked, 0o000)] {
      try files.createDirectory(atPath: path, withIntermediateDirectories: false)
      try files.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }
    defer {
      for path in [shut, locked] {
        try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
      }
    }
    let missing = "is its disk mounted?"
    let cases: [(path: String, words: [String], wrongFix: String)] = [
      ("/dev/null", ["a device is there", "give the path of a file on disk"], "move it away"),
      (pipe, ["a pipe is there", "give the path of a file on disk"], "move it away"),
      ("\(file)/vigil.db", ["a file stands at \(file), where a directory is wanted"], "install -d"),
      (
        "\(file)/deep/vigil.db", ["a file stands at \(file), where a directory is wanted"],
        "install -d"
      ),
      (loop, ["a link to \(loop), which leads round in a circle", "`rm \(loop)`"], "fileExists"),
      (
        "\(loop)/vigil.db", ["a link to \(loop), which leads round in a circle", "`rm \(loop)`"],
        "install -d"
      ),
      (astray, ["a link to \(gone), which leads to nothing", missing], "mend what"),
      ("\(astray)/vigil.db", ["a link to \(gone), which leads to nothing", missing], "install -d"),
      (
        through,
        ["a link to \(file)/deeper, which leads through something that is no directory", missing],
        "namei"
      ),
      (long, ["File name too long", "give another path"], "look at the filesystem"),
      (
        "\(folder.path)/not-made/", ["a directory's path", "\(folder.path)/not-made/vigil.db"],
        "install -d"
      ),
      ("\(file)/", ["a directory's path", "\(file)/vigil.db"], "folder must exist"),
      (
        "\(locked)/vigil.db", ["cannot look at \(locked)/vigil.db", "chown that directory"],
        "run the command as"
      ),
      (file, ["already holds a file", "if it is vigil's"], "install -d"),
      (
        "\(shut)/vigil.db", ["give a path in a directory the user vigil runs as owns"], "install -d"
      ),
    ]
    let withNoFile = [
      "\(file)/vigil.db", "\(file)/deep/vigil.db", astray, "\(astray)/vigil.db", through,
    ]
    for (path, words, wrongFix) in cases {
      let run = try await server.run(["init"], environment: ["DATABASE_PATH=\(path)"])
      let end = withNoFile.contains(path) ? noDatabaseIsThere : .exited(2)
      #expect(run.end == end, "\(path): \(run.stderr)")
      #expect(run.stderr.hasPrefix("vigil: DATABASE_PATH is \(path)"), "\(run.stderr)")
      for part in words {
        #expect(run.stderr.contains(part), "\(path) lacks \(part): \(run.stderr)")
      }
      #expect(!run.stderr.contains(wrongFix), "\(path): \(run.stderr)")
    }
    let blobs = try await server.run(
      ["init"], environment: ["DATABASE_PATH=\(folder.path)/new.db", "BLOB_DIR=\(loop)"])
    #expect(blobs.end == .exited(2), "\(blobs.stderr)")
    #expect(
      blobs.stderr.contains("BLOB_DIR is \(loop): at \(loop) stands a link"), "\(blobs.stderr)")
  }
}
