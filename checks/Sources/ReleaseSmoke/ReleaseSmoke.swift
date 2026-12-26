import Foundation
import ProcessRunner
import ReleaseCheck

/// Runs bin/vigil-linux-amd64, the binary the box will run (scripts/release-build.sh makes it), before it is copied
/// there, on Debian 13, the box's release. It refuses a binary that loads a library of a package outside the run section
/// of debian/packages.txt (what the box installs, RUNBOOK.md Install step 1), needs a glibc symbol newer than Debian
/// 13's, or says another version than scripts/release-version.sh; then makes its database with `init` on an empty
/// directory and starts it there as the unit does (umask 027, the settings of vigil.env, the unit's variables and none
/// of this machine's), creates a project, sends RUNBOOK.md's deploy-check batch and one to /v1/batches, reads /health,
/// asks the status tool for that batch's release through the binary's own CLI, and stops it with SIGTERM. curl sends every
/// other request: the CLI's is the one that runs the release build's HTTP client before the box, and the journal holds no
/// line of the level error or critical, and the server's standard error nothing. With `inDebian` the binary runs alone in a
/// bare debian:trixie container holding only the run section's packages, as an account without rights; that needs Docker and
/// Debian's mirror. The server has the container's variables there, and not the unit's.
func releaseSmoke(inDebian: Bool) throws {
  let binary = URL(fileURLWithPath: "bin/vigil-linux-amd64").path
  let version = try answer(["scripts/release-version.sh"])
  let release = try String(contentsOfFile: "/etc/os-release", encoding: .utf8)
  guard release.contains("VERSION_ID=\"13\"\n"), release.contains("\nID=debian\n") else {
    throw Refused("release-smoke runs on Debian 13, the box's release, whose packages it reads")
  }
  let packages = try answer(["debian/section.sh", "run"]).split(whereSeparator: \.isWhitespace)
    .map(String.init)
  try checkLibraries(of: binary, packages: packages)

  let folder = FileManager.default.temporaryDirectory
    .appending(path: "vigil-release-smoke-\(UUID().uuidString)").path
  try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
  defer {
    do {
      try FileManager.default.removeItem(atPath: folder)
    } catch {
      print("release-smoke: \(folder) is left: \(error)")
    }
  }
  let journal = Journal(path: "\(folder)/journal")
  let box =
    inDebian
    ? try Box(container: binary, packages: packages)
    : try Box(
      here: binary, data: folder,
      unit: try String(contentsOfFile: "deploy/vigil.service", encoding: .utf8))
  defer { box.remove() }
  try smoke(box, version: version, journal: journal, errors: "\(folder)/stderr")
  print(
    "release-smoke: \(binary) (\(version)) made its database with init, started"
      + (inDebian ? " in bare debian:trixie" : "")
      + ", stored a batch, answered /health and the status tool, and stopped clean")
}

private func checkLibraries(of binary: String, packages: [String]) throws {
  for library in try libraries(inLdd: answer(["env", "-i", "ldd", binary])) {
    let real = URL(fileURLWithPath: library).resolvingSymlinksInPath().path
    let holder = try answer(["dpkg", "-S", real]).prefix { $0 != ":" }
    guard packages.contains(String(holder)) else {
      throw Refused(
        "\(binary) loads \(library) of the package \(holder), which the run section of debian/packages.txt does not "
          + "name: build with scripts/release-build.sh (--static-swift-stdlib), or add \(holder) there"
      )
    }
  }
  try refuseNewerGlibc(inObjdump: answer(["objdump", "-T", binary]))
  let runpath =
    try answer(["readelf", "-d", binary]).firstMatch(of: /\(RUNPATH\).*\[(.*)\]/)?.1 ?? ""
  guard !runpath.contains("/home/"), !runpath.contains("/Users/") else {
    throw Refused(
      "\(binary) looks for libraries in a home directory (\(runpath)): build with scripts/release-build.sh"
    )
  }
}

/// An end as whoever runs the smoke is told it. A stop's own description also says which argument of ProcessRunner's gives the
/// program longer, and whoever runs the smoke writes no call of it.
private func whatHappened(by end: End) -> String {
  switch end {
  case .stoppedByThisProcess(let stop): stop.whatHappened
  case .exited, .signaled: "\(end)"
  }
}

/// Where the binary runs: this machine, or a container.
struct Box {
  /// The binary's path and its data folder's, as a shell in the box names them.
  let program: String
  let data: String
  let listen: String
  /// What a program begins with that runs a shell in the box. Here the shell has it too, so none of this machine's variables
  /// is among it: with a `LD_PRELOAD` the loader itself may write on the standard error of a good server. In a container the
  /// shell has the container's own, and Docker's client needs this process's.
  private let environment: ProgramEnvironment
  private let shell: [String]
  private let container: String?
  /// How long a program that ends the server or removes the container may take, which hangs where Docker does. Docker
  /// does either within a few seconds, a loaded machine's too. After a closed terminal nobody sends the second signal
  /// that would end a cleanup, so this bound alone does.
  private let timeToAnswer: Duration
  /// How long any other command in the box may take, its packages' install and the server's `init` among them.
  private let timeToRun: Duration

  /// `unit` is the text of deploy/vigil.service.
  init(here binary: String, data: String, unit: String, timeToRun: Duration = programTimeBound)
    throws
  {
    program = binary
    self.data = data
    listen = "127.0.0.1:0"
    environment = .only(try variables(givenByTheUnit: unit))
    shell = ["sh", "-c"]
    container = nil
    timeToAnswer = .seconds(60)
    self.timeToRun = timeToRun
  }

  init(
    container binary: String, packages: [String], timeToAnswer: Duration = .seconds(60),
    timeToRun: Duration = programTimeBound
  ) throws {
    let name = "vigil-release-smoke-\(getpid())"
    program = "/vigil"
    data = "/data"
    listen = "0.0.0.0:9003"
    environment = .ofThisProcess()
    // -i, or the line that `command(_:given:in:)` gives does not reach the box's shell
    shell = ["docker", "exec", "-i", "-u", "65534:65534", name, "sh", "-c"]
    container = name
    self.timeToAnswer = timeToAnswer
    self.timeToRun = timeToRun
    do {
      // a stop during it may leave the container made
      _ = try answer([
        "docker", "run", "-d", "--rm", "--name", name, "-p", "127.0.0.1::9003", "-v",
        "\(binary):/vigil:ro", "debian:trixie", "sleep", "600",
      ])
      let (end, log) = try attemptInOneLog(
        [
          "docker", "exec", name, "sh", "-c",
          "apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "
            + packages.joined(separator: " ") + " && mkdir /data && chown 65534:65534 /data",
        ], stoppingAfter: timeToRun)
      guard end == .exited(0) else {
        throw Refused(
          "\(log)\nthe run section's packages did not install in debian:trixie: docker exec ended with \(whatHappened(by: end))"
        )
      }
    } catch {
      remove()
      throw error
    }
  }

  func remove() {
    guard let container else { return }
    // what is mended before the command that removes it can do so
    let first: String
    let why: String
    do {
      let (end, log) = try attemptInOneLog(
        ["docker", "rm", "-f", container], stoppingAfter: timeToAnswer, atASignal: .runsAsCleanup)
      switch end {
      case .exited(0): return
      case .stoppedByThisProcess: first = "once Docker answers"
      case .exited, .signaled: first = "once what docker says here is mended"
      }
      why = "docker rm \(whatItSaid(log))ended with \(whatHappened(by: end))"
    } catch {
      // `docker run` may have failed before it made one, as where Docker is missing
      first = "once docker can be started"
      why = "\(error)"
    }
    print(
      "release-smoke: the container \(container) may be left: \(first), remove it with "
        + "`docker rm -f \(container)`: \(why)")
  }

  /// Asks the server to end, as a part of the work. Refused at once where the command that sends the signal does not end
  /// with 0, with what it said and the end of the server's own errors, at the path `errors`: the signal may never have
  /// been sent, as where the server is gone already, and an end of the server's is then not seen to be by it. It goes to the
  /// pid that serve's shell wrote: in a container the program run here is docker exec, which passes no signal on.
  func askTheServerToEnd(errors: String) throws {
    let (end, log) = try attemptInOneLog(
      words("kill -TERM $(cat \(data)/pid)"), environment: environment, stoppingAfter: timeToAnswer)
    let how =
      "\(theErrors(at: errors))\nThe command that sends it \(whatItSaid(log))ended with "
      + whatHappened(by: end)
    switch end {
    case .exited(0): return
    case .exited, .signaled:
      throw Refused("The server was not sent SIGTERM.\n\(how)")
    case .stoppedByThisProcess:
      throw Refused(
        "The server was not seen to stop on SIGTERM: "
          + "\(container == nil ? "run" : "once Docker answers, run") ReleaseSmoke again.\n\(how)")
    }
  }

  /// What a program printed, before how it ended: that comes last, as the words of a stop are several sentences.
  private func whatItSaid(_ log: String) -> String { log.isEmpty ? "" : "said: \(log), and " }

  /// `script` as the command a shell in the box runs.
  private func words(_ script: String) -> [String] { shell + [script] }

  /// What a shell in the box prints of `script`, without its errors; refused where it does not end with 0.
  func said(by script: String) throws -> String {
    try answer(words(script), environment: environment)
  }

  /// How a shell in the box ends `script`, which reads `line` on its input, with what it prints and its errors apart.
  func outcomeInParts(of script: String, given line: String) throws -> (
    end: End, output: String, errors: String
  ) {
    let given = command(words(script), given: line, in: environment)
    return try attempt(
      given.words, environment: given.environment, stoppingAfter: timeToRun)
  }

  /// How a shell in the box ends `script`, and all it prints, to be shown.
  func outcome(of script: String) throws -> (end: End, log: String) {
    try attemptInOneLog(words(script), environment: environment, stoppingAfter: timeToRun)
  }

  /// A shell in the box that runs `script` on.
  func start(_ script: String, output: String, errors: String) throws -> Running {
    try Running(
      words(script), environment: environment, output: .file(output), errors: .file(errors))
  }

  /// The port of this machine the server answers at, whose journal says it listens at `port`.
  func port(_ port: Int) throws -> Int {
    guard let container else { return port }
    let mapping = try answer(["docker", "port", container, "9003"])
    guard let mapped = mapping.split(separator: ":").last.flatMap({ Int($0) }) else {
      throw Refused("docker port says \(mapping)")
    }
    return mapped
  }
}

/// What the unit `text` gives its server beside the settings: systemd's `PATH`, with /bin after it, which is /usr/bin on
/// Debian and holds the `sh` of macOS, where somebody may run the smoke by hand, and each `Environment=` of the unit. Left
/// out are what systemd sets for `User=` (`USER`, `LOGNAME`, `HOME`, `SHELL`), what it says of itself and the `LANG` of the
/// box: a server that needs one of them is refused here and runs there. A line is read as one assignment, as it stands; one
/// that systemd may read otherwise, by a quote, a `\` or a `%` or as several, is refused.
private func variables(givenByTheUnit text: String) throws -> [String: String] {
  let given = text.matches(of: /(?m)^[ \t]*Environment[ \t]*=.*$/).map(\.output)
  if let line = given.first(where: {
    $0.wholeMatch(of: /Environment=[^\s="'\\%]+=[^\s"'\\%]*/) == nil
  }) {
    throw Refused(
      "deploy/vigil.service has the line \(line), want one assignment in each `Environment=`, with no space, quote, "
        + "`\\` or `%` in it, as the smoke reads no other: write a line for each, or have `variables(givenByTheUnit:)` in "
        + "checks/Sources/ReleaseSmoke/ReleaseSmoke.swift read it as systemd does")
  }
  let set = text.matches(of: /(?m)^Environment=([^=\n]+)=(.*)$/).map {
    (String($0.output.1), String($0.output.2))
  }
  return ["PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/bin"].merging(set) { $1 }
}

/// The file the server's standard output goes to.
struct Journal {
  let path: String

  /// What the server wrote so far. A file that is not there is refused too, as it is made before the server begins.
  func read() throws -> Data { try written(asIts: "journal", to: path) }

  /// The first line `isWanted` takes, waited for up to `time`, or nil. A container's output comes through docker,
  /// some time after the server wrote it.
  func line(upTo time: Duration, where isWanted: (JournalLine) -> Bool) throws -> JournalLine? {
    let limit = ContinuousClock.now + time
    while true {
      if let line = try journalLines(read()).first(where: isWanted) { return line }
      if ContinuousClock.now > limit { return nil }
      try refuseIfInterrupted()
      usleep(100_000)
    }
  }
}

/// Starts the server in `box`, asks it everything and stops it. A signal that stops the smoke ends the server too.
func smoke(_ box: Box, version: String, journal: Journal, errors: String) throws {
  let settings =
    "DATABASE_PATH=\(box.data)/vigil.db PUBLIC_URL=https://vigil.example LISTEN_ADDR=\(box.listen)"
  let said = try box.said(by: "\(box.program) version")
  guard said == "vigil \(version)" else {
    throw Refused("`vigil version` says '\(said)', not 'vigil \(version)'")
  }
  let (end, log) = try box.outcome(of: "\(settings) \(box.program) init")
  guard end == .exited(0) else {
    throw Refused("\(log)\ninit did not make the database: it ended with \(whatHappened(by: end))")
  }

  let server = try box.start(
    "umask 027; echo $$ >\(box.data)/pid; \(settings) exec \(box.program) serve",
    output: journal.path, errors: errors)
  do {
    try askEverything(box, settings: settings, version: version, journal: journal, errors: errors)
  } catch {
    endHere(server)
    throw error
  }
  try stop(server, in: box, errors: errors)
  try refuseErrors(inJournal: journal.read())
  try refuseWhatStandsOnStandardError(at: errors)
}

/// Refuses what a server that has ended wrote to its standard error, the file at `path`. A good one writes nothing there:
/// serve and the libraries it runs write to the journal, so what stands there is of the system, the loader or a serve that
/// died. All of it is shown, as the file is deleted next.
func refuseWhatStandsOnStandardError(at path: String) throws {
  let errors = try written(asIts: "errors", to: path)
  guard errors.isEmpty else {
    throw Refused(
      "something stands on the server's standard error, where a good run writes nothing: the loader says there what it did not "
        + "find, and docker what went wrong with a container. Mend what it says, and run ReleaseSmoke again. It "
        + "holds:\n\(String(decoding: errors, as: UTF8.self))")
  }
}

/// What the server wrote as its `what` to the file at `path`, which is refused where it cannot be read, as nothing is then
/// known of what the server wrote.
private func written(asIts what: String, to path: String) throws -> Data {
  do {
    return try Data(contentsOf: URL(fileURLWithPath: path))
  } catch {
    let isMissing = (error as? CocoaError)?.code == .fileReadNoSuchFile
    throw Refused(
      "the server's \(what) cannot be read from \(path), so it is not known what the server wrote there: \(error): "
        + (isMissing
          ? "look for what else on this machine clears its temporary folder"
          : "mend what the system says of it")
        + ", and run ReleaseSmoke again")
  }
}

/// Ends what runs here of a server that the smoke gives up, as a part of the cleanup: the server itself, or the docker exec
/// that passes on what one in a container writes, which ends as the container is removed. Says what of it may still run.
func endHere(_ server: consuming Running) {
  do {
    if case .stoppedByThisProcess(let stop) = try server.killThenEndWhatItStarted(),
      let left = stop.mayStillRun
    {
      print(
        "release-smoke: what ran on this machine of the server (its own process, or the docker exec of one in a container) "
          + "was killed. \(left)")
    }
  } catch {
    // one that had ended by itself first, and left something that may still run
    print(
      "release-smoke: what the program that ran the server on this machine left was not seen to be ended: \(error)"
    )
  }
}

/// Asks the server to end by SIGTERM, and refuses one that does not end with 0 by it within `timeToEnd`. Where this refuses
/// before the server's end is seen, what runs here of the server is ended, and a container's goes with the container's
/// removal.
func stop(
  _ server: consuming Running, in box: Box, errors: String, timeToEnd: Duration = .seconds(10)
) throws {
  do {
    // looked for before the signal: one that ended here takes the signal all the same until its end is taken
    if let end = try server.howItEnded() {
      throw Refused(
        "serve ended by itself with \(whatHappened(by: end)), before it was sent SIGTERM\n\(theErrors(at: errors))"
      )
    }
    try box.askTheServerToEnd(errors: errors)
  } catch {
    endHere(server)
    throw error
  }
  switch try server.wait(upTo: timeToEnd) {
  case .ended(let end):
    guard end == .exited(0) else {
      throw Refused(
        "serve ended with \(whatHappened(by: end)) after SIGTERM, not 0\n\(theErrors(at: errors))")
    }
  case .running(let still):
    endHere(still)
    throw Refused("serve did not end within \(timeToEnd) of SIGTERM\n\(theErrors(at: errors))")
  }
}

/// The end of what the server wrote to its standard error, the file at `path`, as a refusal gives it.
private func theErrors(at path: String) -> String {
  theEnd(ofThe: "errors", at: path)
}

/// The last lines of `what` the server wrote, the file at `path`, as a refusal gives them: that it wrote none is said of
/// a file that was read and is empty alone. A byte that is no UTF-8 is shown as U+FFFD, and hides no other line.
private func theEnd(ofThe what: String, at path: String) -> String {
  let written: Data
  do {
    written = try Data(contentsOf: URL(fileURLWithPath: path))
  } catch {
    return "The server's \(what) cannot be read from \(path): \(error)"
  }
  if written.isEmpty { return "The server wrote no \(what)" }
  let lines = String(decoding: written, as: UTF8.self).split(separator: "\n").suffix(5)
  return "The end of the server's \(what):\n\(lines.joined(separator: "\n"))"
}

private func askEverything(
  _ box: Box, settings: String, version: String, journal: Journal, errors: String
) throws {
  guard
    let listening = try journal.line(upTo: .seconds(20), where: { $0.msg == "serve: listening" }),
    let port = listening.port
  else {
    throw Refused(
      "serve did not listen within 20 s\n\(theErrors(at: errors))\n\(theEnd(ofThe: "journal", at: journal.path))"
    )
  }
  guard listening.version == version else {
    throw Refused("serve: listening says version \(listening.version ?? "none"), not \(version)")
  }
  let url = "http://127.0.0.1:\(try box.port(port))"
  let mode = try box.said(by: "stat -c %a \(box.data)/vigil.db")
  guard mode == "640" else { throw Refused("the database is mode \(mode), not 640") }

  let created = try box.said(by: "\(settings) \(box.program) project create android")
  guard let key = created.firstMatch(of: /created android, ingest key (\S+)/)?.1 else {
    throw Refused("project create printed no ingest key")
  }
  let batch = deployCheckBatch(version: version)
  try expect(
    200, "the deploy-check batch", of: url + batchPath, key: String(key), body: batch)
  try expect(
    400, "a batch in the format of before the API's methods", of: url + "/v1/batches", key: nil,
    body: "{}")
  let health = try answer(["curl", "-fsS", "\(url)/health"])
  guard health.hasPrefix("ok,") else { throw Refused("/health says '\(health)'") }
  let token = try box.said(by: "\(settings) \(box.program) token create release-smoke")
  guard let secret = token.firstMatch(of: /token release-smoke \(agent\): (\S+)/)?.1 else {
    throw Refused("token create printed no token")
  }
  // the server's own port, as the box's shell reaches it
  let (end, output, saidOnErrors) = try box.outcomeInParts(
    of:
      "IFS= read -r VIGIL_TOKEN && export VIGIL_TOKEN && VIGIL_URL=http://127.0.0.1:\(port) exec \(box.program) status",
    given: String(secret))
  // the batch's service and its release, read back from the database: no other answer has them
  let wanted = #"android android "deploy-check (\#(version))" "#
  guard end == .exited(0), output.split(separator: "\n").contains(where: { $0.hasPrefix(wanted) })
  else {
    throw Refused(
      """
      vigil status, the binary's own HTTP client, is to end with exit status 0 and an answer that has the release of the \
      batch sent before, a line that begins \(wanted)
      Its errors: \(saidOnErrors)
      Its answer: \(output)
      It ended with \(whatHappened(by: end))
      """)
  }
  let stored = try journal.line(upTo: .seconds(5)) {
    $0.msg == "ingest: batch stored" && $0.reports == 1
  }
  guard stored != nil else {
    throw Refused("the journal has no ingest: batch stored line with the batch's report")
  }
}

/// Where the apps' SDKs send.
let batchPath = "/v1/SendBatch"

/// RUNBOOK.md's deploy check: an Android launch whose environment keeps it out of every count, and one exit record.
func deployCheckBatch(version: String) -> String {
  let now = Int64(Date().timeIntervalSince1970 * 1000)
  return """
    {"batchID":"\(UUID().uuidString.lowercased())","sentAt":\(now),"launch":{"installID":"dec0de00-0000-4000-8000-000000000001",\
    "version":"deploy-check","build":"\(version)","environment":"deploy-check","osVersion":"0","deviceModel":"curl",\
    "platform":{"android":{}},"startedAt":\(now)},"launchStart":false,\
    "records":[{"androidExit":{"before":[],"exit":{"reason":10,"status":0,"importance":100,"pssKB":0,"rssKB":0,\
    "at":\(now),"processName":"deploy-check","pid":1}}}]}
    """
}

/// `words` as a command that has `line` on its input, a key or a token, with the variables it runs with: those of
/// `environment`, and the line. A program's words are every user's of the machine to read while it runs, and its input and
/// its environment are not.
private func command(_ words: [String], given line: String, in environment: ProgramEnvironment)
  -> (words: [String], environment: ProgramEnvironment)
{
  let withTheLine: ProgramEnvironment =
    switch environment {
    case .ofThisProcess(let added, let leftOut):
      .ofThisProcess(adding: added.merging(["GIVEN": line]) { $1 }, leavingOut: leftOut)
    case .only(let variables): .only(variables.merging(["GIVEN": line]) { $1 })
    }
  return (
    ["bash", "-c", #"set -o pipefail; printf '%s\n' "$GIVEN" | "$@""#, "bash"] + words, withTheLine
  )
}

/// POSTs `body` to `url` and refuses any status but `status`.
private func expect(_ status: Int, _ what: String, of url: String, key: String?, body: String)
  throws
{
  let words = [
    "curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}", url, "-H",
    "Content-Type: application/json", "-d", body,
  ]
  // the status alone, without what stands on curl's standard error
  let got: String
  if let key {
    let withTheKey = command(
      words + ["-H", "@-"], given: "Authorization: Bearer \(key)", in: .ofThisProcess())
    got = try answer(withTheKey.words, environment: withTheKey.environment)
  } else {
    got = try answer(words)
  }
  guard got == String(status) else { throw Refused("\(what) was answered \(got), not \(status)") }
}
