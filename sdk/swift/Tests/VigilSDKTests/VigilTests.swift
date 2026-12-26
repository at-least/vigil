import Foundation
import Synchronization
import Testing
import VigilWire

@testable import VigilSDK

/// MetricKit names a frame's binary, not whose it is: the SDK lists the bundle's own, the executable and each
/// embedded framework by the name of its `.framework` directory.
@Test(.ownFolder) func theAppsBinariesAreItsExecutableAndItsEmbeddedFrameworks() throws {
  let frameworks = try temporaryDirectory()
  for name in ["Connect.framework", "AnalyticsSDK.framework", "libswiftCore.dylib", "notes.txt"] {
    try FileManager.default.createDirectory(
      at: frameworks.appending(path: name), withIntermediateDirectories: true)
  }
  let executable = URL(
    filePath: "/private/var/containers/Bundle/Application/X/Shop.app/Shop")
  #expect(
    Vigil.appBinaries(executable: executable, frameworks: frameworks) == [
      "Shop", "AnalyticsSDK", "Connect",
    ])
  #expect(
    Vigil.appBinaries(executable: executable, frameworks: frameworks.appending(path: "absent"))
      == ["Shop"],
    "an app that embeds no framework has no Frameworks directory")
}

/// The tests are compiled with `DEBUG` set; server/Tests' iOS end-to-end test holds what a Release build reports.
@Test func aBuildWithDEBUGSetReportsDebug() {
  #expect(Vigil.environment == .debug)
}

/// The executable's UUID is the one its dSYM carries: dwarfdump reads the same one from the file on disk.
@Test func theExecutablesUUIDIsTheOneDwarfdumpReads() throws {
  let found = try #require(Vigil.executable(), "the test runner's executable has an LC_UUID")
  let dwarfdump = Process()
  dwarfdump.executableURL = URL(filePath: "/usr/bin/xcrun")
  dwarfdump.arguments = ["dwarfdump", "--uuid", found.path]
  let out = Pipe()
  dwarfdump.standardOutput = out
  try dwarfdump.run()
  dwarfdump.waitUntilExit()
  let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
  #expect(text.contains("UUID: \(found.uuid.uuidString) "), "dwarfdump says \(text)")
}

/// An app does not fail over its logging: a line before `start` is dropped, and said once.
@Test func aLogBeforeStartIsDroppedAndSaidOnce() {
  let said = Said()
  Vigil.log(.info, "op=app action=start", site: site, say: { said.append($0) })
  Vigil.log(.info, "op=app action=start", site: site, say: { said.append($0) })
  #expect(said.lines == ["vigil dropped a line logged before Vigil.start"])
}

/// Only the app records: an app extension's container is not the app's, so its process would be another install
/// counting its own sessions.
@Test func anAppExtensionRecordsNothingAndSaysWhyItsLinesAreDropped() {
  #expect(
    Vigil.records(
      bundle: URL(filePath: "/private/var/containers/Bundle/Application/X/Shop.app")))
  #expect(
    !Vigil.records(
      bundle: URL(
        filePath: "/private/var/containers/Bundle/Application/X/Shop.app/PlugIns/Share.appex")))
  #expect(
    Vigil.dropped("a line logged", .appExtension(installID: "x"))
      == "vigil dropped a line logged in an app extension: lines and operations are recorded in the app alone"
  )
  #expect(Vigil.dropped("a line logged", nil) == "vigil dropped a line logged before Vigil.start")
  #expect(
    Vigil.dropped("an operation begun", nil)
      == "vigil dropped an operation begun before Vigil.start")
}

/// An Info.plist's version or build that vigil refuses every batch of a launch for, by 400, is refused in the words that
/// `start` ends the app with: which was found, and the setting that mends it.
@Test func aVersionOrBuildThatVigilRefusesIsSaidWithItsFix() throws {
  // 341 characters of three bytes, and one of one
  let longest = String(repeating: "購", count: 341) + "1"
  for taken in ["219", longest] {
    #expect(try Vigil.release(.build, in: ["CFBundleVersion": taken]) == taken)
  }
  let version =
    ", and vigil refuses every batch of such a release: set CFBundleShortVersionString to a text of 1 to 1024 bytes, "
    + "by MARKETING_VERSION in the target's build settings"
  let build =
    ", and vigil refuses every batch of such a release: set CFBundleVersion to a text of 1 to 1024 bytes, "
    + "by CURRENT_PROJECT_VERSION in the target's build settings"
  let cases: [(Vigil.ReleaseKey, [String: Any]?, String)] = [
    (.build, nil, "the app's Info.plist has no CFBundleVersion" + build),
    (
      .version, ["CFBundleVersion": "219"],
      "the app's Info.plist has no CFBundleShortVersionString" + version
    ),
    (
      .build, ["CFBundleVersion": 219],
      "the CFBundleVersion of the app's Info.plist is no text" + build
    ),
    (
      .version, ["CFBundleShortVersionString": ""],
      "the CFBundleShortVersionString of the app's Info.plist is empty" + version
    ),
    (
      .build, ["CFBundleVersion": longest + "1"],
      "the CFBundleVersion of the app's Info.plist takes 1025 bytes" + build
    ),
  ]
  for (key, info, said) in cases {
    let refusal = #expect(throws: Vigil.ReleaseRefusal.self) { try Vigil.release(key, in: info) }
    #expect(refusal?.description == "Vigil.start: " + said)
  }
}

/// `start` ends an app that vigil would refuse every batch of, and one whose crashes no dSYM would be found for: it says
/// so on the developer's machine, where nothing else would before the app ships.
@Test func aStartOfAnAppWithNoReleaseOrNoUUIDEndsIt() async {
  await #expect(processExitsWith: .failure) {
    _ = Vigil.requiredRelease(.version, in: ["CFBundleVersion": "219"])
  }
  await #expect(processExitsWith: .failure) {
    _ = Vigil.requiredRelease(.build, in: ["CFBundleShortVersionString": "2.2"])
  }
  await #expect(processExitsWith: .failure) {
    _ = Vigil.uuid(of: nil)
  }
}

@Test func theInstallIDBeforeStartEndsTheApp() async {
  await #expect(processExitsWith: .failure) {
    _ = Vigil.installID
  }
}

/// A second `start` traps before it opens anything: a second recorder on the queue would seal the first's lines and
/// count a second session.
@Test func aSecondStartTrapsBeforeItOpensTheQueue() async {
  await #expect(processExitsWith: .failure) {
    let state = Mutex(Vigil.State())
    Vigil.begin(in: state, firstStart)
    Vigil.begin(in: state, secondStart)
  }
}

private func firstStart() -> Vigil.Started {
  .appExtension(installID: installA)
}

/// Ends the process as a success: a second `start` that runs it opened before it trapped.
private func secondStart() -> Vigil.Started {
  exit(0)
}

/// The process started before this test, and after the machine did.
@Test func theProcessStartIsTheKernels() {
  let said = Said()
  let started = Vigil.processStart(orElse: { .distantFuture }, say: { said.append($0) })
  #expect(said.lines == [])
  #expect(started < Date())
  let age = ProcessInfo.processInfo.systemUptime
  #expect(started > Date() - age - 60)
}
