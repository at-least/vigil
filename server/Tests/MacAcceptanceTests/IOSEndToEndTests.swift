import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

/// The id of the booted simulator the app runs in, which the gate makes for the run and deletes after it.
private func simulator() throws -> String {
  guard let udid = ProcessInfo.processInfo.environment["VIGIL_SIMULATOR"], !udid.isEmpty
  else {
    throw HarnessError(
      description: """
        VIGIL_SIMULATOR names no simulator to run the app in. `one-gate test` on macOS gives one; to run this \
        test alone on the app that this built last, from the repository's root:
        one-gate simulator "iPhone 17 Pro" newest -- env VIGIL_SIMULATOR={udid} swift test --package-path server \
        --build-system native --filter theIOSAppsReleaseStepAndLaunchReachTheServer
        """)
  }
  return udid
}

/// Runs `body`, and says on standard output how long it took once it ends, in order or by an error: of a slow run it is
/// known then what it waited for.
private func stage(_ name: String, _ body: () async throws -> Void) async throws {
  let began = ContinuousClock.now
  defer {
    let took = (ContinuousClock.now - began).formatted(
      .units(allowed: [.seconds], fractionalPart: .show(length: 1)))
    // written at once, where print would keep it until the process ends
    FileHandle.standardOutput.write(
      Data("the iOS app's end-to-end test: \(name) took \(took)\n".utf8))
  }
  try await body()
}

/// What builds the app: the gate's checks `ios-project`, `ios-app-begun`, `ios-app` and `ios-app-built`, each as a line of
/// the shell, which ends at the first that fails and builds it too where a pass of the gate stands on record. RunGateChecks holds them to one-gate.json.
private let buildingTheApp = """
  (set -e
  cd e2e/ios
  xcodegen --spec project.yml
  mkdir -p build && rm -f build/built && touch build/begun
  xcodebuild -project VigilE2E.xcodeproj -scheme VigilE2E -configuration Release -destination 'generic/platform=iOS Simulator' -derivedDataPath build build
  mv build/begun build/built
  )
  """

/// The iOS app as a person ships it: built with the SDK from the repository's root package, which one-gate.json's checks
/// `ios-app-begun`, `ios-app` and `ios-app-built` do before a simulator is made, as other repositories wait for the Mac's one turn for one; then its release
/// step run (its dSYM's DWARF uploaded, its release registered with the commits), and launched in a simulator twice: the
/// first is ended before its first tick, and the second sends what it left. Every operation that ended is counted once, and each
/// launch, as production's; the logged error is a group of its site with the lines before it; and the lines on the device
/// come as the app sends them.
@Test func theIOSAppsReleaseStepAndLaunchReachTheServer() async throws {
  let device = try simulator()
  let app = checkout.appending(path: "e2e/ios")
  try requireBuilt(
    app.appending(path: "build/built"),
    from: [
      app.appending(path: "Sources"), app.appending(path: "project.yml"),
      checkout.appending(path: "Package.swift"), checkout.appending(path: "sdk/swift/Sources"),
    ],
    by: "these lines on a Mac, from the repository's root:\n\(buildingTheApp)")
  // the app stamps its lines by the simulator's clock, which is the machine's
  try await withServerOnTheMachinesClock { server in
    let key = try await createProject(server, "ios")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let products = app.appending(path: "build/Build/Products/Release-iphonesimulator")
    let bundle = products.appending(path: "VigilE2E.app")
    try await stage("the release step") {
      try command(
        [
          "e2e/ios/release.sh", bundle.path, products.appending(path: "VigilE2E.app.dSYM").path,
          "ios",
        ],
        environment: ["VIGIL_URL": server.url.absoluteString, "VIGIL_TOKEN": ci])
    }
    try await stage("the install") {
      try command(["xcrun", "simctl", "install", device, bundle.path])
    }
    func launchApp(sendsLines: Bool = false) throws {
      try command(
        ["xcrun", "simctl", "launch", device, "app.vigil.e2e"],
        environment: [
          "SIMCTL_CHILD_VIGIL_URL": server.url.absoluteString,
          "SIMCTL_CHILD_VIGIL_KEY": key,
          "SIMCTL_CHILD_VIGIL_LINES": sendsLines ? "yes" : "no",
        ])
    }
    /// How often each end of an operation was counted.
    func ended() throws -> [String] {
      try stored(
        server,
        """
        SELECT name, outcome, word, sum(runs) FROM run_hours JOIN run_ends ON run_ends.id = end_id
        JOIN run_names ON run_names.id = name_id GROUP BY end_id ORDER BY name
        """)
    }
    // ended by the test long before its first tick: what it recorded is on the disk, and the launch after it sends it
    try await stage("the first launch, until its operations are kept,") {
      try launchApp()
      let container = try command([
        "xcrun", "simctl", "get_app_container", device, "app.vigil.e2e", "data",
      ]).trimmingCharacters(in: .whitespacesAndNewlines)
      let kept = URL(filePath: container).appending(
        path: "Library/Application Support/vigil/current.records")
      let isKept = try await becomesTrue {
        // on a machine so slow that the tick came first, the server has them
        try !ended().isEmpty
          || (try? String(contentsOf: kept, encoding: .utf8))?.contains(#""e2e.open""#) == true
      }
      #expect(isKept, "the first launch kept no operation at \(kept.path)")
      try command(["xcrun", "simctl", "terminate", device, "app.vigil.e2e"])
    }
    try await stage("the second launch, until its operations and the lines are stored,") {
      try launchApp(sendsLines: true)
      // the launch before's and the lines come at once, and its own operations with its tick
      let runs = ["e2e.open|ok||2", "e2e.save|failed|offline|2"]
      let areThere = try await becomesTrue {
        try ended() == runs
          && stored(server, "SELECT count(*) FROM reports WHERE kind = 'lines'") == ["1"]
      }
      let ends = try ended()
      let journal = try areThere ? "" : server.journal().joined(separator: "\n")
      #expect(areThere, "\(ends)\n\(journal)")
    }
    try await stage("the reads after it") {
      try command(["xcrun", "simctl", "terminate", device, "app.vigil.e2e"])
      try await waitForTheWorker(server)
      let counted = try stored(server, "SELECT sum(launches), sum(crashed) FROM launch_hours")
      #expect(counted == ["2|0"], "a Release build's launches are production's")
      // the error it logged is a group of its site, and crashed no launch
      let groups = try stored(
        server,
        """
        SELECT outcome, title, sum(events) FROM group_hours JOIN groups ON groups.id = group_id GROUP BY group_id
        """)
      #expect(
        groups == ["loggedError|VigilE2E/E2EApp.swift init(): e2e cart.save_fail reason=offline|2"])
      let before = try stored(
        server,
        "SELECT before ->> '$[#-1].message' FROM reports WHERE kind = 'loggedError' ORDER BY id")
      let launched = before.count { $0.hasPrefix("e2e launched install=") }
      #expect(before.count == 2, "\(before)")
      #expect(launched == 2, "\(before)")
    }
  }
}
