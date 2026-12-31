import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

private let package = "app.vigil.e2e"

/// The lines of `dump`, what `dumpsys activity processes` wrote of the e2e app's package, that each name a process of it
/// the activity manager holds; nil where the dump is not whole, as one that ran past dumpsys's own time, and so says
/// nothing of a process it does not name.
private func processesHeld(in dump: String) -> [Substring]? {
  guard dump.contains("ACTIVITY MANAGER RUNNING PROCESSES"), !dump.contains("DUMP TIMEOUT") else {
    return nil
  }
  return dump.split(separator: "\n").filter {
    $0.contains("ProcessRecord{") && $0.contains(":\(package)/")
  }
}

@Test func ofADumpThatIsNotWholeNoProcessIsKnownToBeHeldOrNot() {
  let heading = "ACTIVITY MANAGER RUNNING PROCESSES (dumpsys activity processes)\n"
  let app = "  *APP* UID 10190 ProcessRecord{3f1a2b 4711:\(package)/u0a190}"
  #expect(processesHeld(in: heading) == [])
  #expect(processesHeld(in: heading + app) == [Substring(app)])
  #expect(processesHeld(in: heading + "  *APP* UID 1000 ProcessRecord{1 9:system/1000}") == [])
  for dump in [
    "", "Can't find service: activity\n",
    heading + "*** SERVICE 'activity' DUMP TIMEOUT (10000ms) EXPIRED ***\n",
  ] {
    #expect(processesHeld(in: dump) == nil, "\(dump)")
  }
}

#if os(Linux)
  /// The Android SDK: the test runs where the environment names it, as `one-gate test` and the Kotlin gate need.
  private let androidHome = ProcessInfo.processInfo.environment["ANDROID_HOME"]

  /// Asks Android again and again, half a second apart, until `isThere` answers true, and answers whether it did within
  /// `hangLimit` by the clock: one asking may take ten seconds, a dump that runs past dumpsys's own time.
  private func androidComesTo(_ isThere: () throws -> Bool) async throws -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + hangLimit
    while clock.now < deadline {
      if try isThere() { return true }
      try await pause(for: .milliseconds(500))
    }
    return false
  }

  /// Waits until Android's exit records of the e2e app name `crashes` crashes and its activity manager holds no process
  /// of the app. The next launch sends what Android recorded, and its `am start -S` stops the app first. A stop writes
  /// itself as the reason into the record of each process the activity manager still holds, a crash's too, and it holds
  /// one from before the process is named, which `pidof` does not find yet, until some time after its end, when `pidof`
  /// finds it no more.
  private func waitForTheCrash(adb: [String], _ crashes: Int) async throws {
    var records = ""
    var dump = ""
    let isThere = try await androidComesTo {
      records = try command(
        adb + ["shell", "dumpsys", "activity", "exit-info", package])
      dump = try command(adb + ["shell", "dumpsys", "activity", "processes", package])
      return records.components(separatedBy: "(APP CRASH(").count - 1 == crashes
        && processesHeld(in: dump) == []
    }
    if isThere { return }
    throw HarnessError(
      description: """
        \(hangLimit) after the launch: found, of \(package), \
        the exit records and the activity manager's dump of its processes below; wanted \(crashes) crashes, APP CRASH, in the first, and in the second its heading, ACTIVITY MANAGER RUNNING \
        PROCESSES, no DUMP TIMEOUT and no ProcessRecord of the app; fix: a crash that is missing was recorded with another \
        reason, or its process still runs; a dump that is not whole is of an Android too slow to write it: look at the \
        machine's load
        The exit records:
        \(records)
        The dump:
        \(dump)
        """)
  }

  /// Has Android make the app's activity anew in its running process, as a configuration change does, by turning the
  /// night mode on, and waits until the app's onCreate has returned once more in that process. A freshly booted Android
  /// changes its configuration by itself for some seconds, so without this an app that cannot be made anew would fail
  /// only in the runs that meet one.
  private func recreateTheActivity(adb: [String]) async throws {
    // the pid of the process that wrote each: the app's own writes it once onCreate has returned, and Android's
    // wm_relaunch_activity comes before the app is asked to
    func creations() throws -> [Substring] {
      try command(
        adb + ["logcat", "-d", "-v", "threadtime", "-b", "events", "-s", "wm_on_create_called"]
      ).split(separator: "\n").filter { $0.contains("\(package).MainActivity") }
        .map { $0.split(separator: " ")[2] }
    }
    let before = try creations()
    // `am start -W` returned once the launch's activity was drawn, so its line is there
    let process = try #require(
      before.last,
      """
      found no line wm_on_create_called of \(package).MainActivity in Android's events after its first launch; wanted \
      one, which its process writes once onCreate has returned; fix: have onCreate return
      """)
    let made = before.count { $0 == process }
    try command(adb + ["shell", "cmd", "uimode", "night", "yes"])
    let isThere = try await androidComesTo {
      try creations().count(where: { $0 == process }) > made
    }
    if isThere { return }
    let relaunches = try command(adb + ["logcat", "-d", "-b", "events"]).split(separator: "\n")
      .filter { $0.contains(package) && $0.contains("wm_relaunch") }
    throw HarnessError(
      description: """
        \(hangLimit) after the night mode was turned on, onCreate of \(package).MainActivity \
        has not returned once more in the process \(process): found \(made) lines wm_on_create_called of it in Android's events, as before; wanted one \
        more; fix: where Android asked the app to, by a line wm_relaunch below, have onCreate return when it runs again \
        in one process: the crash log below holds what it threw. Where there is no such line the fix is not known: look \
        at whether `cmd uimode night yes` changed the mode.
        Android's lines wm_relaunch of the app:
        \(relaunches.joined(separator: "\n"))
        Android's crash log:
        \(try command(adb + ["logcat", "-d", "-b", "crash"]))
        """)
  }

  /// What the app's launches ended with and how often, as the server counted it.
  private func ended(_ server: Server) throws -> [String] {
    try stored(
      server,
      """
      SELECT name, outcome, word, sum(runs) FROM run_hours JOIN run_ends ON run_ends.id = end_id
      JOIN run_names ON run_names.id = name_id GROUP BY end_id ORDER BY name
      """)
  }

  /// What tells a run's launches apart, for a count that is not the expected one: the journal's line of each batch
  /// stored (a `"session":true` is a launch's start) and each report read, ActivityManager's lines of the app's process
  /// starts and deaths, where a start `for top-activity` is Android's own relaunch and `for
  /// next-top-activity` the test's, and Android's exit record of each process, with its reason as it is now.
  private func launchesSeen(_ server: Server, adb: [String]) throws -> String {
    let stored = try server.journal().filter {
      $0.contains("\"ingest: ") || $0.contains("\"worker: ")
    }
    let processes = try command(adb + ["logcat", "-d", "-s", "ActivityManager:I"])
      .split(separator: "\n").map(String.init).filter { line in
        line.contains(package)
          && ["Start proc", "has died", "Killing", "Force stopping"].contains { line.contains($0) }
      }
    let records = try command(
      adb + ["shell", "dumpsys", "activity", "exit-info", package]
    ).split(separator: "\n").map(String.init).filter {
      $0.contains("pid=") || $0.contains("reason=")
    }
    return (stored + processes + records).joined(separator: "\n")
  }

  /// A release build of the e2e app, as an app ships one (the SDK, R8, an NDK library), run on the emulator: its
  /// release step uploads the mapping and the library and registers the release; it is launched, crashes in Java and in
  /// native code, and is launched again. Every operation that ended is counted once, and each launch and each crash; the
  /// two crashes and the logged error are a group each, with the frames that the mapping retraced and the library's DWARF
  /// named, and with the last lines of the launch that they were of; and the lines on the device come as the app sends
  /// them.
  @Test(.enabled(if: androidHome != nil, "ANDROID_HOME names no Android SDK"))
  func anAndroidAppsRunsAndCrashesAreStoredWithTheirFramesAndLines() async throws {
    guard let androidHome else { return }
    // the pair of ports an emulator takes first is held, so this run's has to find another
    let taken = holdPorts([5554, 5555])
    defer { for descriptor in taken { close(descriptor) } }
    if taken.count != 2 {
      FileHandle.standardError.write(
        Data(
          """
          anAndroidAppsRunsAndCrashesAreStoredWithTheirFramesAndLines: this test could not hold both 5554 and 5555, as another \
          process holds one or a connection of one ended less than a minute ago (`ss -tanp`), so it does not check that its \
          emulator takes another pair: where it does, that is because of that process

          """.utf8))
    }
    try await withEmulator(
      checkout.appending(path: "e2e/android/emulator.sh"), sdk: androidHome,
      environment: ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
    ) { emulator in
      // where another process held the pair, it may have ended since, and this run's emulator taken it
      if taken.count == 2 {
        #expect(emulator.serial != "emulator-5554", "this test holds 5554 and 5555")
      }
      let adb = emulator.adb
      // `-s` before devices changes nothing: every device of the server is listed, a phone on USB too
      let emulators = try command(adb + ["devices"]).split(separator: "\n")
        .filter { $0.hasPrefix("emulator-") }
      #expect(
        emulators == ["\(emulator.serial)\tdevice"],
        "the run's adb server lists its own emulator alone")
      let app = checkout.appending(path: "e2e/android")
      let abi = try command(adb + ["shell", "getprop", "ro.product.cpu.abi"])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      try command(["./gradlew", "-q", "-Pabi=\(abi)", "assembleRelease"], in: app)
      let apk = app.appending(path: "app/build/outputs/apk/release/app-release.apk")
      try await withFolder { folder in
        try await withServer(in: folder) { server in
          let key = try await createProject(server, "android")
          let ci = try await createToken(server, "release-step", scope: "ci")
          let agent = try await createToken(server, "daily-agent")
          try command(
            [
              "e2e/android/release.sh", apk.path,
              "e2e/android/app/build/outputs/mapping/release/mapping.txt",
              "e2e/android/app/build/intermediates/merged_native_libs/release", "android",
            ],
            environment: ["VIGIL_URL": server.url.absoluteString, "VIGIL_TOKEN": ci])

          try command(adb + ["install", apk.path])
          guard let serverPort = server.url.port else {
            throw HarnessError(description: "the harness server's URL \(server.url) names no port")
          }
          let port = "tcp:\(serverPort)"
          try command(adb + ["reverse", port, port])
          func launch(_ extra: [String] = []) throws {
            // a second of its own on the server's clock, which stands still: past `linesOfAKindPerSecond` (HTTP) in one, a
            // batch has no line of its own
            try server.clock.advance(seconds: 1)
            try command(
              adb + [
                "shell", "am", "start", "-W", "-S", "-n",
                "\(package)/.MainActivity",
                "--es", "vigil", "http://127.0.0.1:\(serverPort)", "--es", "key", key,
              ] + extra)
          }
          // ended by the next launch long before its first tick: what it recorded is on the disk, and a later one sends it
          try launch()
          try await recreateTheActivity(adb: adb)
          for (crashes, crash) in zip(1..., ["jvm", "native"]) {
            try launch(["--es", "crash", crash])
            try await waitForTheCrash(adb: adb, crashes)
          }
          // this one reads the two deaths from Android and sends them at once, and what it recorded itself with its tick
          try launch(["--es", "lines", "yes"])
          let runs = ["e2e.open|ok||2", "e2e.save|failed|offline|2"]
          let areThere = try await becomesTrue {
            try ended(server) == runs
              && stored(server, "SELECT count(*) FROM reports WHERE kind = 'lines'") == ["1"]
          }
          let launched = try areThere ? "" : launchesSeen(server, adb: adb)
          let ends = try ended(server)
          #expect(areThere, "\(ends)\n\(launched)")
          try await waitForTheWorker(server)

          // four launches, two of which crashed; the ones that the test ended are no crash
          let counted = try stored(server, "SELECT sum(launches), sum(crashed) FROM launch_hours")
          let seen = counted == ["4|2"] ? "" : try launchesSeen(server, adb: adb)
          #expect(counted == ["4|2"], "\(seen)")
          let groups = try stored(
            server,
            """
            SELECT outcome, sum(events) FROM group_hours JOIN groups ON groups.id = group_id
            WHERE outcome IN ('crash', 'loggedError') GROUP BY group_id ORDER BY 1, 2
            """)
          #expect(groups == ["crash|1", "crash|1", "loggedError|2"])

          /// The frames of a report whose lines before it hold `line`, and those lines.
          func read(_ kind: String, _ line: String) async throws -> (frames: String, before: String)
          {
            let rows = try stored(
              server,
              """
              SELECT reports.id, replace(before, char(10), ' ') FROM reports JOIN groups ON groups.id = group_id
              WHERE outcome = '\(kind)' AND before ->> '$[#-1].message' LIKE '\(line)%' ORDER BY reports.id
              """)
            let all = try stored(server, "SELECT kind, before FROM reports")
            let row = try #require(rows.first, "\(all)")
            let parts = row.split(separator: "|", maxSplits: 1)
            let id = try #require(Int64(parts[0]))
            let report = try await answeredReport(server, token: agent, id)
            return (report.frames.joined(separator: "\n"), String(parts[1]))
          }
          // CartLoader.load, which R8 renamed and inlined, retraced by the uploaded mapping; its crash's own line is the last
          // that its launch wrote
          let java = try await read("crash", "vigil.crash thread=main")
          #expect(
            java.frames.contains("app.vigil.e2e.CartLoader.load (CartLoader.java:8)"),
            "\(java.frames)")
          #expect(java.before.contains("e2e launched crash=jvm"), "\(java.before)")
          // the native frame named by the library's DWARF
          let native = try await read("crash", "e2e launched crash=native")
          #expect(native.frames.contains("write_through_null"), "\(native.frames)")
          #expect(native.frames.contains("crasher.c:"), "\(native.frames)")
          // the logged error's site, which R8 renamed, retraced by the same mapping: past the SDK's own frames and past those the
          // reading of the stack made, so the app's frame is the first
          let logged = try await read("loggedError", "e2e launched crash=null")
          #expect(
            logged.frames.hasPrefix("app.vigil.e2e.CartSaver.save (CartSaver.java:10)"),
            "\(logged.frames)")
        }
      }
    }
  }
#endif
