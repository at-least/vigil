import ArgumentParser
import CVersion
import Foundation
import Journal
import Logging
import Tools

/// The environment, read here once: every command takes its settings from this.
let entrySettings = Settings(environment: ProcessInfo.processInfo.environment)

/// What `version`, `serve: listening` and MCP's serverInfo say: the commit the build was made from, which the
/// manifest takes from VIGIL_VERSION, which the release build sets, and `dev` in any other build.
let version = unsafe String(cString: vigil_version())

@main
struct Main {
  static func main() async {
    // the database holds the keys, the tokens' hashes and users' lines: what any command creates
    // (the database and its -wal, a body, their folders) is its user's and group's to read and no one else's,
    // whatever umask started it
    umask(0o027)
    let arguments = Array(CommandLine.arguments.dropFirst())
    let settings = entrySettings
    if let path = settings.clockFile {
      do {
        _ = try instant(inClockFile: path)
      } catch {
        let words = (error as? Mistake)?.words ?? String(describing: error)
        FileHandle.standardError.write(Data("vigil: \(words)\n".utf8))
        exit(2)
      }
    }
    if let given = settings.workerOff, given != "1" {
      FileHandle.standardError.write(
        Data(
          "vigil: WORKER_OFF is \(given), not 1: leave it out, as it is the tests' lever that leaves reports waiting\n"
            .utf8))
      exit(2)
    }
    if let path = settings.databaseFailsWhile, !path.hasPrefix("/") {
      FileHandle.standardError.write(
        Data(
          "vigil: DATABASE_FAILS_WHILE is \(path), not an absolute path: the tests' lever, a file whose presence fails every read and write of the database\n"
            .utf8))
      exit(2)
    }
    if let path = settings.readingHeldWhile, !path.hasPrefix("/") {
      FileHandle.standardError.write(
        Data(
          "vigil: READING_HELD_WHILE is \(path), not an absolute path: the tests' lever, a file whose presence holds each report's reading once it began\n"
            .utf8))
      exit(2)
    }
    // notice keeps a library's request-by-request records out
    let givenLevel = settings.logLevel ?? Logger.Level.notice.rawValue
    guard let level = Logger.Level(rawValue: givenLevel) else {
      FileHandle.standardError.write(
        Data(
          "vigil: LOG_LEVEL is \(givenLevel), not one of \(Logger.Level.allCases.map(\.rawValue).joined(separator: ", ")): the least level a library's record is journaled at, notice when left out\n"
            .utf8))
      exit(2)
    }
    LoggingSystem.bootstrap { label in JournalLogHandler(label: label, logLevel: level) }
    if let name = arguments.first, let tool = tool(named: name) {
      exit(await runTool(tool, Array(arguments.dropFirst()), settings: settings))
    }
    let root: any ParsableCommand.Type =
      VigilAdmin.takes(arguments) ? VigilAdmin.self : Vigil.self
    do {
      var command = try root.parseAsRoot(arguments)
      if var command = command as? any AsyncParsableCommand {
        try await command.run()
      } else {
        try command.run()
      }
    } catch let refusal as Mistake {
      FileHandle.standardError.write(Data("vigil: \(refusal.words)\n".utf8))
      exit(refusal.exitStatus)
    } catch {
      let code = root.exitCode(for: error)
      let message = root.fullMessage(for: error)
      if code == .success {
        print(message)
        exit(0)
      }
      FileHandle.standardError.write(Data("\(message)\n".utf8))
      // a usage mistake is 2, as a shell's builtins answer one; ArgumentParser's own is EX_USAGE
      exit(code == .validationFailure ? 2 : code.rawValue)
    }
  }
}

/// Where serve listens when LISTEN_ADDR is left out: the machine itself alone, behind its proxy.
let defaultListenAddress = "127.0.0.1:9003"

/// What the environment sets: the service's settings for serve and the admin commands, the agent's for the tools.
struct Settings: Sendable {
  var databasePath: String?
  var blobDirectory: String?
  var listenAddress: String
  /// The name of the header in which the proxy in front of serve writes a call's address, as it was given: serve refuses one that is no
  /// header's.
  var callerAddressHeader: String?
  var publicURL: String?
  var vigilURL: String?
  var vigilToken: String?
  /// systemd's notify socket, when systemd started serve.
  var notifySocket: String?
  /// The least level a library's record is journaled at, as it was given: `main` refuses one that names no level.
  var logLevel: String?
  /// A path: the clock stands at the instant its file holds, microseconds since the epoch, until a test writes another.
  var clockFile: String?
  /// Whether serve runs without its symbolication worker, so every report it stores waits for the next start.
  /// As it was given: `main` refuses one that is not 1.
  var workerOff: String?
  /// A path: while a file is there, every read and write of the database fails, as a test asks of a running server.
  var databaseFailsWhile: String?
  /// A path: while a file is there, the worker's reading of a report waits once it is stored that it began, so a test ends
  /// or stops serve in the middle of one.
  var readingHeldWhile: String?

  /// The tests' levers that are set, by their names: none on the box.
  var testLevers: [String] {
    [
      clockFile != nil ? "CLOCK_FILE" : nil, workerOff != nil ? "WORKER_OFF" : nil,
      databaseFailsWhile != nil ? "DATABASE_FAILS_WHILE" : nil,
      readingHeldWhile != nil ? "READING_HELD_WHILE" : nil,
    ].compactMap { $0 }
  }

  // lookup: the environment, read by name
  init(environment: [String: String]) {
    func value(_ name: String) -> String? {
      environment[name].flatMap { $0.isEmpty ? nil : $0 }
    }
    databasePath = value("DATABASE_PATH")
    blobDirectory = value("BLOB_DIR")
    listenAddress = value("LISTEN_ADDR") ?? defaultListenAddress
    callerAddressHeader = value("CALLER_ADDRESS_HEADER")
    publicURL = value("PUBLIC_URL")
    vigilURL = value("VIGIL_URL")
    vigilToken = value("VIGIL_TOKEN")
    notifySocket = value("NOTIFY_SOCKET")
    logLevel = value("LOG_LEVEL")
    clockFile = value("CLOCK_FILE")
    databaseFailsWhile = value("DATABASE_FAILS_WHILE")
    readingHeldWhile = value("READING_HELD_WHILE")
    workerOff = value("WORKER_OFF")
  }
}

/// A mistake in what a command was given, worded for the person or agent who ran them.
struct Mistake: Error {
  var words: String
  /// What the command ends with.
  var exitStatus: Int32 = 2
  /// What was found, where the command saw that a file of its database was lost: `LostDatabaseMark.rememberingALoss` writes it down.
  var lost: String?
}

/// What a command, serve too, ends with where DATABASE_PATH has no database file, an empty one or a log alone, or where a file of the
/// database was, or may have been, moved, deleted, replaced or damaged as it opened the database or while it had it open, or where the
/// mark of such a loss still stands (`LostDatabaseMark`): a start after it could open or meet something else there, so a person looks
/// first, and deploy/vigil.service names it for systemd to start no other. That holds until the machine starts again, and the mark
/// after it. It is EX_NOINPUT of sysexits.h, which systemd's journal writes as `66/NOINPUT`.
let noDatabaseExitStatus: Int32 = 66

struct Vigil: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "vigil",
    abstract: "vigil keeps the crashes and the errors of apps and servers, for agents to read.",
    discussion: """
      The agents' tools, with VIGIL_URL and VIGIL_TOKEN (an agent token):
      \(tools.map { "  \($0.name.rawValue)  \($0.summary)" }.joined(separator: "\n"))
      `vigil <tool> --help` lists a tool's parameters.
      \(readingAnswers)

      The admin commands, run on the server's machine as vigil-admin, read DATABASE_PATH, BLOB_DIR (default: blobs beside the database), LISTEN_ADDR (serve; \
      default \(defaultListenAddress)), CALLER_ADDRESS_HEADER (serve; the header in which the proxy in front writes a caller's address), PUBLIC_URL (what apps and CI reach vigil at) and LOG_LEVEL (the libraries' records).
      """,
    subcommands: [Serve.self, VersionCommand.self] + VigilAdmin.configuration.subcommands)
}

struct VersionCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "version", abstract: "Print vigil's version.")

  func run() {
    print("vigil \(version)")
  }
}
