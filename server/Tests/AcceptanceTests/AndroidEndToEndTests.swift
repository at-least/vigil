#if os(Linux)
  import VigilHarness
  import VigilWire
  import Foundation
  import Testing

  /// The Android SDK: the test runs where the environment names it, as `onegate test` and the Kotlin gate need.
  private let androidHome = ProcessInfo.processInfo.environment["ANDROID_HOME"]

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

  /// Waits until Android's exit records of the e2e app name `crashes` crashes and its activity manager holds no process
  /// of the app, for 60 askings half a second apart: 30 s and what the askings take, of which a dump that runs past
  /// dumpsys's own time takes 10 s. The next launch sends what Android recorded, and its `am start -S` stops the app
  /// first. A stop writes itself as the reason into the record of each process the activity manager still holds, a
  /// crash's too, and it holds one from before the process is named, which `pidof` does not find yet, until some time
  /// after its end, when `pidof` finds it no more.
  private func waitForTheCrash(adb: [String], _ crashes: Int) async throws {
    var records = ""
    var dump = ""
    for _ in 0..<60 {
      records = try command(
        adb + ["shell", "dumpsys", "activity", "exit-info", package])
      dump = try command(adb + ["shell", "dumpsys", "activity", "processes", package])
      if records.components(separatedBy: "(APP CRASH(").count - 1 == crashes,
        processesHeld(in: dump) == []
      {
        return
      }
      try await Task.sleep(for: .milliseconds(500))
    }
    throw HarnessError(
      description: """
        after the launch, at the last of 60 askings half a second apart (30 s and what the askings took, 10 s for each \
        dump that ran past dumpsys's own time): found, of \(package), the exit records and the activity manager's dump of \
        its processes below; wanted \(crashes) crashes, APP CRASH, in the first, and in the second its heading, ACTIVITY MANAGER RUNNING \
        PROCESSES, no DUMP TIMEOUT and no ProcessRecord of the app; fix: a crash that is missing was recorded with another \
        reason, or its process still runs; a dump that is not whole is of an Android too slow to write it: look at the \
        machine's load
        The exit records:
        \(records)
        The dump:
        \(dump)
        """)
  }

  /// Waits until the app's SDK says in logcat that it kept the settings it asked for, at most 30 s: the server's
  /// `settings: answered` comes before the app has them, and the next launch's `am start -S` would end it without.
  private func waitForTheKeptSettings(adb: [String]) async throws {
    var said = ""
    for _ in 0..<60 {
      said = try command(adb + ["logcat", "-d", "-s", "System.err:W"])
      if said.contains("vigil kept the settings it asked for") { return }
      try await Task.sleep(for: .milliseconds(500))
    }
    throw HarnessError(
      description:
        "30 s after the first launch \(package) has not said it kept its settings; its System.err:\n\(said)"
    )
  }

  /// Has Android make the app's activity anew in its running process, as a configuration change does, by turning the
  /// night mode on, and waits until the app's onCreate has returned once more in that process, at most 30 s. A freshly
  /// booted Android changes its configuration by itself for some seconds, so without this an app that cannot be made
  /// anew would fail only in the runs that meet one.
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
    for _ in 0..<60 {
      if try creations().count(where: { $0 == process }) > made { return }
      try await Task.sleep(for: .milliseconds(500))
    }
    let relaunches = try command(adb + ["logcat", "-d", "-b", "events"]).split(separator: "\n")
      .filter { $0.contains(package) && $0.contains("wm_relaunch") }
    throw HarnessError(
      description: """
        30 s after the night mode was turned on, onCreate of \(package).MainActivity has not returned once more in the \
        process \(process): found \(made) lines wm_on_create_called of it in Android's events, as before; wanted one \
        more; fix: where Android asked the app to, by a line wm_relaunch below, have onCreate return when it runs again \
        in one process: the crash log below holds what it threw. Where there is no such line the fix is not known: look \
        at whether `cmd uimode night yes` changed the mode.
        Android's lines wm_relaunch of the app:
        \(relaunches.joined(separator: "\n"))
        Android's crash log:
        \(try command(adb + ["logcat", "-d", "-b", "crash"]))
        """)
  }

  /// Waits until the project has `count` groups, every report read, for 180 rounds of a second: the SDK sends on its 30 s
  /// tick.
  private func waitForGroups(_ server: Server, token: String, _ count: Int) async throws {
    for _ in 0..<180 {
      let run = try await server.run(
        ["groups", "--project", "android"], environment: ["VIGIL_TOKEN=\(token)"])
      if run.end == .exited(0), try answer(run.stdout).rows.count >= count {
        try await waitForTheWorker(server)
        return
      }
      try await Task.sleep(for: .seconds(1))
    }
    throw HarnessError(
      description: "the project has fewer than \(count) groups: \(try server.journal())")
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

  /// Listens on each of `ports` of 127.0.0.1 that nothing listens on yet, and answers the sockets: all of them are then
  /// held, by this process or by another.
  private func holdPorts(_ ports: [UInt16]) -> [Int32] {
    ports.compactMap { port in
      let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
      // a port no process holds any more, whose last connection the kernel still keeps, can be listened on
      var isReused: Int32 = 1
      unsafe setsockopt(
        listener, SOL_SOCKET, SO_REUSEADDR, &isReused, socklen_t(MemoryLayout<Int32>.size))
      var address = sockaddr_in()
      address.sin_family = sa_family_t(AF_INET)
      address.sin_addr.s_addr = unsafe inet_addr("127.0.0.1")
      address.sin_port = port.bigEndian
      let isListening = withUnsafePointer(to: &address) { pointer in
        unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
          unsafe bind(listener, target, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            && listen(listener, 1) == 0
        }
      }
      if isListening { return listener }
      close(listener)
      return nil
    }
  }

  /// A release build of the e2e app, as an app ships one (the SDK, R8, an NDK library), run on the emulator: its
  /// release step uploads the mapping and the library and registers the release; it crashes in Java and in native code
  /// and is launched again, which logs an error and sends Android's records of the two deaths. With a baseline deploy
  /// before it and two other installs, its release deploys, and the look an hour later opens a new_error of each crash
  /// and of the logged error, whose briefs name the frames the mapping retraced and the library's DWARF named; the
  /// project has no setup gap.
  @Test(.enabled(if: androidHome != nil, "ANDROID_HOME names no Android SDK"))
  func anAndroidAppsCrashesAreBriefedWithTheirFrames() async throws {
    guard let androidHome else { return }
    // the pair of ports an emulator takes first is held, so this run's has to find another. What listens on 5555 is also
    // what an adb server that looks for emulators lists as one, emulator-5554
    let taken = holdPorts([5554, 5555])
    defer { for descriptor in taken { close(descriptor) } }
    if taken.count != 2 {
      FileHandle.standardError.write(
        Data(
          """
          anAndroidAppsCrashesAreBriefedWithTheirFrames: this test could not listen on both 5554 and 5555, as another \
          process holds one (`ss -ltnp`), so it does not check that its emulator takes another pair: where it does, that is \
          because of that process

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
        let agent = try await withServer(in: folder) { server in
          let key = try await createProject(server, "android")
          let ci = try await createToken(server, "release-step", scope: "ci")
          let agent = try await createToken(server, "daily-agent")
          // the baseline: 0.9, registered with the commits before this one, deployed by four installs
          let earlier = try command(["git", "rev-list", "--max-count=1000", "HEAD~1"])
          let registered = try await server.send(
            .post, "/api/v1/releases?project=android&service=android&version=0.9&build=0.9",
            headers: [(name: "Authorization", value: "Bearer \(ci)")], body: Data(earlier.utf8))
          #expect(registered.status == 200)
          try await launches(server, key: key, version: "0.9", count: 4)
          try command(
            [
              "e2e/android/release.sh", apk.path,
              "e2e/android/app/build/outputs/mapping/release/mapping.txt",
              "e2e/android/app/build/intermediates/merged_native_libs/release", "android",
            ],
            environment: ["VIGIL_URL": server.url.absoluteString, "VIGIL_TOKEN": ci])
          // two installs of 1.0 (1) besides the emulator's, which deploys it
          for _ in 0..<2 {
            let start = try makeBatch(start: true, version: "1.0", build: "1")
            #expect(try await sendRecords(server, key: key, start).status == 200)
          }

          try command(adb + ["install", apk.path])
          guard let serverPort = server.url.port else {
            throw HarnessError(description: "the harness server's URL \(server.url) names no port")
          }
          let port = "tcp:\(serverPort)"
          try command(adb + ["reverse", port, port])
          func launch(_ extra: [String] = []) throws {
            try command(
              adb + [
                "shell", "am", "start", "-W", "-S", "-n",
                "\(package)/.MainActivity",
                "--es", "vigil", "http://127.0.0.1:\(serverPort)", "--es", "key", key,
              ] + extra)
          }
          // the install's first launch has no settings: it asks for them, counts no session, and its logged error
          // goes alone; the launches after it are sampled at the rate 1 vigil answers
          try launch()
          try await waitForTheKeptSettings(adb: adb)
          try await recreateTheActivity(adb: adb)
          for (crashes, crash) in zip(1..., ["jvm", "native"]) {
            try launch(["--es", "crash", crash])
            try await waitForTheCrash(adb: adb, crashes)
          }
          // this launch logs an error inside an operation, and reads the two deaths from Android and sends them at
          // once; its tick sends the logged error, and its lines with the operation, as the launch is sampled (the
          // first launch's operation, ok and outside the sample, is sent by none)
          // an operation stored before this launch is none of its own: the first launch's, never ended, would be
          let before = try server.journal().count
          try launch()
          do {
            try await waitForGroups(server, token: agent, 3)
            // the tick comes 30 s after the launch, past waitForJournal's 20 s
            func stored() throws -> Bool {
              try server.journal().dropFirst(before).contains { $0.contains(#""operations":1"#) }
            }
            for _ in 0..<60 where try !stored() {
              try await Task.sleep(for: .seconds(1))
            }
            #expect(try stored(), "the last launch's operation was stored")
          } catch let error as HarnessError {
            throw HarnessError(
              description:
                "\(error.description)\n\(try launchesSeen(server, adb: adb))")
          }
          // the three launches after the first, sampled, sent their starts: with the baseline's four sessions and
          // 1.0's two, nine; each crash went under the launch it ended, sampled, so two of them crashed
          let counted = try await sessions(server, token: agent, "android")
          let seen = counted == (9, 2) ? "" : try launchesSeen(server, adb: adb)
          #expect(counted == (9, 2), "\(seen)")
          return agent
        }
        // an hour after the deploy: its look opens a new_error of each crash
        try await withServer(in: folder, clockOffsetSeconds: hourSeconds + 60) { server in
          try await waitForTheStartPasses(server)
          let rows = try await work(server, token: agent)
          let gaps = rows.filter { $0.kind == "setup" }
          let findings = rows.filter { $0.kind == "finding" }
          let rules = findings.map { $0.rule ?? "" }
          #expect(gaps.isEmpty, "a setup gap is left: \(rows)")
          var briefs = ""
          for finding in findings {
            briefs += try await brief(server, token: agent, finding.id)
          }
          // the briefs name what a finding beside the three is of, which its row does not
          #expect(rules == ["newError", "newError", "newError"], "\(rows)\n\(briefs)")
          // CartLoader.load, which R8 renamed and inlined, retraced by the uploaded mapping
          #expect(
            briefs.contains("app.vigil.e2e.CartLoader.load (CartLoader.java:8)"), "\(briefs)")
          // the native frame named by the library's DWARF
          #expect(briefs.contains("write_through_null"), "\(briefs)")
          #expect(briefs.contains("crasher.c:"), "\(briefs)")
          // the logged error's site, which R8 renamed, retraced by the same mapping: past the SDK's own frames
          #expect(
            briefs.contains(
              "app.vigil.e2e.CartSaver.save: e2e cart.save_fail reason=offline"), "\(briefs)")
          #expect(
            briefs.contains("app.vigil.e2e.CartSaver.save (CartSaver.java:10)"), "\(briefs)")
        }
      }
    }
  }
#endif
