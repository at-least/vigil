import Foundation
import ProcessRunner
import TestFolder
import Testing

@testable import ReleaseSmoke

/// A program that answers the smoke up to its serve, which heeds no signal but KILL, as the server in a container is
/// reached by none, and says a journal line once it is so.
private let heedsNoSignal = """
  #!/bin/sh
  case "$1" in
  version) echo "vigil test" ;;
  serve)
    trap '' HUP INT TERM
    echo '{"level":"info","msg":"serve: starting"}'
    while :; do sleep 1; done
    ;;
  esac

  """

@Test func aStoppedSmokeEndsTheServerItStarted() async {
  // in a process of its own, as a signal is the whole process's
  await #expect(processExitsWith: .success) {
    try withFolder { folder in
      let program = folder.appending(path: "vigil").path
      try writeProgram(heedsNoSignal, to: URL(fileURLWithPath: program))

      let journal = Journal(path: folder.appending(path: "journal").path)
      Thread.detachNewThread {
        while FileManager.default.contents(atPath: journal.path)?.last != UInt8(ascii: "\n") {
          usleep(10_000)
        }
        kill(getpid(), SIGTERM)
      }
      let refused = #expect(throws: Refused.self) {
        try smoke(
          Box(here: program, data: folder.path, unit: ""), version: "test", journal: journal,
          errors: folder.appending(path: "stderr").path)
      }
      #expect(refused?.description == "this process was asked to end by signal 15 (SIGTERM)")
      let text = try String(contentsOf: folder.appending(path: "pid"), encoding: .utf8)
      let server = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
      // 0 where a process of that number is there
      let refusal = kill(server, 0) == 0 ? 0 : errno
      #expect(refusal == ESRCH, "the server \(server) still runs")
    }
  }
}

/// A server that writes its variables to its errors, and ends the smoke by a line that is no journal's.
private let saysItsVariables = """
  #!/bin/sh
  case "$1" in
  version) echo "vigil test" ;;
  serve) env >&2; echo "no JSON" ;;
  esac

  """

/// A variable of this machine's could refuse a good release or pass a bad one: with `LD_PRELOAD` the loader itself may write
/// to the standard error that a good server leaves empty.
@Test func theServerHasTheUnitsVariablesAndNoneOfThisMachines() async {
  await #expect(processExitsWith: .success) {
    try withFolder { folder in
      let program = folder.appending(path: "vigil").path
      try writeProgram(saysItsVariables, to: URL(fileURLWithPath: program))
      unsafe setenv("LD_PRELOAD", "/nonexistent/one.so", 1)
      let unit = "[Service]\nEnvironment=ONE=a=b\n#Environment=TWO=c\nUser=vigil\n"
      let errors = folder.appending(path: "stderr")
      let refused = #expect(throws: Refused.self) {
        try smoke(
          Box(here: program, data: folder.path, unit: unit), version: "test",
          journal: Journal(path: folder.appending(path: "journal").path), errors: errors.path)
      }
      #expect(refused?.description.contains("no JSON") == true, "\(refused?.description ?? "")")
      let said = try String(contentsOf: errors, encoding: .utf8).split(separator: "\n")
        // what a shell sets by itself
        .filter { !$0.contains(/^(?:PWD|OLDPWD|SHLVL|_)=/) }
      #expect(
        said.sorted() == [
          "DATABASE_PATH=\(folder.path)/vigil.db", "LISTEN_ADDR=127.0.0.1:0", "ONE=a=b",
          "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/bin",
          "PUBLIC_URL=https://vigil.example",
        ])
    }
  }
}

/// systemd takes the quotes off, splits at a space, reads a `\` and a `%` as its own and takes spaces around the `=`:
/// read as it stands, a good server would get a value that it has nowhere.
@Test(arguments: [
  "Environment=\"ONE=a\"", "Environment=ONE='a'", "Environment=ONE=a TWO=b", "Environment=ONE=%n",
  "Environment=ONE=a\\", "Environment = ONE=a", "Environment=", "Environment=\"ONE\"=a",
  "Environment='ONE'=a", "Environment=O\\NE=a", "Environment=ONE%n=a",
])
func aLineOfTheUnitThatIsNoPlainAssignmentIsRefused(_ line: String) throws {
  let refused = #expect(throws: Refused.self) {
    try Box(
      here: "/nonexistent/vigil", data: "/nonexistent",
      unit: "[Service]\n\(line)\nUser=vigil\n")
  }
  let said = try #require(refused).description
  #expect(said.contains("has the line \(line), want one assignment"), "\(said)")
}

/// A Docker that makes a container, and then hangs: at its removal and at each signal sent into it.
private let hangsLater = """
  #!/bin/sh
  case "$*" in
  "rm "*) exec sleep 600 ;;
  *"kill -"*) exec sleep 600 ;;
  esac

  """

/// The stop is a part of the work and refused at once; the cleanup says what may be left, and what removes it, and goes on.
@Test func aDockerThatHangsIsNamedWithTheContainerItMayLeave() async throws {
  let ended = await #expect(
    processExitsWith: .success, observing: [\.standardOutputContent]
  ) {
    try withFolder { folder in
      let docker = folder.appending(path: "docker").path
      try writeProgram(hangsLater, to: URL(fileURLWithPath: docker))
      let path = try #require(ProcessInfo.processInfo.environment["PATH"])
      unsafe setenv("PATH", "\(folder.path):\(path)", 1)
      let box = try Box(container: "/nonexistent/vigil", packages: [], timeToAnswer: .seconds(1))
      let errors = folder.appending(path: "stderr").path
      try Data().write(to: URL(fileURLWithPath: errors))
      let refused = #expect(throws: Refused.self) { try box.askTheServerToEnd(errors: errors) }
      print("refused: \(refused?.description ?? "")")
      box.remove()
      print("name: vigil-release-smoke-\(getpid())")
    }
  }
  let said = String(decoding: try #require(ended).standardOutputContent, as: UTF8.self)
  let lines = said.split(separator: "\n").map(String.init)
  // whole, as what may still run stands in these words where something may, and with no argument of a call that whoever runs
  // the smoke does not write
  let end = Stop(after: .seconds(1), isKilled: false).whatHappened
  let name = try #require(lines.first { $0.hasPrefix("name: ") }?.dropFirst("name: ".count))
  #expect(
    lines.suffix(5) == [
      "refused: The server was not seen to stop on SIGTERM: once Docker answers, run ReleaseSmoke again.",
      "The server wrote no errors",
      "The command that sends it ended with \(end)",
      "release-smoke: the container \(name) may be left: once Docker answers, remove it with `docker rm -f \(name)`: "
        + "docker rm ended with \(end)",
      "name: \(name)",
    ], "\(said)")
}

/// A Docker that makes a container, and writes down that it is asked to remove it.
private let writesDownTheRemoval = """
  #!/bin/sh
  case "$*" in
  "rm "*) : >"${0%/*}/removed" ;;
  esac

  """

/// A signal refuses each start after it but those of the cleanup.
@Test func aContainerIsRemovedAfterASignalToo() async {
  await #expect(processExitsWith: .success) {
    try withFolder { folder in
      let docker = folder.appending(path: "docker").path
      try writeProgram(writesDownTheRemoval, to: URL(fileURLWithPath: docker))
      let path = try #require(ProcessInfo.processInfo.environment["PATH"])
      unsafe setenv("PATH", "\(folder.path):\(path)", 1)
      let box = try Box(container: "/nonexistent/vigil", packages: [])
      // to the process, as this thread may block the signal
      kill(getpid(), SIGTERM)
      while interruptingSignal == nil { usleep(1_000) }
      box.remove()
      #expect(FileManager.default.fileExists(atPath: folder.appending(path: "removed").path))
    }
  }
}

/// A script that writes a line to the file `asked` at each SIGTERM, and runs on.
private func writesDownEachSIGTERM(to asked: URL, onceReady: String) -> String {
  "trap 'echo asked >>\(asked.path)' TERM; \(onceReady); while :; do sleep 0.05; done"
}

/// How often such a script was asked to end.
private func timesAsked(_ asked: URL) throws -> Int {
  guard FileManager.default.fileExists(atPath: asked.path) else { return 0 }
  return try String(contentsOf: asked, encoding: .utf8).split(separator: "\n").count
}

/// Whether no process is of the number that a script wrote to the file `number`.
private func hasEnded(theProcessOf number: URL) throws -> Bool {
  let text = try String(contentsOf: number, encoding: .utf8)
  let process = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
  return kill(process, 0) == -1 && errno == ESRCH
}

/// A server that is let go of with no word is asked by SIGTERM first, and nothing tells what of it may still run: one that
/// is killed and was sent none was ended by the call that tells it.
@Test func aServerOfARefusedSmokeIsKilledWithNoSIGTERMBefore() async {
  // in a process of its own: a program that another test starts as this writes the script keeps it from being run
  await #expect(processExitsWith: .success) {
    try withFolder { folder in
      let asked = folder.appending(path: "asked")
      let program = folder.appending(path: "vigil").path
      let serve = writesDownEachSIGTERM(to: asked, onceReady: "echo 'no JSON'")
      let script = """
        #!/bin/sh
        case "$1" in
        version) echo "vigil test" ;;
        serve) \(serve) ;;
        esac

        """
      try writeProgram(script, to: URL(fileURLWithPath: program))
      let refused = #expect(throws: Refused.self) {
        try smoke(
          Box(here: program, data: folder.path, unit: ""), version: "test",
          journal: Journal(path: folder.appending(path: "journal").path),
          errors: folder.appending(path: "stderr").path)
      }
      #expect(refused?.description.contains("no JSON") == true, "\(refused?.description ?? "")")
      #expect(try timesAsked(asked) == 0)
      #expect(try hasEnded(theProcessOf: folder.appending(path: "pid")))
    }
  }
}

/// As at a refused smoke.
@Test func aServerOfARefusedStopIsKilledWithNoSIGTERMButTheStops() throws {
  try withFolder { folder in
    let notSent = folder.appending(path: "asked-where-the-signal-is-not-sent")
    let number = folder.appending(path: "number")
    let onceReady = "echo $$ >\(number.path); echo ready >&2"
    // no process has this number, which is above the largest of either system
    _ = try refusalOfTheStop(
      ofA: writesDownEachSIGTERM(to: notSent, onceReady: onceReady), pid: "99999999",
      hasEnded: false)
    #expect(try timesAsked(notSent) == 0)
    #expect(try hasEnded(theProcessOf: number))

    let heedless = folder.appending(path: "asked-by-the-stop")
    let refused = try refusalOfTheStop(
      ofA: writesDownEachSIGTERM(to: heedless, onceReady: onceReady), hasEnded: false,
      timeToEnd: .milliseconds(500))
    #expect(
      refused?.hasPrefix("serve did not end within 0.5 seconds of SIGTERM\n") == true,
      "\(refused ?? "")")
    // the stop's own, which a slow machine's shell may not have come to
    #expect(try timesAsked(heedless) <= 1)
    #expect(try hasEnded(theProcessOf: number))
  }
}

/// This process takes the program's end itself, so nobody else can say what became of what the program left.
@Test func aServerWhoseEndIsNotKnownIsSaidAsItIsGivenUp() async throws {
  let ended = await #expect(
    processExitsWith: .success, observing: [\.standardOutputContent]
  ) {
    let server = try Running(["true"], output: .file("/dev/null"), errors: .file("/dev/null"))
    let pid = server.pid
    #expect(waitpid(pid, nil, 0) == pid)
    endHere(server)
    print("pid: \(pid)")
  }
  let said = String(decoding: try #require(ended).standardOutputContent, as: UTF8.self)
  let pid = try #require(said.firstMatch(of: /(?m)^pid: (\d+)$/)?.output.1)
  #expect(
    said.contains(
      "release-smoke: what the program that ran the server on this machine left was not seen to be ended: cannot wait for "
        + "the program \(pid): "), "\(said)")
}

#if os(Linux)
  /// Where no file is left to open, Linux cannot name what a program had started. macOS reads its processes with no file.
  @Test func whatMayStillRunOfAServerThatIsGivenUpIsSaid() async throws {
    // in a process of its own, as the limit is the whole process's
    let ended = await #expect(
      processExitsWith: .success, observing: [\.standardOutputContent]
    ) {
      let server = try Running(
        ["sleep", "600"], output: .file("/dev/null"), errors: .file("/dev/null"))
      let pid = server.pid
      let ofOpenFiles = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
      var limit = rlimit()
      try #require(unsafe getrlimit(ofOpenFiles, &limit) == 0)
      var none = rlimit(rlim_cur: 0, rlim_max: limit.rlim_max)
      try #require(unsafe setrlimit(ofOpenFiles, &none) == 0)
      endHere(server)
      try #require(unsafe setrlimit(ofOpenFiles, &limit) == 0)
      print("pid: \(pid)")
    }
    let said = String(decoding: try #require(ended).standardOutputContent, as: UTF8.self)
    let pid = try #require(said.firstMatch(of: /(?m)^pid: (\d+)$/)?.output.1)
    #expect(
      said.contains(
        "release-smoke: what ran on this machine of the server (its own process, or the docker exec of one in a container) "
          + "was killed. What the program \(pid) had started may still run, which is not known, "
      ),
      "\(said)")
  }
#endif

/// Runs `script` as a server in a box of this machine, whose number is `pid` or, with none given, its own, and gives what
/// its stop is refused with. The server is looked at once it wrote a line to its errors, and where `hasEnded` once it
/// ended too.
private func refusalOfTheStop(
  ofA script: String, pid: String = "$$", hasEnded: Bool, timeToEnd: Duration = .seconds(10)
) throws -> String? {
  try withFolder { folder in
    let errors = folder.appending(path: "stderr").path
    let server = try Running(
      ["sh", "-c", "echo \(pid) >\(folder.path)/pid; \(script)"], output: .ofThisProcess,
      errors: .file(errors))
    // there to end what hangs: no machine's speed meets it
    let limit = ContinuousClock.now + .seconds(600)
    while true {
      let end = try server.howItEnded()
      let said = try String(contentsOfFile: errors, encoding: .utf8)
      if said.hasSuffix("\n"), !hasEnded || end != nil { break }
      guard ContinuousClock.now < limit else {
        throw Refused("the server said '\(said)' and ended with \(try server.end())")
      }
      usleep(1_000)
    }
    do {
      try stop(
        server, in: Box(here: "/nonexistent/vigil", data: folder.path, unit: ""), errors: errors,
        timeToEnd: timeToEnd)
      return nil
    } catch let refused as Refused {
      return refused.description
    }
  }
}

/// One that ended with 0 before it was asked to end did not stop by the signal, whatever it ended with.
@Test func aServerThatEndedByItselfIsRefused() throws {
  let refused = try refusalOfTheStop(ofA: "echo the last words >&2; exit 0", hasEnded: true)
  #expect(
    refused == """
      serve ended by itself with exit status 0, before it was sent SIGTERM
      The end of the server's errors:
      the last words
      """)
}

/// That the server wrote no errors is said of a file that was read: one that is not there is named, with why.
@Test func errorsThatCannotBeReadAreNotSaidToBeNone() throws {
  try withFolder { folder in
    let missing = folder.appending(path: "stderr").path
    let refused = #expect(throws: Refused.self) {
      // no pid is there to send a signal to
      try Box(here: "/nonexistent/vigil", data: folder.path, unit: "")
        .askTheServerToEnd(errors: missing)
    }
    let said = try #require(refused).description
    #expect(
      said.hasPrefix(
        "The server was not sent SIGTERM.\nThe server's errors cannot be read from \(missing): "),
      "\(said)")
    #expect(!said.contains("The server wrote no errors"), "\(said)")
  }
}

/// The last look at it would find no error line, and the wait for a line would tell of a server that says nothing.
@Test func aJournalThatCannotBeReadIsRefused() throws {
  try withFolder { folder in
    let journal = Journal(path: folder.appending(path: "journal").path)
    for read in [
      { _ = try journal.read() }, { _ = try journal.line(upTo: .seconds(20)) { _ in true } },
    ] {
      let said = try #require(#expect(throws: Refused.self) { try read() }).description
      #expect(
        said.hasPrefix("the server's journal cannot be read from \(journal.path), "), "\(said)")
      #expect(said.contains("clears its temporary folder"), "\(said)")
    }
    // one that is there is not looked for: a folder in its place, which nobody can read as a file
    try FileManager.default.createDirectory(
      atPath: journal.path, withIntermediateDirectories: false)
    let said = try #require(#expect(throws: Refused.self) { try journal.read() }).description
    #expect(
      said.hasSuffix(": mend what the system says of it, and run ReleaseSmoke again"), "\(said)")
  }
}

/// What a library says there is in no line of the journal.
@Test func whatAServerWroteToItsStandardErrorIsRefused() throws {
  try withFolder { folder in
    let errors = folder.appending(path: "stderr")
    try Data().write(to: errors)
    try refuseWhatStandsOnStandardError(at: errors.path)
    let lines = (1...9).map { "vigil: no version information available: \($0)\n" }.joined()
    try Data(lines.utf8).write(to: errors)
    let refused = #expect(throws: Refused.self) {
      try refuseWhatStandsOnStandardError(at: errors.path)
    }
    #expect(
      refused?.description.hasSuffix("run ReleaseSmoke again. It holds:\n\(lines)") == true,
      "\(refused?.description ?? "")")
    try FileManager.default.removeItem(at: errors)
    let missing = #expect(throws: Refused.self) {
      try refuseWhatStandsOnStandardError(at: errors.path)
    }
    #expect(
      missing?.description.hasPrefix("the server's errors cannot be read from \(errors.path), ")
        == true)
  }
}

/// The command that sends SIGTERM ends otherwise than with 0, as in a container whose server is gone: no end of the
/// server's is waited for, which would be told as one after a SIGTERM.
@Test func aSignalThatIsNotSentIsRefusedAtOnce() throws {
  // no process has this number, which is above the largest of either system
  let refused = try #require(
    try refusalOfTheStop(
      ofA: "echo the last words >&2; exec sleep 600", pid: "99999999", hasEnded: false))
  let lines = refused.split(separator: "\n")
  #expect(
    lines.dropLast() == [
      "The server was not sent SIGTERM.", "The end of the server's errors:", "the last words",
    ], "\(refused)")
  #expect(lines.last?.hasPrefix("The command that sends it said: ") == true, "\(refused)")
  #expect(
    lines.last?.hasSuffix("o such process, and ended with exit status 1") == true, "\(refused)")
}

@Test func aServerThatEndsWithZeroBySIGTERMIsNotRefused() throws {
  let refused = try refusalOfTheStop(
    ofA: "trap 'exit 0' TERM; echo ready >&2; while :; do sleep 0.05; done", hasEnded: false)
  #expect(refused == nil)
}

/// A Docker that makes a container, and answers its removal with an error.
private let refusesTheRemoval = """
  #!/bin/sh
  case "$*" in
  "rm "*) echo "permission denied" >&2; exit 1 ;;
  esac

  """

/// Whoever runs the smoke writes no call of ProcessRunner's, whose own words name the argument that gives a program longer.
@Test func aCommandThatIsStoppedPastItsBoundIsSaidWithNoArgumentOfACall() async {
  await #expect(processExitsWith: .success) {
    try withFolder { folder in
      let end = Stop(after: .seconds(1), isKilled: false).whatHappened
      let hangs =
        "#!/bin/sh\ncase \"$*\" in\nversion) echo 'vigil test' ;;\ninit | 'exec '*) exec sleep 600 ;;\nesac\n"
      for name in ["vigil", "docker"] {
        try writeProgram(hangs, to: folder.appending(path: name))
      }
      let ofInit = #expect(throws: Refused.self) {
        try smoke(
          Box(
            here: folder.appending(path: "vigil").path, data: folder.path, unit: "",
            timeToRun: .seconds(1)), version: "test",
          journal: Journal(path: folder.appending(path: "journal").path),
          errors: folder.appending(path: "stderr").path)
      }
      #expect(ofInit?.description == "\ninit did not make the database: it ended with \(end)")
      let path = try #require(ProcessInfo.processInfo.environment["PATH"])
      unsafe setenv("PATH", "\(folder.path):\(path)", 1)
      let ofTheInstall = #expect(throws: Refused.self) {
        try Box(container: "/nonexistent/vigil", packages: [], timeToRun: .seconds(1))
      }
      #expect(
        ofTheInstall?.description
          == "\nthe run section's packages did not install in debian:trixie: docker exec ended with \(end)"
      )
    }
  }
}

/// Docker answered here, so that what it said is what is to be mended, before the container is removed by hand.
@Test func aRemovalThatDockerRefusesSaysWhatItSaid() async throws {
  let ended = await #expect(
    processExitsWith: .success, observing: [\.standardOutputContent]
  ) {
    try withFolder { folder in
      let docker = folder.appending(path: "docker").path
      try writeProgram(refusesTheRemoval, to: URL(fileURLWithPath: docker))
      let path = try #require(ProcessInfo.processInfo.environment["PATH"])
      unsafe setenv("PATH", "\(folder.path):\(path)", 1)
      try Box(container: "/nonexistent/vigil", packages: []).remove()
    }
  }
  let said = String(decoding: try #require(ended).standardOutputContent, as: UTF8.self)
  let lines = said.split(separator: "\n").filter { $0.hasPrefix("release-smoke: ") }
  #expect(lines.count == 1, "\(said)")
  for words in [
    " may be left: once what docker says here is mended, remove it with `docker rm -f vigil-release-smoke-",
    ": docker rm said: permission denied, and ended with exit status 1",
  ] {
    #expect(lines.first?.contains(words) == true, "\(said)")
  }
}

/// Without Docker nothing was made, and the error says what is missing.
@Test func aContainerThatCannotBeRemovedMayBeLeft() async throws {
  let ended = await #expect(
    processExitsWith: .success, observing: [\.standardOutputContent]
  ) {
    // no program of any name is found, Docker's client among them
    unsafe setenv("PATH", "/nonexistent", 1)
    #expect(throws: (any Error).self) { try Box(container: "/nonexistent/vigil", packages: []) }
  }
  let said = String(decoding: try #require(ended).standardOutputContent, as: UTF8.self)
  let lines = said.split(separator: "\n").filter { $0.hasPrefix("release-smoke: ") }
  #expect(lines.count == 1, "\(said)")
  for words in [
    " may be left: once docker can be started, remove it with `docker rm -f vigil-release-smoke-",
    "no folder of the PATH holds docker (/nonexistent): install it",
  ] {
    #expect(lines.first?.contains(words) == true, "\(said)")
  }
}
