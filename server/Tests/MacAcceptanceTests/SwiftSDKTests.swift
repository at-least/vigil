import CraftedInputs
import Foundation
import Synchronization
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures
@testable import VigilSDK

/// The Swift SDK's queue and sender as an app runs them, against a server: each install a folder of its own, and a
/// clock of its own, which begins at the server's, so a 429's backoff is waited out without waiting. `withDevice` makes one.
private final class Device: Sendable {
  private final class Clock: Sendable {
    private let now: Mutex<Date>
    init(at start: Date) { now = Mutex(start) }
    func read() -> Date { now.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { now.withLock { $0 += seconds } }
  }

  private final class Lines: Sendable {
    let said = Mutex<[String]>([])
  }

  let recorder: Recorder
  let folder: URL
  /// The lines that the recorder said.
  var said: [String] { lines.said.withLock { $0 } }
  private let lines = Lines()
  private let clock: Clock
  private let server: Server

  init(_ server: Server, key: String, version: String, build: String, platform: API.Platform)
    throws
  {
    let clock = Clock(at: at(try server.clock.milliseconds()))
    self.clock = clock
    self.server = server
    folder = server.folder.appending(path: "device-\(UUID().uuidString)")
    let launch = API.AppLaunch(
      installID: UUID().uuidString.lowercased(), version: version, build: build,
      environment: .production, osVersion: "18.2", deviceModel: "iPhone17,3",
      platform: platform, startedAt: clock.read())
    let sender = HTTPSender(
      url: server.url, key: key, session: URLSession(configuration: .ephemeral))
    recorder = Recorder(
      dir: folder, launch: launch, sender: sender, now: { clock.read() },
      elapsedMs: { Int64(clock.read().timeIntervalSince1970 * 1000) },
      say: { [lines] line in lines.said.withLock { $0.append(line) } })
  }

  /// Stops the recorder, which cancels its timers, and waits for what its queue was given: a send still under way is not
  /// waited for, as its answer does nothing once the recorder stopped.
  func end() async {
    recorder.stop(TestEnded())
    await recorder.settleWrites()
  }

  /// Ticks until the device holds no batch, a second of the server's clock and past the longest backoff between ticks.
  func sendAll() async throws {
    for _ in 0..<20 {
      await recorder.tickNow()
      if try BatchQueue(dir: folder, say: { _ in }).batches().isEmpty { return }
      clock.advance(31 * 60)
      try server.clock.advance(seconds: 1)
    }
    throw HarnessError(description: "the device still holds batches after 20 ticks")
  }
}

/// Why a device's recorder stops as its test ends.
private struct TestEnded: Error, CustomStringConvertible {
  let description = "the test ended"
}

/// Runs `body` with a device, whose recorder has stopped once this returns or throws: its folder is in the server's, which
/// goes then, and a recorder still at work would lose a file it deletes, or write into a folder that is gone.
private func withDevice(
  _ server: Server, key: String, version: String, build: String,
  _ body: (Device) async throws -> Void
) async throws {
  let device = try Device(server, key: key, version: version, build: build, platform: probe)
  do {
    try await body(device)
  } catch {
    await device.end()
    throw error
  }
  await device.end()
}

private let probe = API.Platform.ios(
  executableUUID:
    UUID(
      uuid: (
        0x3A, 0xA4, 0x44, 0x74, 0xDC, 0x71, 0x3F, 0x3C, 0xAD, 0xED, 0x94, 0xC8, 0xDB, 0x9F, 0xBB,
        0xBB
      )),
  appBinaries: ["MXProbe"])

/// A device's recorder has stopped, and its writes have ended, as its test ends, on a failure too.
@Test func aDevicesRecorderHasStoppedOnceItsTestEnds() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    for isFailing in [false, true] {
      var made: Device?
      do {
        try await withDevice(server, key: key, version: "1.4.0", build: "212") { device in
          made = device
          device.recorder.start()
          if isFailing { throw CocoaError(.featureUnsupported) }
        }
        #expect(!isFailing)
      } catch let error as CocoaError where error.code == .featureUnsupported {
        #expect(isFailing)
      }
      #expect(try #require(made).said == ["vigil stopped recording: the test ended"])
    }
  }
}

/// The SDK's sender, as the server answers it: stored, refused for good, or later.
@Test func theSwiftSDKsSenderReadsTheServersAnswers() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let sender = HTTPSender(
      url: server.url, key: key, session: URLSession(configuration: .ephemeral))
    let now = at(try server.clock.milliseconds())
    let batch = API.SendBatch.Input(
      batchID: UUID().uuidString.lowercased(), sentAt: now,
      launch: API.AppLaunch(
        installID: UUID().uuidString.lowercased(), version: "1.4.0", build: "212",
        environment: .production, osVersion: "18.2", deviceModel: "iPhone17,3", platform: probe,
        startedAt: now),
      launchStart: true, records: [])
    let stored = await sender.send(batch)
    guard case .stored = stored else {
      Issue.record("a batch the server stores is stored: \(stored)")
      return
    }
    var noID = batch
    noID.batchID = "batch-1"
    let refused = await sender.send(noID)
    guard case .refused(let reason) = refused else {
      Issue.record("a batch the server will never store is refused for good: \(refused)")
      return
    }
    #expect(reason.contains("batchID"), "\(reason)")
    let wrongKey = HTTPSender(
      url: server.url, key: "no-such-key", session: URLSession(configuration: .ephemeral))
    let kept = await wrongKey.send(batch)
    guard case .later(let later, _) = kept else {
      Issue.record("an unknown key keeps the batch for later: \(kept)")
      return
    }
    #expect(later.hasPrefix("http 401: "), "\(later)")
  }
}

private enum Reason: String, Vigil.Word { case asNew, noStock, offline }

/// A launch through the SDK is a launch, each operation that ended a run of its end, its error a group with the lines before
/// it, and the ring one report of the lines as `sendLines` is called. A line that is no error comes with those alone.
@Test func whatAnAppDoesThroughTheSwiftSDKIsCountedAndStored() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    try await withDevice(server, key: key, version: "1.4.0", build: "212") { device in
      let recorder = device.recorder
      recorder.start()
      let site = API.SwiftSite(fileID: "Shop/Cart.swift", function: "load()", line: 3)
      recorder.log(.info, "a / slash and ü", site: site)
      let checkout = recorder.begin("checkout")
      recorder.log(.error, "cart.load_fail reason=offline", site: site)
      recorder.log(.error, "cart.load_fail reason=offline", site: site)
      checkout.end(.failed(Reason.offline))
      recorder.begin("checkout").end(.refused(Reason.noStock))
      recorder.begin("checkout").end(.ok(Reason.asNew))
      for _ in 0..<150 { recorder.begin("open").end() }
      recorder.sendLines()
      try await device.sendAll()
      #expect(
        try stored(
          server,
          """
          SELECT name, outcome, word, sum(runs) FROM run_hours JOIN run_ends ON run_ends.id = end_id
          JOIN run_names ON run_names.id = name_id GROUP BY end_id ORDER BY name, outcome
          """) == [
            "checkout|failed|offline|1", "checkout|ok|asNew|1", "checkout|refused|noStock|1",
            "open|ok||150",
          ])
      #expect(try stored(server, "SELECT sum(launches), sum(crashed) FROM launch_hours") == ["1|0"])
      // the launch met the error, which is one event however often its site came
      #expect(try stored(server, "SELECT sum(events) FROM group_hours") == ["1"])
      #expect(
        try stored(
          server,
          """
          SELECT kind, logged ->> 'count', value ->> 'message' FROM reports, json_each(before) WHERE kind = 'loggedError'
          """) == ["loggedError|2|a / slash and ü"])
      #expect(try stored(server, "SELECT count(*) FROM reports WHERE kind = 'lines'") == ["1"])
    }
  }
}

/// MetricKit's crash, passed by the SDK's subscriber path as Apple wrote it, is a crash of its release whose report names the
/// frames of the uploaded dSYM and has the lines that were logged before the payload's end.
@Test func aMetricKitCrashSentByTheSwiftSDKIsReportedWithItsFramesAndLines() async throws {
  let payload = try fixture("ios/crash-diagnostic.json")
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let agent = try await createToken(server, "daily-agent")
    #expect(
      try await uploadSymbolFile(server, ci: ci, project: "shop", fixture("ios/MXProbe.dwarf"))
        .status == 200)
    try await withDevice(server, key: key, version: "1.0", build: "7") { device in
      device.recorder.start()
      device.recorder.log(.info, "cart opened", site: nil)
      let end = at(try server.clock.milliseconds() + 1)
      device.recorder.report(diagnostics: [DiagnosticPayload(json: payload, end: end)])
      try await device.sendAll()
      try await waitForTheWorker(server)
      let rows = try stored(
        server,
        """
        SELECT reports.id, outcome, before ->> '$[0].message' FROM reports JOIN groups ON groups.id = group_id
        """)
      let row = try #require(rows.first).split(separator: "|")
      #expect(rows.count == 1, "\(rows)")
      #expect(row.dropFirst() == ["crash", "cart opened"], "\(rows)")
      let report = try await answeredReport(server, token: agent, try #require(Int64(row[0])))
      let frames = report.frames.joined(separator: "\n")
      #expect(frames.contains("writeThroughNull()"), "\(frames)")
      #expect(frames.contains("main ("), "\(frames)")
    }
  }
}

/// The deepest payload that JSONDecoder takes, 512 levels, is read on each thread of the server's that reads one, ingest's and
/// the worker's: on macOS each has 512 KiB of stack, where Linux's have 8 MiB. One frame more is no payload, and is told.
@Test func theDeepestPayloadIsReadOnTheServersThreads() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let batch = try appBatch(
      [253, 254].map { Crafted.metricKitPayload(frames: $0) }.map { appDiagnostic($0) },
      launch: appLaunch(platform: probe))
    #expect(try await sendAppBatch(server, key: key, batch).status == 200)
    try await waitForTheWorker(server)
    // the last one read is the payload one frame too deep
    try await waitForJournal(server, #""reason":"notAMetricKitPayload""#)
    let said = try server.journal().filter { $0.contains(#""msg":"worker: "#) }
    #expect(said.count == 2, "\(said)")
    #expect(said.first?.contains(#""msg":"worker: symbolicated""#) == true, "\(said)")
    #expect(said.last?.contains(#""reason":"notAMetricKitPayload""#) == true, "\(said)")
  }
}
