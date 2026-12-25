#if os(Linux)
  public import Foundation

  /// An Android emulator of one run's own, booted.
  public struct Emulator: Sendable {
    /// `emulator-<console port>`, as adb names it.
    public let serial: String
    /// The words of an adb command to this emulator, by the run's own adb server; the command's own words follow. Where
    /// that server has ended the command fails: it starts no other.
    public let adb: [String]
  }

  /// Holds each of `ports` of 127.0.0.1 that is free, so that no emulator takes it, and answers the sockets; the caller
  /// closes them.
  ///
  /// None of them listens: an adb server that any client tells of an emulator at a port (`host:emulator:<port>`, which
  /// each emulator sends to the server at the port it was given, another run's too) connects to it, and lists what
  /// takes the connection as an emulator, whatever it is; a port that refuses it is no device. Nor is SO_REUSEADDR set, by
  /// which an emulator, that sets it too, could take a port that is held and not listened on.
  public func holdPorts(_ ports: [UInt16]) -> [Int32] {
    ports.compactMap { port in
      let holder = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
      var address = sockaddr_in()
      address.sin_family = sa_family_t(AF_INET)
      address.sin_addr.s_addr = unsafe inet_addr("127.0.0.1")
      address.sin_port = port.bigEndian
      let isHeld = withUnsafePointer(to: &address) { pointer in
        unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
          unsafe bind(holder, target, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
      }
      if isHeld { return holder }
      close(holder)
      return nil
    }
  }

  /// How long an emulator may take to end once asked, which is 1 to 2 s when it has booted.
  private let endLimit: Duration = .seconds(30)

  /// How long a command of adb's to its server or the emulator may take, in seconds, as timeout(1) takes it: each
  /// answers within a second or two, and could wait for ever on a server or a device that has stopped answering.
  private let adbLimit = "20"

  /// How long the adb server may take to start: nothing tries that again, so what hangs alone is ended.
  private let adbStartLimit = "\(hangLimit.components.seconds)"

  /// How many times a run whose body threw asks whether its emulator has ended too, `pollEvery` apart: one that runs on
  /// never does.
  private let pollsForAnEmulatorsEnd = 400

  /// Starts an emulator by `script` (e2e/android/emulator.sh) with the Android SDK at `sdk` and `environment`
  /// (`NAME=value` each), runs `body` once it has booted, and ends it, whether `body` returned or threw. A process of it
  /// or of the run's adb server left alive is a refusal, and so is a file one of them holds open for writing outside the
  /// run's folder, which is deleted.
  ///
  /// A test process that is killed ends and deletes nothing. What it leaves is the emulator and the adb server with their
  /// memory, the emulator's pair of ports from 5554 up and the adb server's port (`ss -ltnp` lists them with their pids),
  /// and the run's folder, vigil-emulator-<UUID> in the temporary folder, whose disk images take about 1.4 GB. Another
  /// run takes another pair and another folder.
  ///
  /// Each run has an adb server of its own too, at a port of its own. One shared by the machine's runs ends with the run that
  /// started it, and a device's `adb reverse`, by which the app reaches the test's server, ends with the adb server. So no
  /// client of the run's starts another where that one has ended, `body`'s, the emulator's own and this function's alike:
  /// it would lack what `body` had set up, and one that `body` started would lack the variables given here and list other
  /// emulators than the run's. A `body` that throws once the server has ended fails by a refusal that says so.
  ///
  /// `bootLimit` is how long the emulator may take from its script's start until Android has booted, in which a machine
  /// without them fetches the emulator and its system image: about 40 s where both are there. `pollsForEnds` is how many
  /// times it is asked, `pollEvery` apart, whether all that the run started has ended.
  public func withEmulator<T>(
    _ script: URL, sdk: String, environment: [String], bootLimit: Duration = hangLimit,
    pollsForEnds: Int = pollsBeforeGivingUp, _ body: (Emulator) async throws -> T
  ) async throws -> T {
    let made = FileManager.default.temporaryDirectory.appending(
      path: "vigil-emulator-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
    // what it and all it starts are told by: their temporary folder, in the environment of each. By the path that /proc
    // and the script give, which has no link in it
    let folder = made.resolvingSymlinksInPath()
    defer { try? FileManager.default.removeItem(at: folder) }
    let adbPort = try freePort()
    let own = [
      ("ANDROID_HOME", sdk), ("ANDROID_ADB_SERVER_PORT", "\(adbPort)"), ("TMPDIR", folder.path),
      // the adb server writes its key and a file named for its port there, where none of `leftOut` names another place
      ("HOME", folder.path),
      // adb looks for emulators from 5555 up to this port, and so at none: the run's own tells it of itself, and
      // another run's is no device of this one's
      ("ADB_LOCAL_TRANSPORT_MAX_PORT", "5553"),
      // the emulator runs adb commands of its own, most of them once Android has booted
      ("ANDROID_ADB_SERVER_ADDRESS", clientsHost),
    ]
    // an adb command given no -H and no -P, as the emulator's own are, goes to the server this names before it reads the
    // address and the port above; and it takes its key from the folder that one of the others names, before HOME's
    let leftOut = [
      "ADB_SERVER_SOCKET", "ANDROID_USER_HOME", "ANDROID_SDK_HOME", "ANDROID_PREFS_ROOT",
    ]
    let variables =
      environment.filter { variable in
        !(own.map(\.0) + leftOut).contains { variable.hasPrefix("\($0)=") }
      }
      + own.map { "\($0.0)=\($0.1)" }
    let program = "\(sdk)/platform-tools/adb"
    let adb = [program, "-H", clientsHost, "-P", "\(adbPort)"]
    try startAdbServer(
      [program, "-H", "localhost", "-P", "\(adbPort)"], port: adbPort, environment: variables,
      in: folder)
    let written = ["emulator.out", "emulator.err"].map { folder.appending(path: $0) }
    let result: Result<T, any Error>
    var outside: Result<[String], any Error> = .success([])
    do {
      let child = try Child(
        script.path, [folder.path], environment: variables, output: written[0].path,
        errorOutput: written[1].path)
      do {
        let emulator = try await booted(
          child, adb: adb, environment: variables, in: folder, written: written, within: bootLimit)
        result = await whileItRuns(
          child, written: written,
          adbServer: { look(atServerOf: adb, environment: variables, in: folder) },
          { try await body(emulator) })
      } catch {
        result = .failure(error)
      }
      outside = Result { try filesHeldForWriting(outside: folder) }
      await child.stop(killingAfter: endLimit)
    } catch {
      result = .failure(error)
    }
    // it answers 0 where none runs, and 1 where the server ends as another's kill-server asked it to before this one was
    // answered: whether the server is left is told by its process below, and this only says why
    let killServer = adb.joined(separator: " ") + " kill-server"
    let ending: String
    var hasAnswered0 = false
    do {
      let ended = try run(
        "/usr/bin/timeout", [adbLimit] + adb + ["kill-server"], environment: variables, in: folder)
      ending = "\(killServer): \(ended.end) and \"\(ended.text)\""
      hasAnswered0 = ended.end == .exited(0)
    } catch {
      ending = "\(killServer), run by /usr/bin/timeout: \(error)"
    }
    var faults: [String] = []
    do {
      let left = try await stillAlive(startedIn: folder, polls: pollsForEnds)
      if !left.isEmpty {
        faults.append(
          """
          \(pollEvery * pollsForEnds) after the emulator \(script.path) started was ended, found alive of what it and its \
          adb server started:
          \(left.joined(separator: "\n"))
          wanted: none; fix: kill <pid> for each, and have withEmulator end what it left. The adb server was asked to end \
          by \(ending)
          """)
      } else if !hasAnswered0 {
        FileHandle.standardError.write(
          Data(
            """
            withEmulator: the run's adb server was asked to end by \(ending); wanted exited(0). None of what the run \
            started is left alive, so this fails no test.

            """.utf8))
      }
    } catch {
      faults.append(
        """
        /proc, looked through for what the emulator \(script.path) started and its adb server left alive: found \(error); \
        wanted the environ and cmdline of each process of this account; fix: of the error not known, look at what it \
        names; `grep -ls \(folder.path) /proc/[0-9]*/environ` lists what is left, by its pid: kill <pid> for each. The adb \
        server was asked to end by \(ending)
        """)
    }
    do {
      let held = try outside.get()
      if !held.isEmpty {
        faults.append(
          """
          processes of the run held files open for writing outside its folder \(folder.path), which stay when that \
          folder is deleted. Found, each file with the pid and the command that held it:
          \(held.joined(separator: "\n"))
          wanted: none; fix: name that folder to the program that writes the file, and delete the file. The emulator and \
          its helpers take it from \(script.path), as by ANDROID_TMP; adb takes it from the variables withEmulator gives \
          (\(#filePath)), as by HOME
          """)
      }
    } catch {
      faults.append(
        """
        /proc, looked through for files the run held open for writing outside its folder \(folder.path): found \(error); \
        wanted the fd and fdinfo of each process of the run; fix: not known, look at what the error names. Whether such a \
        file is left is not known either: look in /tmp and the account's home for one written during this run
        """)
    }
    guard faults.isEmpty else {
      throw HarnessError(
        description: (faults + ["What ran with the emulator: \(result)"]).joined(separator: "\n"))
    }
    return try result.get()
  }

  /// Runs `body`, and where it threw and `child`, the emulator, or the run's adb server has ended, answers a failure that
  /// says so, with the body's own error after it: that one names only a device or a server adb did not find. Where `body`
  /// returned all the same, the end is said on standard error alone.
  private func whileItRuns<T>(
    _ child: Child, written: [URL], adbServer: () -> AdbServer, _ body: () async throws -> T
  ) async -> Result<T, any Error> {
    do {
      let answer = try await body()
      if let found = adbServer().words {
        FileHandle.standardError.write(
          Data(
            """
            withEmulator: when the test's body returned, \(found)
            The body threw nothing, so this fails no test.

            """.utf8))
      }
      if !child.isRunning, let end = await child.end {
        FileHandle.standardError.write(
          Data(
            """
            withEmulator: the emulator had ended when the test's body returned: found \(end); wanted it running until \
            then. The body threw nothing, so this fails no test.

            """.utf8))
      }
      return .success(answer)
    } catch {
      let failure = error
      // what is known of each thing the test ran on that had ended
      let server = adbServer()
      var ends = server.words.map { ["while the test ran, \($0)"] } ?? []
      let hasServerEnded = if case .ended = server { true } else { false }
      // adb misses the device before the emulator's end is known here, by a second or two where it was asked to end: so
      // a body that throws while its emulator runs on is answered only after `pollsForAnEmulatorsEnd`, but where the
      // adb server's end says why already
      let hasEnded =
        hasServerEnded
        ? !child.isRunning
        : (try? await becomesTrue(within: pollsForAnEmulatorsEnd) { !child.isRunning })
          ?? !child.isRunning
      if hasEnded, let end = await child.end {
        ends.append(
          """
          the emulator ended while the test ran: found \(end); wanted it running until the test had ended; fix: \
          \(whyItEnded)
          \(whatWasWritten(to: written))
          """)
      }
      guard !ends.isEmpty else { return .failure(failure) }
      return .failure(
        HarnessError(
          description: (ends + ["What the test then failed with: \(failure)"])
            .joined(separator: "\n")))
    }
  }

  /// Where to look for why an emulator ended by itself.
  private let whyItEnded = """
    what it wrote, below, says why. A signaled(\(SIGKILL)) with no word of why there is most likely \
    the kernel's, at the memory limit of the session or the container the test runs in: give it more, or run less beside it.
    """

  /// What the run's adb server is called by in every command but the one that starts it. adb takes a server at
  /// `localhost`, or at no host named, for one of its own, and starts another where none answers; one at an address it
  /// takes for another machine's, and fails with "cannot start server on remote host".
  private let clientsHost = "127.0.0.1"

  /// The run's adb server, as a look at it found it; each but the first with the words of a refusal.
  private enum AdbServer {
    case answers
    case ended(String)
    /// It did not answer in time, or could not be asked.
    case notKnown(String)

    var words: String? {
      switch self {
      case .answers: nil
      case .ended(let words), .notKnown(let words): words
      }
    }
  }

  /// Asks the run's adb server for its devices. No client of the run's starts another server, so one that answers is the
  /// one that withEmulator started.
  private func look(
    atServerOf adb: [String], environment: [String], in folder: URL
  ) -> AdbServer {
    let command = (adb + ["devices"]).joined(separator: " ")
    let asked: (end: ChildEnd, text: String)
    do {
      asked = try run(
        "/usr/bin/timeout", [adbLimit] + adb + ["devices"], environment: environment, in: folder)
    } catch {
      return .notKnown(
        """
        whether the run's adb server had ended is not known: \(command), run by /usr/bin/timeout: found \(error); \
        wanted it run and its output read; fix: of the error not known, look at what it names
        \(adbLog(in: folder))
        """)
    }
    switch asked.end {
    case .exited(0): return .answers
    // adb's own, where nothing listens at the port
    case .exited(1):
      return .ended(
        """
        the run's adb server had ended, and with it each `adb reverse`, by which the app reaches the test's server: \
        \(command): found \(asked.end) and "\(asked.text)"; wanted exit 0, by the server that ran since before the \
        emulator; fix: what it wrote, below, says why. "killed by remote request" is a client's kill-server, or a client \
        of another version of adb, which "callchain" names with what ran it: have it name another port. Nothing there of \
        an end is a signal's: the kernel's at a memory limit (`journalctl -k`), or a kill by pid or name
        \(adbLog(in: folder))
        """)
    default:
      return .notKnown(
        """
        the run's adb server did not answer: \(command): found \(asked.end) and "\(asked.text)"; wanted exit 0; fix: \
        exited(124) is timeout's, after \(adbLimit) s: look at the machine's load
        \(adbLog(in: folder))
        """)
    }
  }

  /// What the run's adb server wrote to its log, for a refusal, as the run's folder is deleted before one is read.
  private func adbLog(in folder: URL) -> String {
    whatWasWritten(to: [folder.appending(path: "adb.\(getuid()).log")])
  }

  /// Starts the run's adb server, and refuses a port at which one answered already: another's, which its owner ends.
  private func startAdbServer(
    _ adb: [String], port: UInt16, environment: [String], in folder: URL
  ) throws {
    let started = try run(
      "/usr/bin/timeout", [adbStartLimit] + adb + ["start-server"], environment: environment,
      in: folder)
    guard started.end == .exited(0), started.text.contains("daemon started successfully") else {
      throw HarnessError(
        description: """
          \(adb.joined(separator: " ")) start-server: found \(started.end) and "\(started.text)"; wanted exit 0 and \
          "daemon started successfully", a server of this run's own at 127.0.0.1:\(port); fix: where another program took \
          the port since it was found free, run the test again; exited(124) is timeout's, after \(adbStartLimit) s, which \
          only a hang meets: read the adb server's log and what holds port \(port)
          \(adbLog(in: folder))
          """)
    }
  }

  /// Waits until Android has booted in the emulator that `child` runs in `folder`.
  private func booted(
    _ child: Child, adb: [String], environment: [String], in folder: URL, written: [URL],
    within bootLimit: Duration
  ) async throws -> Emulator {
    let clock = ContinuousClock()
    let deadline = clock.now + bootLimit
    var seen = "no console port written under its folder's avd/running"
    // Android is asked through the adb server, so at the limit the words of the last look at it, where it got no answer,
    // are why Android is not known to have booted
    var lastLook = AdbServer.answers
    while clock.now < deadline {
      if !child.isRunning, let end = await child.end {
        throw HarnessError(
          description: """
            the emulator ended before Android had booted: found \(end); wanted it running; fix: \(whyItEnded) Where it is \
            that no port is free, `ss -tanp` lists what holds 5554 to 5585, with the pid of each process this account \
            can see. `ps -o args= -p <pid>` prints its command and `ps -o args= -p $(ps -o ppid= -p <pid>)` its parent's: \
            an emulator whose parent is neither a test nor a shell was left by a run that was killed, so kill <pid> ends \
            one that no run needs.
            \(whatWasWritten(to: written))
            """)
      }
      lastLook = look(atServerOf: adb, environment: environment, in: folder)
      // the one that ended is never started again; one that is slow to answer is asked again, as Android is
      if case .ended(let words) = lastLook {
        throw HarnessError(description: "before Android had booted, \(words)")
      }
      if let port = try consolePort(in: folder) {
        let serial = "emulator-\(port)"
        let device = adb + ["-s", serial]
        // it fails while adb has no such device
        let asked = try run(
          "/usr/bin/timeout", [adbLimit] + device + ["shell", "getprop", "sys.boot_completed"],
          environment: environment, in: folder)
        if asked.text.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
          return Emulator(serial: serial, adb: device)
        }
        seen =
          "\(serial) answers getprop sys.boot_completed with \(asked.end) and \"\(asked.text)\""
      }
      try await pause(for: .milliseconds(500))
    }
    throw HarnessError(
      description: """
        Android did not boot in the emulator within \(bootLimit): found \(seen); wanted sys.boot_completed 1; fix: not \
        known, look at what it wrote and at the machine's load.
        \(whatWasWritten(to: written))\(lastLook.words.map { "\nAt the last look at the adb server, \($0)" } ?? "")
        """)
  }

  /// The console port of the one emulator that runs in `folder`; nil until it has written it, into
  /// `avd/running/pid_<pid>.ini`, a line `port.serial=<port>`.
  func consolePort(in folder: URL) throws -> Int? {
    let running = folder.appending(path: "avd/running")
    guard FileManager.default.fileExists(atPath: running.path) else { return nil }
    let files = try FileManager.default.contentsOfDirectory(atPath: running.path)
    guard let file = files.first(where: { $0.hasSuffix(".ini") }) else { return nil }
    // the last line may be half written
    let lines = try String(contentsOf: running.appending(path: file), encoding: .utf8)
      .split(separator: "\n", omittingEmptySubsequences: false).dropLast()
    let name = "port.serial="
    return lines.first { $0.hasPrefix(name) }.flatMap { Int($0.dropFirst(name.count)) }
  }

  /// Waits until no process started in `folder` is alive, asking `polls` times, whether or not the calling task is
  /// cancelled, and answers those that are: the emulator's helpers (netsimd, crashpad_handler) end by themselves a
  /// moment after it.
  private func stillAlive(startedIn folder: URL, polls: Int) async throws -> [String] {
    try await Task {
      var left: [String] = []
      _ = try await becomesTrue(within: polls) {
        left = try processes(startedIn: folder)
        return left.isEmpty
      }
      return left
    }.value
  }

  /// Each process of this account with `folder` in its environment, as its pid and its command line: a helper that left
  /// the emulator's process group and has another parent is found too.
  func processes(startedIn folder: URL) throws -> [String] {
    try pids(startedIn: folder).compactMap { pid in try commandLine(of: pid).map { "\(pid) \($0)" }
    }
  }

  /// The words of the process `pid`, a space after each; nil for one that has ended.
  private func commandLine(of pid: Int) throws -> String? {
    let words = try unlessEndedOrAnothers {
      try Data(contentsOf: URL(filePath: "/proc/\(pid)/cmdline"))
    }
    // empty for one that has ended and was not reaped yet
    guard let words, !words.isEmpty else { return nil }
    return String(decoding: words, as: UTF8.self).replacing("\0", with: " ")
  }

  private func pids(startedIn folder: URL) throws -> [Int] {
    try FileManager.default.contentsOfDirectory(atPath: "/proc").compactMap { Int($0) }.filter {
      pid in
      let environment = try unlessEndedOrAnothers {
        try Data(contentsOf: URL(filePath: "/proc/\(pid)/environ"))
      }
      return environment?.range(of: Data(folder.path.utf8)) != nil
    }
  }

  /// Each file that a process started in `folder` holds open for writing and that lies outside it, as the path, the pid
  /// and the process's command line. A file written and closed again is not seen; the emulator holds its disk images, the
  /// large ones, all along.
  func filesHeldForWriting(outside folder: URL) throws -> [String] {
    // a process holds one file by several descriptors
    var held: [String] = []
    for pid in try pids(startedIn: folder) {
      let descriptors = try unlessEndedOrAnothers {
        try FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/fd")
      }
      for descriptor in descriptors ?? [] {
        let path = try unlessEndedOrAnothers {
          try fileHeldForWriting(pid: pid, descriptor: descriptor)
        }
        guard let path = path ?? nil, !path.hasPrefix(folder.path + "/") else { continue }
        let line = "\(path) held by \(pid) \(try commandLine(of: pid) ?? "(ended since)")"
        if !held.contains(line) { held.append(line) }
      }
    }
    return held.sorted()
  }

  /// The path of the file that `descriptor` of the process `pid` is, open for writing; nil for one open for reading, and
  /// for what is no file of a disk: a socket, a device, memory.
  private func fileHeldForWriting(pid: Int, descriptor: String) throws -> String? {
    let path = try FileManager.default.destinationOfSymbolicLink(
      atPath: "/proc/\(pid)/fd/\(descriptor)")
    // of a file already deleted the path ends " (deleted)", and there is none by it
    let type = try FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType
    guard type == .typeRegular else { return nil }
    let about = try String(
      contentsOfFile: "/proc/\(pid)/fdinfo/\(descriptor)", encoding: .utf8)
    let line = about.split(separator: "\n").first { $0.hasPrefix("flags:") }
    let digits = line?.dropFirst("flags:".count).trimmingCharacters(in: .whitespaces)
    guard let digits, let flags = Int32(digits, radix: 8) else {
      throw HarnessError(
        description: """
          /proc/\(pid)/fdinfo/\(descriptor): found "\(about)"; wanted a line flags: with an octal number; fix: not known, \
          look at what proc_pid_fdinfo(5) says of this kernel
          """)
    }
    return flags & O_ACCMODE == O_RDONLY ? nil : path
  }

  /// What `read` answers of a process under /proc; nil where there is no such file or process, as it has ended, and where
  /// this account may not read it, as it is another's. Any other error is thrown.
  func unlessEndedOrAnothers<T>(_ read: () throws -> T) throws -> T? {
    do {
      return try read()
    } catch let error as CocoaError
      where [.fileReadNoSuchFile, .fileNoSuchFile, .fileReadNoPermission].contains(error.code)
      || (error.underlying as? POSIXError)?.code == .ESRCH
    {
      return nil
    }
  }
#endif
