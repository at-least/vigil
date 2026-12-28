import Foundation
import Synchronization
import Testing

@testable import VigilHarness

@Test func aChildInheritsNoDescriptorOfTheTests() throws {
  // not close-on-exec: a child that kept it would hold another test's socket or file
  let held = unsafe open("/dev/null", O_RDONLY)
  defer { close(held) }
  #expect(fcntl(held, F_GETFD) & FD_CLOEXEC == 0)
  // past 2 they are ls's own: of the folder it lists, and on macOS fts's of the folder it started in
  #if os(Linux)
    let listed = try run("/bin/ls", ["/proc/self/fd"], environment: [], in: URL(filePath: "/"))
    let lsOwn: [Substring] = ["3"]
  #else
    let listed = try run("/bin/ls", ["/dev/fd"], environment: [], in: URL(filePath: "/"))
    let lsOwn: [Substring] = ["3", "4"]
  #endif
  #expect(listed.end == .exited(0))
  #expect(listed.text.split(separator: "\n") == ["0", "1", "2"] + lsOwn)
}

@Test func aCommandsStatusOutputFolderAndEnvironmentAreItsOwn() async throws {
  try await withFolder { folder in
    let ran = try run(
      "/bin/sh", ["-c", "pwd; echo $GREETING; echo late >&2; exit 3"],
      environment: ["GREETING=hello"], in: folder)
    #expect(ran.end == .exited(3))
    // pwd answers the physical path: macOS's temporary folder is under /var, a link to /private/var that Foundation's
    // resolvingSymlinksInPath keeps
    let resolved = unsafe try #require(realpath(folder.path, nil))
    defer { unsafe free(resolved) }
    let physical = unsafe String(cString: resolved)
    #expect(ran.text == "\(physical)\nhello\nlate\n")
    #expect(throws: HarnessError.self) {
      try run("/no/such/program", [], environment: [], in: folder)
    }
  }
}

@Test func aChildAmongManyOpenDescriptorsStartsAndIsStopped() async throws {
  // past the 1,350 at which Foundation's Process read beyond readdir's buffer
  let held = (0..<1_500).map { _ in unsafe open("/dev/null", O_RDONLY | O_CLOEXEC) }
  defer {
    for descriptor in held where descriptor >= 0 {
      close(descriptor)
    }
  }
  let opened = held.count { $0 >= 0 }
  try #require(
    opened == held.count,
    "the soft limit of descriptors (ulimit -n) is under 1,500: run the tests after ulimit -n 4096")
  try await withFolder { folder in
    let output = folder.appending(path: "sleep").path
    let child = try Child(
      "/bin/sleep", ["3600"], environment: [], output: output + ".out",
      errorOutput: output + ".err")
    #expect(child.isRunning)
    await child.stop()
    #expect(!child.isRunning)
    #expect(await child.end == .signaled(SIGTERM))
  }
}

#if os(Linux)
  /// Linux runs no program that is open for writing, and a child holds what the tests hold open until its exec. The
  /// program's file is a named pipe here, so its writing stands until it is read; a child is started then, and stands before
  /// its exec, opening its standard error, a named pipe that nothing reads yet.
  @Test func aChildStartedWhileAProgramIsWrittenDoesNotHoldItOpenForWriting() async throws {
    try await withFolder { folder in
      let program = folder.appending(path: "program")
      let opened = folder.appending(path: "opened").path
      let held = folder.appending(path: "held").path
      try #require(unsafe mkfifo(program.path, 0o600) == 0)
      try #require(unsafe mkfifo(held, 0o600) == 0)
      let reader = unsafe open(program.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
      try #require(reader >= 0)
      var release: Int32 = -1
      defer { if release >= 0 { close(release) } }
      // more than a pipe holds (64 KiB), less than one argument of a program may be (128 KiB)
      let text = String(repeating: "x", count: 100_000)
      try await onThreadsOfItsOwn {
        async let writing: Void = writeProgram(text, to: program)
        // before the wait for the writer that ends this scope, which would be for ever while it writes into a pipe that
        // has a reader who reads no more
        defer { close(reader) }
        var readable = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
        let isBeingWritten = try await becomesTrue { unsafe poll(&readable, 1, 0) == 1 }
        try #require(isBeingWritten, "nothing was written into \(program.path)")
        async let child = spawn(
          "/bin/true", [], environment: [], output: opened, errorOutput: held)
        // the child waits to open its standard error, and the start of it with that, until the pipe has a reader
        let letGo = {
          if release < 0 { release = unsafe open(held, O_RDONLY | O_CLOEXEC | O_NONBLOCK) }
        }
        do {
          let hasStarted = try await becomesTrue { FileManager.default.fileExists(atPath: opened) }
          try #require(hasStarted, "the child opened no standard output")

          var buffer = [UInt8](repeating: 0, count: 1 << 16)
          var count = 0
          let isRead = try await becomesTrue {
            let got = unsafe read(reader, &buffer, buffer.count)
            count += max(got, 0)
            return count == text.utf8.count
          }
          try #require(isRead, "\(count) bytes of the program were read")
          try await writing
          // 0 is the end of the pipe, which no one holds open for writing; -1 is one that may yet be written
          let end = unsafe read(reader, &buffer, 1)
          #expect(end == 0, "the child holds the written program open for writing")
          letGo()
          #expect(reap(try await child) == .exited(0))
        } catch {
          letGo()
          _ = reap(try await child)
          throw error
        }
      }
    }
  }
#endif

/// Runs `body` and stops `child`, which would run on for an hour, whether `body` returned or threw.
func stopping<T>(_ child: Child, after body: () async throws -> T) async throws -> T {
  let ran: Result<T, any Error>
  do {
    ran = .success(try await body())
  } catch {
    ran = .failure(error)
  }
  await child.stop()
  return try ran.get()
}

/// The child is a shell that works for a while and then says by its own `times` what it took, once it waits; its program's
/// name has a bracket and spaces, which stand in /proc beside the numbers.
@Test func aChildsProcessorTimeIsWhatItSaysOfItself() async throws {
  try await withFolder { folder in
    let shell = folder.appending(path: "a) 1 2 (sh")
    try FileManager.default.createSymbolicLink(
      at: shell, withDestinationURL: URL(filePath: "/bin/sh"))
    let output = folder.appending(path: "times").path
    let child = try Child(
      shell.path,
      [
        "-c",
        "trap 'kill $!; exit 0' TERM; i=0; while [ $i -lt 400000 ]; do i=$((i + 1)); done; times; sleep 3600 & wait",
      ],
      environment: ["PATH=/usr/bin:/bin"], output: output + ".out", errorOutput: output + ".err")
    let (said, took) = try await stopping(child) {
      var said = ""
      _ = try await becomesTrue {
        said = try String(contentsOfFile: output + ".out", encoding: .utf8)
        return said.count { $0 == "\n" } == 2
      }
      return (said, try child.processorTime())
    }
    // the shell's own line, "0m0.310000s 0m0.020000s": its user's time and the system's
    let own = try #require(said.split(separator: "\n").first, "the child said nothing")
    let seconds = own.matches(of: /(\d+)m([\d.]+)s/).compactMap { part in
      Double(part.output.1).flatMap { minutes in Double(part.output.2).map { minutes * 60 + $0 } }
    }
    try #require(seconds.count == 2, "\(own)")
    let itsOwn = Duration.seconds(seconds[0] + seconds[1])
    #expect(
      itsOwn > .milliseconds(50), "it worked too little for the comparison to say anything: \(own)")
    let differ = took - itsOwn
    let isNear = (Duration.milliseconds(-30)...Duration.milliseconds(200)).contains(differ)
    #expect(isNear, "\(took), and it says \(own)")
  }
}

/// A wait for the child's end that was cancelled, as `Server.run`'s is when its hang limit passes, leaves the stop
/// after it waiting until the child has ended: this child takes a second to end after SIGTERM.
@Test func aStopAfterACancelledWaitWaitsUntilTheChildHasEnded() async throws {
  try await withFolder { folder in
    let output = folder.appending(path: "slow").path
    let child = try Child(
      "/bin/sh", ["-c", "trap 'kill $!; sleep 1; exit 0' TERM; echo ready; sleep 3600 & wait"],
      environment: [], output: output + ".out", errorOutput: output + ".err")
    try await stopping(child) {
      try #require(try await says("ready", output + ".out"), "the child did not start")
      let waiting = Task { await child.end }
      waiting.cancel()
      #expect(await waiting.value == nil)
    }
    #expect(!child.isRunning)
    #expect(await child.end == .exited(0))
  }
}

/// The task that asks for the stop may be a test's that was cancelled: its cleanup is a cleanup all the same. This child takes a
/// second to end after SIGTERM.
@Test func aStopByACancelledTaskWaitsUntilTheChildHasEnded() async throws {
  try await withFolder { folder in
    let output = folder.appending(path: "slow").path
    let child = try Child(
      "/bin/sh", ["-c", "trap 'kill $!; sleep 1; exit 0' TERM; echo ready; sleep 3600 & wait"],
      environment: [], output: output + ".out", errorOutput: output + ".err")
    try await stopping(child) {
      try #require(try await says("ready", output + ".out"), "the child did not start")
      let hasEnded = await Task {
        unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
        await child.stop()
        return !child.isRunning
      }.value
      #expect(hasEnded)
    }
    #expect(await child.end == .exited(0))
  }
}

/// A child that says `ready` and heeds no SIGTERM, and ends by itself only after ten minutes, past any wait of a test for its
/// kill.
private func deafChild(in folder: URL) async throws -> Child {
  let output = folder.appending(path: "deaf").path
  let child = try Child(
    "/bin/sh",
    [
      "-c",
      "trap '' TERM; echo ready; n=0; while [ $n -lt 6000 ]; do sleep 0.1; n=$((n+1)); done",
    ],
    environment: [], output: output + ".out", errorOutput: output + ".err")
  try #require(try await says("ready", output + ".out"), "the child did not start")
  return child
}

private func says(_ word: String, _ output: String) async throws -> Bool {
  try await becomesTrue { try String(contentsOfFile: output, encoding: .utf8).contains(word) }
}

@Test func aChildThatDoesNotEndWhenAskedIsKilledPastItsLimit() async throws {
  try await withFolder { folder in
    let child = try await deafChild(in: folder)
    await child.stop(killingAfter: .milliseconds(300))
    #expect(await child.end == .signaled(SIGKILL))
  }
}

/// Blocks the calling thread until `child` has ended, and answers whether it ran as the thread was taken.
private func blockUntilItsEnd(_ child: Child) -> Bool {
  let ranAtFirst = child.isRunning
  while child.isRunning { usleep(5_000) }
  return ranAtFirst
}

/// Tests that wait by blocking hold every thread of the tasks' pool. Here that is made so, from before the child is asked to
/// end until it has: the limit is counted elsewhere, or nothing kills the child, which then ends by itself ten minutes later.
/// The pool has a thread for each processor, so more blocking tasks than that are given to it while the child runs: one that
/// began only once the child had ended waited for a thread all that time, and none was free.
@Test func aChildIsKilledPastItsLimitWhileEveryThreadOfTheTasksIsHeld() async throws {
  try await withFolder { folder in
    let child = try await deafChild(in: folder)
    let threads = ProcessInfo.processInfo.activeProcessorCount
    let ranAtFirst = await withTaskGroup(of: Bool.self) { group in
      for _ in 0..<2 * threads {
        group.addTask { blockUntilItsEnd(child) }
      }
      // on this thread up to its wait for the child's end, as the pool may have no other left
      let stopped = Task.immediate { await child.stop(killingAfter: .milliseconds(300)) }
      _ = blockUntilItsEnd(child)
      await stopped.value
      return await group.reduce(into: []) { $0.append($1) }
    }
    #expect(ranAtFirst.contains(false), "none of the tasks waited for a thread")
    #expect(await child.end == .signaled(SIGKILL))
  }
}

@Test func aChildASignalEndedIsNotOneThatExitedWithItsNumber() async throws {
  try await withFolder { folder in
    let interrupted = try run("/bin/sh", ["-c", "kill -INT $$"], environment: [], in: folder)
    #expect(interrupted.end == .signaled(SIGINT))
    let refused = try run("/bin/sh", ["-c", "exit 2"], environment: [], in: folder)
    #expect(refused.end == .exited(2))
  }
}

/// A test past the slots waits for one: with every test's servers started at once a small machine answers none in time.
@Test func aTestPastTheSlotsWaitsUntilOneIsGivenBack() async throws {
  let slots = TestSlots(count: 2)
  await slots.take()
  await slots.take()
  let hasTaken = Mutex(false)
  let third = Task {
    await slots.take()
    hasTaken.withLock { $0 = true }
  }
  while await slots.waitingCount == 0 && !hasTaken.withLock({ $0 }) {
    await Task.yield()
  }
  #expect(!hasTaken.withLock { $0 })
  await slots.giveBack()
  await third.value
  #expect(await slots.waitingCount == 0)
}

@Test func aFolderAskedForInsideAnotherIsRefusedRatherThanWaitedFor() async throws {
  try await withFolder { _ in
    let refusal = await #expect(throws: HarnessError.self) { try await withFolder { _ in } }
    #expect(refusal?.description.contains("inside another's body") == true)
  }
}
