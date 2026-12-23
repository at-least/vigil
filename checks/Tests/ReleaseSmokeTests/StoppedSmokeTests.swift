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
      try Data(heedsNoSignal.utf8).write(to: URL(fileURLWithPath: program))
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program)

      let journal = Journal(path: folder.appending(path: "journal").path)
      Thread.detachNewThread {
        while !journal.text.hasSuffix("\n") { usleep(10_000) }
        kill(getpid(), SIGTERM)
      }
      let refused = #expect(throws: Refused.self) {
        try smoke(
          Box(here: program, data: folder.path), version: "test", journal: journal,
          errors: folder.appending(path: "stderr").path)
      }
      // the stop alone: a cleanup that was refused its start would say so here
      #expect(refused?.description == "ended by signal \(SIGTERM)")
      let text = try String(contentsOf: folder.appending(path: "pid"), encoding: .utf8)
      let server = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
      // 0 where a process of that number is there
      let refusal = kill(server, 0) == 0 ? 0 : errno
      #expect(refusal == ESRCH, "the server \(server) still runs")
    }
  }
}

/// A Docker that makes a container, and then hangs: at its removal and at each signal sent into it.
private let hangsLater = """
  #!/bin/sh
  case "$*" in
  "rm "*) echo "waiting for the daemon"; exec sleep 600 ;;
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
      try Data(hangsLater.utf8).write(to: URL(fileURLWithPath: docker))
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: docker)
      let path = try #require(ProcessInfo.processInfo.environment["PATH"])
      unsafe setenv("PATH", "\(folder.path):\(path)", 1)
      let box = try Box(container: "/nonexistent/vigil", packages: [], secondsToAnswer: 1)
      let refused = #expect(throws: Refused.self) { try box.askTheServerToEnd() }
      print("refused: \(refused?.description ?? "")")
      box.killTheServer()
      box.remove()
      print("name: vigil-release-smoke-\(getpid())")
    }
  }
  let said = String(decoding: try #require(ended).standardOutputContent, as: UTF8.self)
  let lines = said.split(separator: "\n").map(String.init)
  let name = try #require(lines.first { $0.hasPrefix("name: ") }?.dropFirst("name: ".count))
  #expect(
    lines.filter { $0.hasPrefix("refused: ") || $0.hasPrefix("release-smoke: ") } == [
      "refused: the server was not seen to stop on SIGTERM: Docker did not answer within 1 s, when the command that "
        + "sends it was run. Once Docker answers, run ReleaseSmoke again",
      "release-smoke: the server was not seen to be ended by SIGKILL: Docker did not answer within 1 s. The container "
        + "\(name), whose removal ends it too, is removed next",
      "release-smoke: the container \(name) may be left: once Docker answers, remove it with `docker rm -f \(name)`: "
        + "Docker did not answer within 1 s, and had said: waiting for the daemon",
    ], "\(said)")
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
    " may be left: once Docker answers, remove it with `docker rm -f vigil-release-smoke-",
    "no folder of the PATH holds docker (/nonexistent): install it",
  ] {
    #expect(lines.first?.contains(words) == true, "\(said)")
  }
}
