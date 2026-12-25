#if os(Linux)
  import Foundation
  import Testing

  @testable import VigilHarness

  /// What withEmulator looks for once the emulator was ended: a process that has another parent and a session of its own,
  /// as the emulator's crash handler does, is found by the folder it was started with.
  @Test func aProcessLeftAliveIsFoundByTheFolderItWasStartedWith() async throws {
    try await withFolder { folder in
      let started = try run(
        "/bin/sh", ["-c", "setsid sleep 3600 >/dev/null & echo $!"],
        environment: ["TMPDIR=\(folder.path)"],
        in: folder)
      let pid = try #require(Int32(started.text.split(separator: "\n").first ?? ""), "\(started)")
      var isEnded = false
      defer { if !isEnded { kill(pid, SIGKILL) } }
      var found: [String] = []
      let isFound = try await becomesTrue {
        found = try processes(startedIn: folder)
        return found == ["\(pid) sleep 3600 "]
      }
      #expect(isFound, "the folder's processes: \(found)")
      kill(pid, SIGKILL)
      isEnded = true
      let isGone = try await becomesTrue {
        found = try processes(startedIn: folder)
        return found.isEmpty
      }
      #expect(isGone, "the folder's processes: \(found)")
    }
  }

  @Test func ofAProcessThatEndedOrIsAnothersNothingIsRead() throws {
    let ended = CocoaError(
      .fileReadUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(.ESRCH)])
    for error in [CocoaError(.fileReadNoSuchFile), CocoaError(.fileReadNoPermission), ended] {
      #expect(try unlessEndedOrAnothers { throw error } == Int?.none)
    }
    #expect(throws: CocoaError.self) {
      try unlessEndedOrAnothers { throw CocoaError(.fileReadCorruptFile) }
    }
  }

  @Test func theConsolePortIsReadOnceItsLineIsWholeAndFromThatLine() async throws {
    try await withFolder { folder in
      #expect(try consolePort(in: folder) == nil)
      let running = folder.appending(path: "avd/running")
      try FileManager.default.createDirectory(at: running, withIntermediateDirectories: true)
      #expect(try consolePort(in: folder) == nil)
      let file = running.appending(path: "pid_4711.ini")
      for (written, port) in [
        ("", nil), ("avd.name=vigil\nport.serial=55", nil),
        ("avd.name=vigil\nport.serial=5556\nport.adb=55", 5556),
      ] {
        try Data(written.utf8).write(to: file)
        #expect(try consolePort(in: folder) == port, "written: \(written)")
      }
    }
  }

  private let isAdbThere =
    ProcessInfo.processInfo.environment["ANDROID_HOME"].map {
      FileManager.default.isExecutableFile(atPath: "\($0)/platform-tools/adb")
    } ?? false

  /// Runs `body` with a stand-in for the emulator's script, whose Android has booted at once, and one for adb, whose
  /// server is a sleep that `startServer` starts and `killServer` is to end, and whose `adb devices` ends with `devicesEnd`.
  /// As adb itself, `startServer` answers once its server runs: the shell's child opens its file before it becomes the sleep.
  /// The script holds `outside`.emulator open for writing and the server `outside`.adb, and the script is killed 2 s after
  /// `ending` is there, as a booted emulator takes that long to end once asked.
  private func withStandIn(
    startServer: String = """
    sleep 3600 3>"$OUTSIDE.adb" &
    echo $! >"$TMPDIR/server.pid"
    until grep -q ^sleep "/proc/$!/cmdline"; do sleep 0.01; done
    echo daemon started successfully
    """, devicesEnd: Int = 0, killServer: String = #"kill "$(cat "$TMPDIR/server.pid")""#,
    pollsForEnds: Int = pollsBeforeGivingUp,
    _ body: (_ ending: URL) async throws -> Void
  ) async throws {
    try await withFolder { folder in
      let sdk = folder.appending(path: "sdk")
      let script = folder.appending(path: "emulator.sh")
      let adb = sdk.appending(path: "platform-tools/adb")
      let (outside, ending) = (folder.appending(path: "outside"), folder.appending(path: "ending"))
      for (file, text) in [
        (
          script,
          """
          #!/bin/sh
          exec 3>"$OUTSIDE.emulator" 4>"$1/inside"
          mkdir -p "$1/avd/running"
          echo port.serial=5554 >"$1/avd/running/pid_$$.ini"
          echo the last words
          while [ ! -e "$ENDING" ]; do sleep 0.05; done
          sleep 2
          kill -KILL $$
          """
        ),
        (
          adb,
          """
          #!/bin/sh
          case "$*" in
            *start-server)
              \(startServer)
              ;;
            *kill-server) \(killServer) ;;
            *devices) exit \(devicesEnd) ;;
            *getprop*) echo 1 ;;
          esac
          """
        ),
      ] {
        try writeProgram(text, to: file)
      }
      // a server that `killServer` did not end, or that no refusal named, is told by OUTSIDE in its environment
      defer {
        for left in (try? processes(startedIn: folder)) ?? [] {
          if let pid = left.split(separator: " ").first.flatMap({ Int32($0) }) {
            kill(pid, SIGKILL)
          }
        }
      }
      try await withEmulator(
        script, sdk: sdk.path,
        environment: ["PATH=/usr/bin:/bin", "OUTSIDE=\(outside.path)", "ENDING=\(ending.path)"],
        pollsForEnds: pollsForEnds
      ) { _ in try await body(ending) }
    }
  }

  /// Runs `body` with adb itself, but for the commands `standIns` answers, cases of a shell's `case`, and a stand-in for the
  /// emulator's script, which first runs adb with the words `first` and then runs `adb devices` over and over, as an
  /// emulator runs adb commands of its own, with a line in `calls` after each, its exit status. `calls` is a link to a file
  /// in the run's folder, as withEmulator refuses one that it finds held open for writing outside.
  private func withAdb(
    standIns: String, first: String, environment: [String] = [],
    bootLimit: Duration = hangLimit,
    _ body: (_ emulator: Emulator, _ calls: URL) async throws -> Void
  ) async throws {
    let android = try #require(ProcessInfo.processInfo.environment["ANDROID_HOME"])
    try await withFolder { folder in
      let sdk = folder.appending(path: "sdk")
      let script = folder.appending(path: "emulator.sh")
      let calls = folder.appending(path: "calls")
      try writeProgram(
        """
        #!/bin/sh
        case "$*" in
          \(standIns)
          *) exec "\(android)/platform-tools/adb" "$@" ;;
        esac
        """, to: sdk.appending(path: "platform-tools/adb"))
      try writeProgram(
        """
        #!/bin/sh
        : >"$1/calls"
        ln -s "$1/calls" "$CALLS"
        "$ANDROID_HOME/platform-tools/adb" \(first)
        mkdir -p "$1/avd/running"
        echo port.serial=5554 >"$1/avd/running/pid_$$.ini"
        while :; do
          "$ANDROID_HOME/platform-tools/adb" devices
          echo "$?" >>"$1/calls"
          sleep 0.05
        done
        """, to: script)
      try await withEmulator(
        script, sdk: sdk.path,
        environment: ["PATH=/usr/bin:/bin", "CALLS=\(calls.path)"] + environment,
        bootLimit: bootLimit
      ) { emulator in try await body(emulator, calls) }
    }
  }

  /// A server started in place of the run's own, by the emulator's adb calls or the test's, has no `adb reverse` of the
  /// test's, and one the test started also lists other emulators than the run's.
  @Test(.enabled(if: isAdbThere, "ANDROID_HOME names no Android SDK with adb"))
  func whereTheRunsAdbServerHasEndedNoOtherIsStartedAndTheFailureSaysSo() async throws {
    let refusal = await #expect(throws: HarnessError.self) {
      try await withAdb(standIns: "*getprop*) echo 1 ;;", first: "version") { emulator, calls in
        /// adb as a test's body runs it, which has none of the run's variables.
        func adb(_ words: [String]) throws -> (end: ChildEnd, text: String) {
          try run(
            emulator.adb[0], emulator.adb.dropFirst() + words, environment: ["PATH=/usr/bin:/bin"],
            in: calls.deletingLastPathComponent())
        }
        func count() throws -> Int {
          try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").count
        }
        #expect(try adb(["devices"]).end == .exited(0), "the run's adb server runs")
        #expect(try adb(["kill-server"]).end == .exited(0))
        // of two calls of the emulator's that end from now on, the second began after the server's end
        let before = try count()
        let hasCalled = try await becomesTrue { try count() >= before + 2 }
        #expect(hasCalled, "the emulator's adb calls ended")
        let asked = try adb(["devices"])
        #expect(asked.end == .exited(1), "an adb server answered: \(asked.text)")
        throw HarnessError(description: "adb devices: \(asked.end)")
      }
    }
    let said = refusal?.description ?? ""
    for words in [
      "while the test ran, the run's adb server had ended", "adb server killed by remote request",
      "What the test then failed with: adb devices: exited(1)",
    ] {
      #expect(said.contains(words), "\(said)")
    }
  }

  /// An emulator tells the adb server at the port it was given of itself, so the run's server hears of another run's
  /// where that run's own had the same port before.
  @Test(.enabled(if: isAdbThere, "ANDROID_HOME names no Android SDK with adb"))
  func anAdbServerToldOfAnEmulatorAtAHeldPortListsNone() async throws {
    var held: UInt16 = 0
    var holders: [Int32] = []
    // a child that a test beside this one starts holds the socket the port was found free by until it runs its program
    while holders.isEmpty {
      held = try freePort()
      holders = holdPorts([held])
    }
    defer { for holder in holders { close(holder) } }
    #expect(holdPorts([held]).isEmpty, "a held port is taken by no other")
    try await withAdb(standIns: "*getprop*) echo 1 ;;", first: "version") { emulator, calls in
      let folder = calls.deletingLastPathComponent()
      let named = try #require(emulator.adb.firstIndex(of: "-P"))
      let server = emulator.adb[named + 1]
      // the server closes the connection once it has looked at the port, and `cat` ends then
      let told = try run(
        "/bin/bash",
        [
          "-c",
          """
          told="host:emulator:$1"
          exec 3<>"/dev/tcp/127.0.0.1/$0"
          printf '%04x%s' "${#told}" "$told" >&3
          cat <&3
          """, server, "\(held)",
        ], environment: ["PATH=/usr/bin:/bin"], in: folder)
      #expect(told.end == .exited(0), "\(told.text)")
      let listed = try run(
        emulator.adb[0], emulator.adb.dropFirst() + ["devices"],
        environment: ["PATH=/usr/bin:/bin"],
        in: folder)
      #expect(listed.end == .exited(0))
      #expect(!listed.text.contains("emulator-"), "\(listed.text)")
    }
  }

  /// At once: a wait that goes on until the emulator's time to boot is over, here an hour, meets the time limit.
  @Test(
    .enabled(if: isAdbThere, "ANDROID_HOME names no Android SDK with adb"),
    .timeLimit(.minutes(10)))
  func anAdbServerThatEndsBeforeAndroidHasBootedIsNamedAtOnce() async throws {
    let refusal = await #expect(throws: HarnessError.self) {
      try await withAdb(standIns: "", first: "kill-server", bootLimit: .seconds(3_600)) { _, _ in }
    }
    let said = refusal?.description ?? ""
    #expect(said.contains("before Android had booted, the run's adb server had ended"), "\(said)")
  }

  /// adb answers so where the server ends, as another's kill-server asked it to, before this one was answered.
  @Test(.enabled(if: isAdbThere, "ANDROID_HOME names no Android SDK with adb"))
  func anAdbServerThatEndsWhileItIsAskedToIsNoFault() async throws {
    let android = try #require(ProcessInfo.processInfo.environment["ANDROID_HOME"])
    try await withAdb(
      standIns: """
        *getprop*) echo 1 ;;
          *kill-server)
            "\(android)/platform-tools/adb" "$@"
            echo 'error: failed to read response from server' >&2
            exit 1
            ;;
        """, first: "version"
    ) { emulator, _ in
      #expect(emulator.serial == "emulator-5554")
    }
  }

  /// The run's folder, and the server's log in it, are deleted before the refusal is read.
  @Test func anAdbServerThatDoesNotStartIsRefusedWithItsLog() async throws {
    let refusal = await #expect(throws: HarnessError.self) {
      try await withStandIn(
        startServer: #"echo "the server's own words" >"$TMPDIR/adb.$(id -u).log"; exit 124"#
      ) { _ in }
    }
    let said = refusal?.description ?? ""
    #expect(
      said.contains(
        "exited(124) is timeout's, after 600 s, which only a hang meets: read the adb server's log and what holds port "
      ),
      "\(said)")
    #expect(said.contains("holds:\nthe server's own words"), "\(said)")
  }

  @Test func anAdbServerLeftAliveIsRefusedWithWhatItsEndAnswered() async throws {
    let refusal = await #expect(throws: HarnessError.self) {
      try await withStandIn(killServer: "echo rejected; exit 1", pollsForEnds: 20) { _ in }
    }
    let said = refusal?.description ?? ""
    let left = said.split(separator: "\n").filter { $0.hasSuffix(" sleep 3600 ") }
      .compactMap { $0.split(separator: " ").first.flatMap { Int32($0) } }
    #expect(left.count == 1, "\(said)")
    #expect(said.contains(" kill-server: exited(1) and \"rejected"), "\(said)")
  }

  /// 124 is timeout's, of an adb that ran past its time: the server may answer the next.
  @Test(.enabled(if: isAdbThere, "ANDROID_HOME names no Android SDK with adb"))
  func anAdbServerThatIsSlowToAnswerEndsNoBoot() async throws {
    try await withAdb(
      standIns: "*devices) exit 124 ;; *getprop*) echo 1 ;;", first: "version"
    ) { emulator, _ in
      #expect(emulator.serial == "emulator-5554")
    }
  }

  /// Android is asked through the adb server, so one that did not answer up to the limit is why it is not known to have
  /// booted.
  @Test(.enabled(if: isAdbThere, "ANDROID_HOME names no Android SDK with adb"))
  func anAdbServerThatDoesNotAnswerUpToTheBootsLimitIsNamedWithItsLog() async throws {
    let refusal = await #expect(throws: HarnessError.self) {
      try await withAdb(
        standIns: "*devices) exit 124 ;; *getprop*) echo 0 ;;", first: "version",
        bootLimit: .seconds(1)
      ) { _, _ in }
    }
    let said = refusal?.description ?? ""
    for words in [
      "Android did not boot in the emulator within 1.0 seconds",
      "At the last look at the adb server, the run's adb server did not answer: ",
      "found exited(124)", "adb.\(getuid()).log holds:\n--- adb starting",
    ] {
      #expect(said.contains(words), "\(said)")
    }
  }

  /// adb goes to the server ADB_SERVER_SOCKET names before the one of the address and the port the run gives.
  @Test(.enabled(if: isAdbThere, "ANDROID_HOME names no Android SDK with adb"))
  func theEmulatorsAdbCallsGoToTheRunsServerWhateverServerTheAccountNames() async throws {
    try await withAdb(
      standIns: "*getprop*) echo 1 ;;", first: "version",
      // nothing listens there
      environment: ["ADB_SERVER_SOCKET=tcp:127.0.0.1:1"]
    ) { _, calls in
      var ends: [Substring] = []
      let hasCalled = try await becomesTrue {
        ends = try String(contentsOf: calls, encoding: .utf8).split(separator: "\n")
        return !ends.isEmpty
      }
      #expect(hasCalled, "the emulator's adb calls ended")
      #expect(ends.first == "0", "the exit status of each of the emulator's adb devices: \(ends)")
    }
  }

  /// adb writes its key into the folder that one of these names, before it looks at HOME.
  @Test(.enabled(if: isAdbThere, "ANDROID_HOME names no Android SDK with adb"))
  func theRunsAdbIsToldOfNoFolderTheAccountHasMovedItsFilesTo() async throws {
    try await withAdb(
      standIns: #"""
        *getprop*) echo 1 ;;
          *version) env >"$CALLS.env" ;;
        """#, first: "version",
      environment: ["ANDROID_USER_HOME", "ANDROID_SDK_HOME", "ANDROID_PREFS_ROOT"].map {
        "\($0)=/moved/\($0)"
      }
    ) { _, calls in
      let told = try String(contentsOfFile: calls.path + ".env", encoding: .utf8)
      #expect(told.contains("ANDROID_ADB_SERVER_PORT="), "\(told)")
      let moved = told.split(separator: "\n").filter { $0.contains("/moved/") }
      #expect(moved.isEmpty, "\(moved)")
    }
  }

  /// The refusal holds the emulator's end, the error the test threw and the file the adb server holds outside the run's
  /// folder: none of them hides another.
  @Test func anEmulatorThatEndsWhileTheTestRunsIsNamedBeforeTheTestsOwnError() async throws {
    let refusal = await #expect(throws: HarnessError.self) {
      try await withStandIn { ending in
        try Data().write(to: ending)
        throw HarnessError(description: "adb: device 'emulator-5554' not found")
      }
    }
    let said = refusal?.description ?? ""
    for words in [
      "the emulator ended while the test ran: found signaled(9)", "memory limit", "the last words",
      "What the test then failed with: adb: device 'emulator-5554' not found",
      "/outside.adb held by ",
    ] {
      #expect(said.contains(words), "\(said)")
    }
    let end = try #require(said.firstRange(of: "the emulator ended while the test ran"))
    let own = try #require(said.firstRange(of: "What the test then failed with"))
    #expect(end.lowerBound < own.lowerBound, "\(said)")
  }

  /// Only a server known to have ended says why the test failed: where it is slow, the emulator's end, which is known
  /// some seconds after adb misses the device, is waited for as well.
  @Test func anEmulatorsEndIsWaitedForWhereTheAdbServerIsOnlySlowToAnswer() async throws {
    let refusal = await #expect(throws: HarnessError.self) {
      try await withStandIn(devicesEnd: 124) { ending in
        try Data().write(to: ending)
        throw HarnessError(description: "adb: device 'emulator-5554' not found")
      }
    }
    let said = refusal?.description ?? ""
    for words in [
      "while the test ran, the run's adb server did not answer: ",
      "the emulator ended while the test ran: found signaled(9)",
      "What the test then failed with: adb: device 'emulator-5554' not found",
    ] {
      #expect(said.contains(words), "\(said)")
    }
  }

  @Test func aFileTheRunWritesOutsideItsFolderIsRefusedWithTheProcessThatHoldsIt() async throws {
    let refusal = await #expect(throws: HarnessError.self) { try await withStandIn { _ in } }
    let said = refusal?.description ?? ""
    let held = said.split(separator: "\n").filter { $0.contains(" held by ") }
    #expect(!held.contains { $0.contains("/inside held by ") }, "a file in the folder: \(said)")
    for (file, command) in [
      ("/outside.adb", " sleep 3600 "), ("/outside.emulator", "/emulator.sh "),
    ] {
      #expect(held.contains { $0.contains("\(file) held by ") && $0.contains(command) }, "\(said)")
    }
  }

  /// The environment e2e/android/emulator.sh runs with, whose SDK is a stand-in made in `folder` with the programs
  /// `avdmanager` and `emulator`.
  private func makeStandInSDK(
    in folder: URL, avdmanager: String, emulator: String
  ) throws -> [String] {
    let sdk = folder.appending(path: "sdk")
    for (path, text) in [
      ("cmdline-tools/latest/bin/avdmanager", avdmanager), ("emulator/emulator", emulator),
    ] {
      try writeProgram(text, to: sdk.appending(path: path))
    }
    for abi in ["x86_64", "arm64-v8a"] {
      try FileManager.default.createDirectory(
        at: sdk.appending(path: "system-images/android-34/google_apis/\(abi)"),
        withIntermediateDirectories: true)
    }
    return ["PATH=/usr/bin:/bin", "HOME=\(folder.path)", "ANDROID_HOME=\(sdk.path)"]
  }

  private let emulatorScript = URL(filePath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "e2e/android/emulator.sh").path

  private let mayWriteKVM = FileManager.default.isWritableFile(atPath: "/dev/kvm")

  /// Ended while avdmanager runs, before the script has become the emulator, the script ends avdmanager too.
  @Test(
    .enabled(
      if: mayWriteKVM,
      "this account may not write /dev/kvm, without which e2e/android/emulator.sh stops first"))
  func theEmulatorsScriptEndsTheToolItRunsWhenItIsEnded() async throws {
    try await withFolder { folder in
      let environment = try makeStandInSDK(
        in: folder, avdmanager: "#!/bin/sh\nexec sleep 3600\n", emulator: "#!/bin/sh\n")
      let errorOutput = folder.appending(path: "script.err")
      let child = try Child(
        emulatorScript, [folder.path], environment: environment,
        output: folder.appending(path: "script.out").path, errorOutput: errorOutput.path)
      var found: [String] = []
      try await stopping(child) {
        let isRunning = try await becomesTrue {
          found = try processes(startedIn: folder)
          return found.contains { $0.hasSuffix(" sleep 3600 ") }
        }
        let written = try String(contentsOf: errorOutput, encoding: .utf8)
        #expect(isRunning, "the folder's processes: \(found); the script wrote: \(written)")
      }
      #expect(await child.end == .exited(128 + SIGTERM))
      found = try processes(startedIn: folder)
      #expect(found.isEmpty, "alive once the script has ended: \(found)")
      for pid in found.compactMap({ $0.split(separator: " ").first.flatMap { Int32($0) } }) {
        kill(pid, SIGKILL)
      }
    }
  }

  /// Wherever the account has moved its caches and settings to, the emulator is told of no place outside the folder.
  @Test(
    .enabled(
      if: mayWriteKVM,
      "this account may not write /dev/kvm, without which e2e/android/emulator.sh stops first"))
  func theEmulatorsScriptNamesItNoFolderTheAccountHasMovedItsFilesTo() async throws {
    try await withFolder { folder in
      let moved = [
        "ANDROID_SDK_HOME", "ANDROID_PREFS_ROOT", "ANDROID_USER_HOME", "ANDROID_EMULATOR_HOME",
        "ANDROID_AVD_HOME", "ANDROID_TMP", "TMPDIR", "XDG_RUNTIME_DIR", "XDG_CACHE_HOME",
        "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "MESA_SHADER_CACHE_DIR",
        "MESA_GLSL_CACHE_DIR", "MESA_LOG_FILE",
      ].map { "\($0)=/moved/\($0)" }
      let environment = try makeStandInSDK(
        in: folder, avdmanager: "#!/bin/sh\n", emulator: "#!/bin/sh\necho the emulator has:\nenv\n")
      let ran = try run(
        emulatorScript, [folder.path], environment: environment + moved, in: folder)
      #expect(ran.end == .exited(0), "\(ran.text)")
      #expect(ran.text.contains("the emulator has:"))
      let left = ran.text.split(separator: "\n").filter { $0.contains("/moved/") }
      #expect(
        left.isEmpty,
        """
        e2e/android/emulator.sh gave the emulator \(left); wanted each unset, or a place in \(folder.path); fix: unset or \
        export each in the script before it runs avdmanager
        """)
    }
  }

  /// Writes the program `text` to `file`, its folder made with it. A child writes it: a file this process has open for
  /// writing is open in each child another test starts at that moment too, until that child's exec, and the kernel runs
  /// no program that is open for writing ("Text file busy").
  private func writeProgram(_ text: String, to file: URL) throws {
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
#endif
