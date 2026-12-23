import Foundation
import ProcessRunner
import ReleaseCheck

/// Runs bin/vigil-linux-amd64, the binary the box will run (scripts/release-build.sh makes it), before it is copied
/// there, on Debian 13, the box's release. It refuses a binary that loads a library of a package outside the run section
/// of debian/packages.txt (what the box installs, RUNBOOK.md Install step 1), needs a glibc symbol newer than Debian
/// 13's, or says another version than scripts/release-version.sh; then makes its database with `init` on an empty directory and starts it there as the
/// unit does (umask 027, the settings of vigil.env), creates a project, sends RUNBOOK.md's deploy-check batch and
/// one to /v1/batches, reads /health, asks the status tool through the binary's own CLI, and stops it with SIGTERM.
/// curl sends every other request: the CLI's is the one that runs the release build's HTTP client before the box, and
/// the journal holds no error line. With `inDebian` the binary runs alone in a bare
/// debian:trixie container holding only the run section's packages, as an account without rights; that needs Docker and
/// Debian's mirror.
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
    inDebian ? try Box(container: binary, packages: packages) : Box(here: binary, data: folder)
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

/// Where the binary runs: this machine, or a container.
struct Box {
  /// The binary's path and its data folder's, as a shell in the box names them.
  let program: String
  let data: String
  let listen: String
  private let shell: [String]
  private let container: String?
  /// The seconds a program that ends the server or removes the container may take, which hangs where Docker does. Docker
  /// does either within a few seconds, a loaded machine's too. After a closed terminal nobody sends the second signal
  /// that would end a cleanup, so this bound alone does.
  private let secondsToAnswer: Int

  init(here binary: String, data: String) {
    program = binary
    self.data = data
    listen = "127.0.0.1:0"
    shell = ["sh", "-c"]
    container = nil
    secondsToAnswer = 60
  }

  init(container binary: String, packages: [String], secondsToAnswer: Int = 60) throws {
    let name = "vigil-release-smoke-\(getpid())"
    program = "/vigil"
    data = "/data"
    listen = "0.0.0.0:9003"
    shell = ["docker", "exec", "-u", "65534:65534", name, "sh", "-c"]
    container = name
    self.secondsToAnswer = secondsToAnswer
    do {
      // a stop during it may leave the container made
      _ = try answer([
        "docker", "run", "-d", "--rm", "--name", name, "-p", "127.0.0.1::9003", "-v",
        "\(binary):/vigil:ro", "debian:trixie", "sleep", "600",
      ])
      let made = try attempt([
        "docker", "exec", name, "sh", "-c",
        "apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "
          + packages.joined(separator: " ") + " && mkdir /data && chown 65534:65534 /data",
      ])
      guard made.end == .exited(0) else {
        throw Refused("the run section's packages did not install in debian:trixie:\n\(made.text)")
      }
    } catch {
      remove()
      throw error
    }
  }

  func remove() {
    guard let container else { return }
    let why: String
    do {
      let (end, said) = try attempt(
        ["docker", "rm", "-f", container], stoppingAfter: secondsToAnswer,
        atASignal: .runsAsCleanup)
      switch end {
      case .exited(0): return
      case .stopped: why = noAnswer + (said.isEmpty ? "" : ", and had said: \(said)")
      case .exited, .signaled: why = "docker rm ended with \(end): \(said)"
      }
    } catch {
      // `docker run` may have failed before it made one, as where Docker is missing
      why = "\(error)"
    }
    print(
      "release-smoke: the container \(container) may be left: once Docker answers, remove it with "
        + "`docker rm -f \(container)`: \(why)")
  }

  /// Asks the server to end, as a part of the work, and answers what the command said where it did not send the signal,
  /// nil where it did. One that hangs is refused at once: the signal may never have been sent, and a server that ended
  /// all the same was not seen to end by it.
  func askTheServerToEnd() throws -> String? {
    let (end, said) = try signalServer("TERM", atASignal: .endsAsWork)
    switch end {
    case .exited(0): return nil
    case .exited, .signaled: return "\(end): \(said)"
    case .stopped:
      throw Refused(
        "the server was not seen to stop on SIGTERM: \(noAnswer), when the command that sends it was run. "
          + "\(container == nil ? "Run" : "Once Docker answers, run") ReleaseSmoke again")
    }
  }

  /// Ends the server, as a part of the cleanup, which goes on where that fails: a container's is then ended as the
  /// container is removed.
  func killTheServer() {
    let why: String
    do {
      let (end, said) = try signalServer("KILL", atASignal: .runsAsCleanup)
      switch end {
      // otherwise than with 0 too, as where the server is gone already
      case .exited: return
      case .stopped: why = noAnswer
      case .signaled: why = "\(end): \(said)"
      }
    } catch {
      why = "\(error)"
    }
    print(
      "release-smoke: the server was not seen to be ended by SIGKILL: \(why)"
        + (container.map { ". The container \($0), whose removal ends it too, is removed next" }
          ?? ""))
  }

  /// What did not answer where a program ran past its bound.
  private var noAnswer: String {
    "\(container == nil ? "the shell" : "Docker") did not answer within \(secondsToAnswer) s"
  }

  /// Sends `signal` to the server by the pid serve's shell wrote: in a container the program run here is docker exec,
  /// which passes no signal on.
  private func signalServer(_ signal: String, atASignal: AtASignal) throws -> (
    end: End, text: String
  ) {
    try attempt(
      words("kill -\(signal) $(cat \(data)/pid)"), stoppingAfter: secondsToAnswer,
      atASignal: atASignal)
  }

  /// `script` as the command a shell in the box runs.
  func words(_ script: String) -> [String] { shell + [script] }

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

/// The file the server's standard output goes to.
struct Journal {
  let path: String

  var text: String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }

  /// The first line `isWanted` takes, waited for up to `seconds`, or nil. A container's output comes through docker,
  /// some time after the server wrote it.
  func line(upTo seconds: Double, where isWanted: (JournalLine) -> Bool) throws -> JournalLine? {
    let limit = ContinuousClock.now + .seconds(seconds)
    while true {
      if let line = try journalLines(text).first(where: isWanted) { return line }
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
  let said = try answer(box.words("\(box.program) version"))
  guard said == "vigil \(version)" else {
    throw Refused("`vigil version` says '\(said)', not 'vigil \(version)'")
  }
  let made = try attempt(box.words("\(settings) \(box.program) init"))
  guard made.end == .exited(0) else {
    throw Refused("init did not make the database: \(made.text)")
  }

  let server = try Running(
    box.words("umask 027; echo $$ >\(box.data)/pid; \(settings) exec \(box.program) serve"),
    output: .file(journal.path), errors: .file(errors))
  do {
    try askEverything(box, settings: settings, version: version, journal: journal, errors: errors)
  } catch {
    // the server, given up unwaited as this throws, is waited for
    box.killTheServer()
    throw error
  }
  // refused where it hangs, the server is given up unwaited, which ends it here, and a container goes with its removal
  let notSent = try box.askTheServerToEnd()
  switch try server.wait(upTo: 10) {
  case .ended(let end):
    guard end == .exited(0) else {
      throw Refused("serve ended with \(end) after SIGTERM, not 0: \(tail(errors))")
    }
  case .running:
    box.killTheServer()
    throw Refused(
      "serve did not end within 10 s of SIGTERM"
        + (notSent.map { ", which was not sent: the command that sends it ended with \($0)" } ?? "")
    )
  }
  try refuseErrors(inJournal: journal.text)
}

/// The last lines of the file at `path`.
private func tail(_ path: String) -> String {
  ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
    .split(separator: "\n").suffix(5).joined(separator: "\n")
}

private func askEverything(
  _ box: Box, settings: String, version: String, journal: Journal, errors: String
) throws {
  guard let listening = try journal.line(upTo: 20, where: { $0.msg == "serve: listening" }),
    let port = listening.port
  else {
    throw Refused("serve did not listen within 20 s: \(tail(errors))\n\(tail(journal.path))")
  }
  guard listening.version == version else {
    throw Refused("serve: listening says version \(listening.version ?? "none"), not \(version)")
  }
  let url = "http://127.0.0.1:\(try box.port(port))"
  let mode = try answer(box.words("stat -c %a \(box.data)/vigil.db"))
  guard mode == "640" else { throw Refused("the database is mode \(mode), not 640") }

  let created = try answer(box.words("\(settings) \(box.program) project create android"))
  guard let key = created.firstMatch(of: /created android, ingest key (\S+)/)?.1 else {
    throw Refused("project create printed no ingest key")
  }
  let batch = deployCheckBatch(version: version)
  try expect(
    200, "the deploy-check batch", of: url + "/v1/SendRecords", key: String(key), body: batch)
  try expect(
    400, "a batch sent as an SDK before SendRecords sends it", of: url + "/v1/batches", key: nil,
    body: "{}")
  let health = try answer(["curl", "-fsS", "\(url)/health"])
  guard health.hasPrefix("ok,") else { throw Refused("/health says '\(health)'") }
  let token = try answer(box.words("\(settings) \(box.program) token create release-smoke"))
  guard let secret = token.firstMatch(of: /token release-smoke \(agent\): (\S+)/)?.1 else {
    throw Refused("token create printed no token")
  }
  // the server's own port, as the box's shell reaches it
  let asked = try attempt(
    box.words(
      "VIGIL_URL=http://127.0.0.1:\(port) VIGIL_TOKEN=\(secret) \(box.program) status"))
  // an answer's first line is its tool's name
  guard asked.end == .exited(0), asked.text.hasPrefix("status\n") else {
    throw Refused(
      "vigil status, the binary's own HTTP client, answered \(asked.end): \(asked.text)")
  }
  let stored = try journal.line(upTo: 5) { $0.msg == "ingest: stored" && $0.reports == 1 }
  guard stored != nil else {
    throw Refused("the journal has no ingest: stored line with the batch's report")
  }
}

/// RUNBOOK.md's deploy check: an Android launch whose environment keeps it out of every count, and one exit record.
private func deployCheckBatch(version: String) -> String {
  """
  {"batchID":"\(UUID().uuidString.lowercased())","launch":{"installID":"dec0de00-0000-4000-8000-000000000001",\
  "version":"deploy-check","build":"\(version)","environment":"deploy-check","osVersion":"0","deviceModel":"curl",\
  "platform":{"android":{}},"sampled":false,"rate":1,"threshold":"error"},"launchStart":false,\
  "records":[{"androidExit":{"reason":10,"status":0,"importance":100,"pssKB":0,"rssKB":0,\
  "at":\(Int64(Date().timeIntervalSince1970 * 1000)),"processName":"deploy-check","pid":1}}]}
  """
}

/// POSTs `body` to `url` and refuses any status but `status`.
private func expect(_ status: Int, _ what: String, of url: String, key: String?, body: String)
  throws
{
  var words = ["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", url]
  if let key { words += ["-H", "Authorization: Bearer \(key)"] }
  words += ["-H", "Content-Type: application/json", "-d", body]
  let got = try attempt(words).text
  guard got == String(status) else { throw Refused("\(what) was answered \(got), not \(status)") }
}
