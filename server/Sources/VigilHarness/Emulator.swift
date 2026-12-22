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

  /// Starts an emulator by `script` (e2e/android/emulator.sh) with the Android SDK at `sdk` and `environment`
  /// (`NAME=value` each), runs `body` once it has booted, and ends it, whether `body` returned or threw. A process of it
  /// left alive is a refusal. A test process that is killed ends nothing: its emulator keeps its memory and its pair of
  /// ports from 5554 up, which `ss -ltnp` lists, and another run takes another pair.
  ///
  /// It has an adb server of its own too, at a port of its own. One shared by the machine's runs ends with the run that
  /// started it, and a device's `adb reverse`, by which the app reaches the test's server, ends with the adb server.
  public func withEmulator<T>(
    _ script: URL, sdk: String, environment: [String],
    _ body: (Emulator) async throws -> T
  ) async throws -> T {
    // what it and all it starts are told by: their temporary folder, in the environment of each
    let folder = FileManager.default.temporaryDirectory.appending(
      path: "vigil-emulator-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let adbPort = try freePort()
    let own = [
      ("ANDROID_HOME", sdk), ("ANDROID_ADB_SERVER_PORT", "\(adbPort)"), ("TMPDIR", folder.path),
      // adb looks for emulators from 5555 up to this port, and so at none: the run's own tells it of itself, and
      // another run's is no device of this one's
      ("ADB_LOCAL_TRANSPORT_MAX_PORT", "5553"),
    ]
    let variables =
      environment.filter { variable in !own.contains { variable.hasPrefix("\($0.0)=") } }
      + own.map { "\($0.0)=\($0.1)" }
    let adb = ["\(sdk)/platform-tools/adb", "-P", "\(adbPort)"]
    try startAdbServer(adb, port: adbPort, environment: variables, in: folder)
    let result: Result<T, any Error>
    do {
      let child = try Child(
        script.path, [folder.path], environment: variables,
        output: folder.appending(path: "emulator.out").path,
        errorOutput: folder.appending(path: "emulator.err").path)
      do {
        result = .success(
          try await body(try await booted(child, adb: adb, environment: variables, in: folder)))
      } catch {
        result = .failure(error)
      }
      await child.stop(killingAfter: endLimit)
    } catch {
      result = .failure(error)
    }
    // a failure of it leaves the server alive, which the look after it finds
    let ending = Result {
      try run(adb[0], adb.dropFirst() + ["kill-server"], environment: variables, in: folder)
    }
    let left = try await stillAlive(startedIn: folder)
    guard left.isEmpty else {
      throw HarnessError(
        description: """
          \(waitedBeforeGivingUp) after the emulator \(script.path) started was ended, found alive of what it and its \
          adb server started:
          \(left.joined(separator: "\n"))
          wanted: none; fix: kill <pid> for each, and have withEmulator end what it left. \
          adb kill-server: \(ending)
          What ran with the emulator: \(result)
          """)
    }
    return try result.get()
  }

  /// Starts the run's adb server, and refuses a port at which one answered already: another's, which its owner ends.
  private func startAdbServer(
    _ adb: [String], port: UInt16, environment: [String], in folder: URL
  ) throws {
    let started = try run(
      adb[0], adb.dropFirst() + ["start-server"], environment: environment, in: folder)
    guard started.end == .exited(0), started.text.contains("daemon started successfully") else {
      throw HarnessError(
        description: """
          \(adb.joined(separator: " ")) start-server: found \(started.end) and "\(started.text)"; wanted exit 0 and \
          "daemon started successfully", a server of this run's own at 127.0.0.1:\(port); fix: where another program took \
          the port since it was found free, run the test again
          """)
    }
  }

  /// Waits until Android has booted in the emulator that `child` runs in `folder`.
  private func booted(
    _ child: Child, adb: [String], environment: [String], in folder: URL
  ) async throws -> Emulator {
    let written = ["emulator.out", "emulator.err"].map { folder.appending(path: $0) }
    let clock = ContinuousClock()
    let deadline = clock.now + bootLimit
    var seen = "no console port written under its folder's avd/running"
    while clock.now < deadline {
      guard child.isRunning else {
        throw HarnessError(
          description: """
            the emulator ended before Android had booted: found \(String(describing: await child.end)); wanted it running; \
            fix: what it wrote says why. Where that is that no port is free, `ss -ltnp` lists what listens on 5554 to 5585, \
            with the pid of each process this account can see: end the emulators that no run needs.
            \(whatWasWritten(to: written))
            """)
      }
      if let port = try consolePort(in: folder) {
        let serial = "emulator-\(port)"
        let device = adb + ["-s", serial]
        // it fails while adb has no such device, and could wait for ever on one that has stopped answering
        let asked = try run(
          "/usr/bin/timeout", ["10"] + device + ["shell", "getprop", "sys.boot_completed"],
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
  private func consolePort(in folder: URL) throws -> Int? {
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
    try FileManager.default.contentsOfDirectory(atPath: "/proc").compactMap { pid in
      guard Int(pid) != nil,
        // unreadable: another account's, or one that has just ended
        let environment = try? Data(contentsOf: URL(filePath: "/proc/\(pid)/environ")),
        environment.range(of: Data(folder.path.utf8)) != nil
      else { return nil }
      let words = (try? Data(contentsOf: URL(filePath: "/proc/\(pid)/cmdline"))) ?? Data()
      return "\(pid) " + String(decoding: words, as: UTF8.self).replacing("\0", with: " ")
    }
  }
#endif
