import Dispatch
public import Foundation
import Synchronization

// The one way the harness and the acceptance tests run a program: the C library's posix_spawn. Foundation's Process is
// refused by the gate: on Linux (Swift 6.4.3) its `run` lists /proc/self/fd and copies each entry's 256-byte name out
// of readdir's buffer, which reads past the buffer's end once the tests hold about 1,350 descriptors (they reach
// 1,600: it also kept each child's two output files open), a signal 11 whenever the next page is unmapped.

/// Starts `executable` with `arguments` and `environment` (`NAME=value` each) in `folder`, its standard input
/// /dev/null, its standard output the file `output`, written anew, and its standard error `errorOutput` (`output`
/// too when nil), and answers its pid. The child inherits no other descriptor of this process.
func spawn(
  _ executable: String, _ arguments: [String], environment: [String], in folder: String? = nil,
  output: String, errorOutput: String? = nil
) throws(HarnessError) -> pid_t {
  #if canImport(Darwin)
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
  #else
    var actions = unsafe posix_spawn_file_actions_t()
    var attributes = posix_spawnattr_t()
  #endif
  var steps = unsafe [posix_spawn_file_actions_init(&actions), posix_spawnattr_init(&attributes)]
  defer {
    unsafe posix_spawn_file_actions_destroy(&actions)
    unsafe posix_spawnattr_destroy(&attributes)
  }
  let write = O_WRONLY | O_CREAT | O_TRUNC
  unsafe steps.append(posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0))
  unsafe steps.append(posix_spawn_file_actions_addopen(&actions, 1, output, write, 0o644))
  if let errorOutput {
    unsafe steps.append(posix_spawn_file_actions_addopen(&actions, 2, errorOutput, write, 0o644))
  } else {
    unsafe steps.append(posix_spawn_file_actions_adddup2(&actions, 1, 2))
  }
  if let folder {
    #if canImport(Darwin)
      unsafe steps.append(posix_spawn_file_actions_addchdir(&actions, folder))
    #else
      unsafe steps.append(posix_spawn_file_actions_addchdir_np(&actions, folder))
    #endif
  }
  // the child starts with no signal blocked or ignored: the tasks' threads block SIGTERM, and a child that inherited
  // their mask would never see `stop`'s
  var none = sigset_t()
  var every = sigset_t()
  unsafe sigemptyset(&none)
  unsafe sigfillset(&every)
  unsafe steps.append(posix_spawnattr_setsigmask(&attributes, &none))
  unsafe steps.append(posix_spawnattr_setsigdefault(&attributes, &every))
  var flags = POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
  // another test's sockets and files are no business of the child's, and a listening socket it held would outlive
  // its server
  #if canImport(Darwin)
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT
  #else
    unsafe steps.append(posix_spawn_file_actions_addclosefrom_np(&actions, 3))
  #endif
  unsafe steps.append(posix_spawnattr_setflags(&attributes, Int16(flags)))
  let words = ([executable] + arguments).joined(separator: " ")
  if let failed = steps.first(where: { $0 != 0 }) {
    throw HarnessError(
      description: unsafe "cannot prepare \(words): \(String(cString: strerror(failed)))")
  }
  let argv = unsafe ([executable] + arguments).map { unsafe strdup($0) } + [nil]
  let envp = unsafe environment.map { unsafe strdup($0) } + [nil]
  defer {
    for unsafe pointer in unsafe argv + envp {
      unsafe free(pointer)
    }
  }
  var pid = pid_t()
  let status = unsafe posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
  guard status == 0 else {
    throw HarnessError(
      description: unsafe "cannot start \(words): \(String(cString: strerror(status)))")
  }
  return pid
}

/// How a child ended: a signal's number is never read as an exit status (SIGINT's 2 is the CLI's refusal's too).
public enum ChildEnd: Equatable, Sendable {
  case exited(Int32)
  case signaled(Int32)
}

/// Waits for the child `pid` and answers how it ended.
func reap(_ pid: pid_t) -> ChildEnd {
  var raw: Int32 = 0
  while unsafe waitpid(pid, &raw, 0) == -1 && errno == EINTR {}
  let signal = raw & 0x7f
  return signal == 0 ? .exited((raw >> 8) & 0xff) : .signaled(signal)
}

/// Runs `executable` with `arguments` in `folder` to its end, on the calling thread, and answers how it ended and
/// its output, its standard error with it.
public func run(
  _ executable: String, _ arguments: [String], environment: [String], in folder: URL
) throws -> (end: ChildEnd, text: String) {
  let output = FileManager.default.temporaryDirectory.appending(
    path: "vigil-run-\(UUID().uuidString).out")
  defer { try? FileManager.default.removeItem(at: output) }
  let pid = try spawn(
    executable, arguments, environment: environment, in: folder.path, output: output.path)
  return (reap(pid), try String(contentsOf: output, encoding: .utf8))
}

/// Calls `body` with the pid of a program that has ended and is not reaped before `body` returns: on Linux `/proc/<pid>/exe` is then
/// a link that nobody can read.
public func withEndedProgram<T>(_ body: (pid_t) async throws -> T) async throws -> T {
  let pid = try spawn("/bin/sh", ["-c", "exit"], environment: [], output: "/dev/null")
  defer { _ = reap(pid) }
  var info = unsafe siginfo_t()
  while unsafe waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
  return try await body(pid)
}

/// Writes the program `text` to `file`, its folder made with it. A child writes it: a file this process has open for
/// writing is open in each child another test starts at that moment too, until that child's exec, and the kernel runs
/// no program that is open for writing ("Text file busy").
public func writeProgram(_ text: String, to file: URL) throws {
  let folder = file.deletingLastPathComponent()
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  let written = try run(
    "/bin/sh", ["-c", #"printf '%s' "$1" >"$2" && chmod 755 "$2""#, "sh", text, file.path],
    environment: ["PATH=/usr/bin:/bin"], in: folder)
  guard written.end == .exited(0) else {
    throw HarnessError(
      description: "writing the program \(file.path): \(written.end)\n\(written.text)")
  }
}

/// A child process the harness started, and its end.
final class Child: Sendable {
  private let pid: pid_t
  /// How it ended, once it has been reaped: until then the pid is this child's, and a signal reaches no other.
  /// Each wait for the end is kept by a number of its own, so a cancelled wait takes away its own and no other.
  private struct State {
    var ended: ChildEnd?
    var endedAt: ContinuousClock.Instant?
    // lookup: each wait resumed by its number, and at the end all of them with one answer, in any order
    var waits: [Int: CheckedContinuation<ChildEnd?, Never>] = [:]
    var nextWait = 0
  }
  private let state = Mutex(State())

  init(
    _ executable: String, _ arguments: [String], environment: [String], output: String,
    errorOutput: String
  ) throws(HarnessError) {
    let pid = try spawn(
      executable, arguments, environment: environment, output: output, errorOutput: errorOutput)
    self.pid = pid
    // a thread of its own: waiting blocks, and the tasks' pool has a thread a core
    Thread.detachNewThread { [self] in
      // waits without reaping, so the pid stays the child's until the lock is held
      var info = unsafe siginfo_t()
      while unsafe waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
      let (end, waits) = state.withLock { state in
        let end = reap(pid)
        state.ended = end
        state.endedAt = .now
        defer { state.waits = [:] }
        return (end, state.waits.values)
      }
      for wait in waits {
        wait.resume(returning: end)
      }
    }
  }

  var isRunning: Bool {
    state.withLock { $0.ended == nil }
  }

  /// When it ended, by the thread that waits for it: a task that asks for its `end` may go on much later, where every thread
  /// of the tasks' pool is busy. Nil while it runs.
  var endedAt: ContinuousClock.Instant? {
    state.withLock { $0.endedAt }
  }

  #if os(Linux)
    /// Its user's time and the system's for it, of all its threads, in the clock's ticks that the system names (100 a second).
    func processorTime() throws -> Duration {
      let stat = try String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8)
      // "4711 (vigil) S 4700 …": the name in the brackets may hold spaces and brackets of its own, and after them the
      // state is the third field, utime the 14th and stime the 15th
      let fields = stat.split(separator: ")").last?.split(separator: " ").dropFirst(11).prefix(2)
      let ticks = (fields ?? []).compactMap { Int($0) }
      let ticksASecond = sysconf(Int32(_SC_CLK_TCK))
      guard ticks.count == 2, ticksASecond > 0 else {
        throw HarnessError(description: "/proc/\(pid)/stat says no processor's time: \(stat)")
      }
      return .seconds(1) * (ticks[0] + ticks[1]) / ticksASecond
    }

    func peakMemory() throws -> Int { try memory("VmHWM") }

    func residentMemory() throws -> Int { try memory("VmRSS") }

    private func memory(_ field: String) throws -> Int {
      let status = try String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8)
      // "VmHWM:    51234 kB"
      let kibibytes = status.split(separator: "\n").first { $0.hasPrefix("\(field):") }?
        .split(separator: " ").dropFirst().first.flatMap { Int($0) }
      guard let kibibytes else {
        throw HarnessError(description: "/proc/\(pid)/status says no \(field): \(status)")
      }
      return kibibytes << 10
    }

    func writtenBytes() throws -> Int {
      let counts = try String(contentsOfFile: "/proc/\(pid)/io", encoding: .utf8)
      // "wchar: 323934931"
      let written = counts.split(separator: "\n").first { $0.hasPrefix("wchar:") }?
        .split(separator: " ").last.flatMap { Int($0) }
      guard let written else {
        throw HarnessError(description: "/proc/\(pid)/io says no wchar: \(counts)")
      }
      return written
    }
  #else
    /// As macOS's `ps` says it, `[[days-]hours:]minutes:seconds`, with hundredths.
    func processorTime() throws -> Duration {
      let ran = try run(
        "/bin/ps", ["-o", "time=", "-p", "\(pid)"], environment: [],
        in: FileManager.default.temporaryDirectory)
      let words = ran.text.trimmingCharacters(in: .whitespacesAndNewlines)
      let parts = words.split { $0 == ":" || $0 == "-" }.map { Double($0) }
      let units: [Double] = [1, 60, 3_600, 86_400]
      guard ran.end == .exited(0), (2...4).contains(parts.count), parts.allSatisfy({ $0 != nil })
      else {
        throw HarnessError(description: "ps of pid \(pid): \(ran.end) \(words)")
      }
      return .seconds(zip(parts.reversed(), units).reduce(0) { $0 + ($1.0 ?? 0) * $1.1 })
    }
  #endif

  /// How it ended; nil when the waiting task was cancelled first.
  var end: ChildEnd? {
    get async {
      let number = state.withLock { state in
        defer { state.nextWait += 1 }
        return state.nextWait
      }
      return await withTaskCancellationHandler {
        await withCheckedContinuation { wait in
          // the end, or nil for a task cancelled before its wait was kept, which no cancellation would resume
          let answer: ChildEnd?? = state.withLock { state in
            if let ended = state.ended {
              return .some(ended)
            }
            if Task.isCancelled {
              return .some(nil)
            }
            state.waits[number] = wait
            return nil
          }
          if let answer {
            wait.resume(returning: answer)
          }
        }
      } onCancel: {
        state.withLock { $0.waits.removeValue(forKey: number) }?.resume(returning: nil)
      }
    }
  }

  /// Asks it to end with SIGTERM.
  func askToStop() { send(SIGTERM) }

  /// Sends it `signal` where it has not ended, as its number may be another process's since.
  func send(_ signal: Int32) {
    state.withLock { state in
      if state.ended == nil {
        kill(pid, signal)
      }
    }
  }

  /// Asks it to end with SIGTERM, and waits until it has, whether or not the calling task is cancelled.
  func stop() async {
    askToStop()
    _ = await Task { await self.end }.value
  }

  /// Ends it with SIGKILL, which it cannot answer, and waits until it has.
  func endAtOnce() async {
    state.withLock { state in
      if state.ended == nil {
        kill(pid, SIGKILL)
      }
    }
    _ = await Task { await self.end }.value
  }

  /// `stop`, with SIGKILL for a child that has not ended `limit` after SIGTERM, which is said on standard error.
  func stop(killingAfter limit: Duration) async {
    // counted on a queue of its own: a sleeping task goes on only once the tasks' pool has a thread free, and tests that
    // block theirs hold every one
    let killing = DispatchWorkItem { [self] in
      let isKilled = state.withLock { state in
        guard state.ended == nil else { return false }
        kill(pid, SIGKILL)
        return true
      }
      if isKilled {
        FileHandle.standardError.write(
          Data("pid \(pid) had not ended \(limit) after SIGTERM: sent it SIGKILL\n".utf8))
      }
    }
    DispatchQueue(label: "vigil.harness.kill").asyncAfter(
      deadline: .now() + .nanoseconds(Int(limit / .nanoseconds(1))), execute: killing)
    await stop()
    killing.cancel()
  }
}
