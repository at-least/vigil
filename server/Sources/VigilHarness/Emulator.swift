#if os(Linux)
  public import Foundation

  /// An Android emulator of one run's own, booted.
  public struct Emulator: Sendable {
    /// `emulator-<console port>`, as adb names it.
    public let serial: String
    /// The words of an adb command to this emulator, by the run's own adb server; the command's own words follow.
    public let adb: [String]
  }

  /// How long an emulator may take from its script's start until Android has booted, in which a machine without them
  /// fetches the emulator and its system image: about 40 s where both are there.
  private let bootLimit: Duration = .seconds(600)

  /// How long an emulator may take to end once asked, which is 1 to 2 s when it has booted.
  private let endLimit: Duration = .seconds(30)

  /// How long a command of adb's to its server or the emulator may take, in seconds, as timeout(1) takes it: each
  /// answers within a second or two, and could wait for ever on a server or a device that has stopped answering.
  private let adbLimit = "20"

  /// Starts an emulator by `script` (e2e/android/emulator.sh) with the Android SDK at `sdk` and `environment`
  /// (`NAME=value` each), runs `body` once it has booted, and ends it, whether `body` returned or threw. A process of it
  /// left alive is a refusal, and so is a file it holds open for writing outside the run's folder, which is deleted. A
  /// test process that is killed ends nothing: its emulator keeps its memory and its pair of ports from 5554 up, which
  /// `ss -ltnp` lists, and another run takes another pair.
  ///
  /// It has an adb server of its own too, at a port of its own. One shared by the machine's runs ends with the run that
  /// started it, and a device's `adb reverse`, by which the app reaches the test's server, ends with the adb server.
  public func withEmulator<T>(
    _ script: URL, sdk: String, environment: [String],
    _ body: (Emulator) async throws -> T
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
      // the adb server writes its key and a file named for its port there
      ("HOME", folder.path),
      // adb looks for emulators from 5555 up to this port, and so at none: the run's own tells it of itself, and
      // another run's is no device of this one's
      ("ADB_LOCAL_TRANSPORT_MAX_PORT", "5553"),
    ]
    let variables =
      environment.filter { variable in !own.contains { variable.hasPrefix("\($0.0)=") } }
      + own.map { "\($0.0)=\($0.1)" }
    let adb = ["\(sdk)/platform-tools/adb", "-P", "\(adbPort)"]
    try startAdbServer(adb, port: adbPort, environment: variables, in: folder)
    let written = ["emulator.out", "emulator.err"].map { folder.appending(path: $0) }
    let result: Result<T, any Error>
    var outside: Result<[String], any Error> = .success([])
    do {
      let child = try Child(
        script.path, [folder.path], environment: variables, output: written[0].path,
        errorOutput: written[1].path)
      do {
        let emulator = try await booted(
          child, adb: adb, environment: variables, in: folder, written: written)
        result = await whileItRuns(child, written: written) { try await body(emulator) }
      } catch {
        result = .failure(error)
      }
      outside = Result { try filesHeldForWriting(outside: folder) }
      await child.stop(killingAfter: endLimit)
    } catch {
      result = .failure(error)
    }
    var faults: [String] = []
    // it answers 0 where none runs. A server that a client started anew after the run's own ended has no folder in its
    // environment, so the look below does not see it: this ends whichever answers at the port
    do {
      let ending = try run(
        "/usr/bin/timeout", [adbLimit] + adb + ["kill-server"], environment: variables, in: folder)
      if ending.end != .exited(0) {
        faults.append(
          """
          \(adb.joined(separator: " ")) kill-server: found \(ending.end) and "\(ending.text)"; wanted exit 0; fix: \
          `ss -ltnp` names the pid that listens on \(adbPort), the run's adb server: kill <pid>
          """)
      }
    } catch {
      faults.append("adb kill-server did not run: \(error)")
    }
    do {
      let left = try await stillAlive(startedIn: folder)
      if !left.isEmpty {
        faults.append(
          """
          \(waitedBeforeGivingUp) after the emulator \(script.path) started was ended, found alive of what it and its \
          adb server started:
          \(left.joined(separator: "\n"))
          wanted: none; fix: kill <pid> for each, and have withEmulator end what it left
          """)
      }
    } catch {
      faults.append("what the run left alive could not be looked for: \(error)")
    }
    do {
      let held = try outside.get()
      if !held.isEmpty {
        faults.append(
          """
          the emulator \(script.path) started, or the run's adb server, held files open for writing outside the run's \
          folder \(folder.path), which stay when that folder is deleted, each after its process:
          \(held.joined(separator: "\n"))
          wanted: none; fix: have the script name that folder to the program that writes them, as it does by ANDROID_TMP, \
          and delete the files
          """)
      }
    } catch {
      faults.append(
        "the files held open outside the run's folder could not be looked for: \(error)")
    }
    guard faults.isEmpty else {
      throw HarnessError(
        description: (faults + ["What ran with the emulator: \(result)"]).joined(separator: "\n"))
    }
    return try result.get()
  }

  /// Runs `body`, and where it threw and `child`, the emulator, has ended, answers a failure that says so, with the
  /// body's own error after it: that one names only a device adb did not find.
  private func whileItRuns<T>(
    _ child: Child, written: [URL], _ body: () async throws -> T
  ) async -> Result<T, any Error> {
    do {
      return .success(try await body())
    } catch {
      let failure = error
      // adb misses the device a moment before the emulator's end is known here
      let hasEnded = (try? await becomesTrue(within: 20) { !child.isRunning }) ?? !child.isRunning
      guard hasEnded, let end = await child.end else { return .failure(failure) }
      return .failure(
        HarnessError(
          description: """
            the emulator ended while the test ran: found \(end); wanted it running until the test had ended; fix: \
            \(whyItEnded)
            \(whatWasWritten(to: written))
            What the test then failed with: \(failure)
            """))
    }
  }

  /// Where to look for why an emulator ended by itself.
  private let whyItEnded = """
    what it wrote, below, says why. A signaled(\(SIGKILL)) with no word of why there is most likely \
    the kernel's, at the memory limit of the session or the container the test runs in: give it more, or run less beside it.
    """

  /// Starts the run's adb server, and refuses a port at which one answered already: another's, which its owner ends.
  private func startAdbServer(
    _ adb: [String], port: UInt16, environment: [String], in folder: URL
  ) throws {
    let started = try run(
      "/usr/bin/timeout", [adbLimit] + adb + ["start-server"], environment: environment, in: folder)
    guard started.end == .exited(0), started.text.contains("daemon started successfully") else {
      throw HarnessError(
        description: """
          \(adb.joined(separator: " ")) start-server: found \(started.end) and "\(started.text)"; wanted exit 0 and \
          "daemon started successfully", a server of this run's own at 127.0.0.1:\(port); fix: where another program took \
          the port since it was found free, run the test again; exited(124) is timeout's, \
          after \(adbLimit) s: look at the machine's load
          """)
    }
  }

  /// Waits until Android has booted in the emulator that `child` runs in `folder`.
  private func booted(
    _ child: Child, adb: [String], environment: [String], in folder: URL, written: [URL]
  ) async throws -> Emulator {
    let clock = ContinuousClock()
    let deadline = clock.now + bootLimit
    var seen = "no console port written under its folder's avd/running"
    while clock.now < deadline {
      if !child.isRunning, let end = await child.end {
        throw HarnessError(
          description: """
            the emulator ended before Android had booted: found \(end); wanted it running; fix: \(whyItEnded) Where it is \
            that no port is free, `ss -ltnp` lists what listens on 5554 to 5585, with the pid of each process this account \
            can see, and `ps -o ppid=,args= -p <pid>` its parent and command: an emulator whose parent is neither a test \
            nor a shell was left by a run that was killed, so kill <pid> ends one that no run needs.
            \(whatWasWritten(to: written))
            """)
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
      try await Task.sleep(for: .milliseconds(500))
    }
    throw HarnessError(
      description: """
        Android did not boot in the emulator within \(bootLimit): found \(seen); wanted sys.boot_completed 1; fix: not \
        known, look at what it wrote and at the machine's load.
        \(whatWasWritten(to: written))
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

  /// Waits until no process started in `folder` is alive, at most `waitedBeforeGivingUp`, whether or not the calling task
  /// is cancelled, and answers those that are: the emulator's helpers (netsimd, crashpad_handler) end by themselves a
  /// moment after it.
  private func stillAlive(startedIn folder: URL) async throws -> [String] {
    try await Task {
      var left: [String] = []
      _ = try await becomesTrue {
        left = try processes(startedIn: folder)
        return left.isEmpty
      }
      return left
    }.value
  }

  /// Each process of this account with `folder` in its environment, as its pid and its command line: a helper that left
  /// the emulator's process group and has another parent is found too.
  func processes(startedIn folder: URL) throws -> [String] {
    try pids(startedIn: folder).compactMap { pid in
      // empty for a process that ended since its environment was read
      guard
        let words = try ofAProcess({ try Data(contentsOf: URL(filePath: "/proc/\(pid)/cmdline")) }),
        !words.isEmpty
      else { return nil }
      return "\(pid) " + String(decoding: words, as: UTF8.self).replacing("\0", with: " ")
    }
  }

  private func pids(startedIn folder: URL) throws -> [Int] {
    try FileManager.default.contentsOfDirectory(atPath: "/proc").compactMap { Int($0) }.filter {
      pid in
      let environment = try ofAProcess {
        try Data(contentsOf: URL(filePath: "/proc/\(pid)/environ"))
      }
      return environment?.range(of: Data(folder.path.utf8)) != nil
    }
  }

  /// Each file that a process started in `folder` holds open for writing and that lies outside it, as the pid and the
  /// path. A file written and closed again is not seen; the emulator holds its disk images, the large ones, all along.
  func filesHeldForWriting(outside folder: URL) throws -> [String] {
    // a process holds one file by several descriptors
    var held: [String] = []
    for pid in try pids(startedIn: folder) {
      let descriptors = try ofAProcess {
        try FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/fd")
      }
      for descriptor in descriptors ?? [] {
        let path = try ofAProcess { try fileHeldForWriting(pid: pid, descriptor: descriptor) }
        guard let path = path ?? nil, !path.hasPrefix(folder.path + "/") else { continue }
        let line = "\(pid) \(path)"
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
  func ofAProcess<T>(_ read: () throws -> T) throws -> T? {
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
