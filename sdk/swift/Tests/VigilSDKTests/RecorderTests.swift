import Foundation
import Synchronization
import Testing
import VigilWire

@testable import VigilSDK

private struct Recording {
  let sender = FakeSender()
  let clock = Clock()
  let said = Said()

  func recorder(
    dir: URL? = nil, version: String = "2.2", cap: Int = batchLimitBytes,
    tickInterval: TimeInterval = Recorder.tickInterval, heldBy held: HeldSender? = nil,
    uptime: Clock? = nil
  ) throws -> Recorder {
    let clock = clock
    let uptime = uptime ?? clock
    let said = said
    // a sampled launch at the rate 1 that has no settings kept: it asks for them first
    return endedBeforeItsFolderGoes(
      Recorder(
        dir: try dir ?? temporaryDirectory(), launch: launch(version), sender: held ?? sender,
        now: { clock.now }, elapsedMs: { milliseconds(uptime.now) },
        say: { said.append($0) }, kept: nil, budgets: nil, cap: cap, tickInterval: tickInterval))
  }

  /// A launch as `Vigil.start` opens it, sampled by the settings the launches before it kept.
  func open(_ dir: URL, version: String) -> Recorder {
    let said = said
    let clock = clock
    return endedBeforeItsFolderGoes(
      Vigil.open(
        dir: dir,
        launch: { id, sampling in
          var opened = launch(version, install: id)
          opened.sampled = sampling.sampled
          opened.rate = sampling.rate
          opened.threshold = sampling.threshold
          return opened
        }, sender: sender, now: { clock.now }, elapsedMs: { milliseconds(clock.now) },
        say: { said.append($0) }))
  }
}

/// A test that ends while a recorder of its own sends, its timer running: the recorder has stopped before the folder
/// goes, and the answer that comes after writes nothing.
@Test(arguments: [false, true]) func aTestsFolderGoesOnceItsRecordersHaveEnded(isFailing: Bool)
  async throws
{
  let sender = HeldSender()
  let made = Mutex<(recorder: Recorder, folder: URL, ask: HeldSender.Held)?>(nil)
  let said = Said()
  let test = try #require(Test.current)
  do {
    try await OwnFolder().provideScope(for: test, testCase: Test.Case.current) {
      let folder = try #require(OwnFolder.current).folder
      let recorder = endedBeforeItsFolderGoes(
        Recorder(
          dir: try temporaryDirectory(), launch: launch("2.2"), sender: sender,
          now: { Date(timeIntervalSince1970: 1000) }, elapsedMs: { 0 }, say: { said.append($0) },
          kept: nil, budgets: nil, tickInterval: 0.05))
      recorder.start()
      let ask = try await sender.next()
      made.withLock { $0 = (recorder, folder, ask) }
      if isFailing { throw CocoaError(.featureUnsupported) }
    }
    #expect(!isFailing)
  } catch let error as CocoaError where error.code == .featureUnsupported {
    #expect(isFailing)
  }
  let (recorder, folder, ask) = try #require(made.withLock { $0 })
  #expect(!FileManager.default.fileExists(atPath: folder.path))
  ask.answer(storedAtOne)
  await recorder.settle()
  #expect(!FileManager.default.fileExists(atPath: folder.path), "the answer made the folder again")
  // the stop at the test's end alone: a recorder still at work would have said that its folder is gone
  #expect(said.lines == ["vigil stopped recording: the test ended"])
  #expect(sender.count == 1)
}

/// A send never holds what the app does back: a line, its logged error, an operation begun and one ended are on the
/// disk while vigil has not answered yet, so an app that crashes then loses none.
@Test(.ownFolder) func whatIsLoggedBegunAndEndedWhileASendIsUnderWayIsOnTheDisk() async throws {
  let dir = try temporaryDirectory()
  let sender = HeldSender()
  let recorder = try Recording().recorder(dir: dir, heldBy: sender)
  recorder.start()
  let ask = try await sender.next()
  recorder.log(.error, "card declined", site: site)
  _ = recorder.begin("checkout", attributes: [:])
  recorder.begin("sync", attributes: [:]).end()
  await recorder.settleWrites()
  let written = { (name: String) throws -> String in
    String(decoding: try Data(contentsOf: dir.appending(path: name)), as: UTF8.self)
  }
  let lines = try written("current.items")
  #expect(lines.contains("card declined"), "the line: \(lines)")
  #expect(try files(in: dir, endingIn: ".held").count == 1, "the logged error, held")
  let running = try written("operations.running")
  #expect(running.contains("checkout"), "still running: \(running)")
  #expect(!running.contains("sync"), "still running: \(running)")
  let ended = try written("current.operations")
  #expect(ended.contains("sync"), "ended: \(ended)")
  ask.answer(storedAtOne)
  try await sender.next().answer(storedAtOne)
  await recorder.settle()
}

/// A MetricKit payload Apple hands over while a send is under way, which it hands over once, is on the disk before the
/// answer, and is sent after it without waiting for the timer.
@Test(.ownFolder) func aPayloadReportedWhileASendIsUnderWayIsOnTheDiskAndGoesAfterIt() async throws
{
  let dir = try temporaryDirectory()
  let sender = HeldSender()
  let recorder = try Recording().recorder(dir: dir, heldBy: sender)
  recorder.start()
  let ask = try await sender.next()
  let crash = #"{"crashDiagnostics":[]}"#
  recorder.report(diagnostics: [Data(crash.utf8)])
  await recorder.settleWrites()
  #expect(try sealed(LogQueue(dir: dir)).map(\.payloads) == [[], [crash]])
  ask.answer(storedAtOne)
  let start = try await sender.next()
  #expect(start.batch?.launchStart == true)
  start.answer(storedAtOne)
  let payload = try await sender.next()
  #expect(payload.batch?.payloads == [crash])
  payload.answer(storedAtOne)
  await recorder.settle()
  #expect(try files(in: dir, endingIn: ".batch") == [])
}

/// One send at a time: a tick while one is under way makes its batch and leaves the sending to it, so no batch is sent
/// twice.
@Test(.ownFolder) func aTickWhileASendIsUnderWaySealsAndLeavesTheSendingToIt() async throws {
  let dir = try temporaryDirectory()
  let sender = HeldSender()
  let recorder = try Recording().recorder(dir: dir, heldBy: sender)
  recorder.start()
  try await sender.next().answer(storedAtOne)
  let start = try await sender.next()
  for message in ["nav login", "nav home"] {
    recorder.log(.info, message, site: site)
    await recorder.tickWrites()
  }
  #expect(try sealed(LogQueue(dir: dir)).map(\.messages) == [[], ["nav login"], ["nav home"]])
  start.answer(storedAtOne)
  for message in ["nav login", "nav home"] {
    let sent = try await sender.next()
    #expect(sent.batch?.messages == [message])
    sent.answer(storedAtOne)
  }
  await recorder.settle()
  #expect(sender.count == 4, "the settings, the start and the two lines, once each")
  #expect(try files(in: dir, endingIn: ".batch") == [])
}

/// The batch being sent is deleted by its answer alone: what the app logs meanwhile passes the cap, whose trim would
/// take this one, the oldest of lines, first.
@Test(.ownFolder) func theBatchBeingSentIsDeletedByItsAnswerAlone() async throws {
  let dir = try temporaryDirectory()
  let recording = Recording()
  let sender = HeldSender()
  let recorder = try recording.recorder(dir: dir, cap: 4_096, heldBy: sender)
  recorder.start()
  for _ in ["the settings", "the start"] {
    try await sender.next().answer(storedAtOne)
  }
  await recorder.settle()
  let padding = String(repeating: "x", count: 1_500)
  recorder.log(.info, "line 1 \(padding)", site: site)
  await recorder.tickWrites()
  var sent = try await sender.next()
  let file = try #require(try files(in: dir, endingIn: ".batch").first)
  for n in 2...4 {
    recorder.log(.info, "line \(n) \(padding)", site: site)
    await recorder.tickWrites()
  }
  #expect(try files(in: dir, endingIn: ".batch").count == 4)
  #expect(try files(in: dir, endingIn: ".batch").first == file)
  sent.answer(storedAtOne)
  for n in 2...4 {
    sent = try await sender.next()
    #expect(sent.batch?.messages == ["line \(n) \(padding)"])
    #expect(try !files(in: dir, endingIn: ".batch").contains(file), "deleted by its answer")
    sent.answer(storedAtOne)
  }
  await recorder.settle()
  #expect(recording.said.lines == [], "the recorder records on")
}

/// An answer that comes after a disk failure stopped the recorder does nothing: the batch stays for the next launch, no
/// settings are kept and nothing more is sent.
@Test(.ownFolder) func anAnswerAfterTheRecorderStoppedDoesNothing() async throws {
  let dir = try temporaryDirectory()
  let recording = Recording()
  let sender = HeldSender()
  let recorder = try recording.recorder(dir: dir, heldBy: sender)
  recorder.start()
  try await sender.next().answer(storedAtOne)
  let start = try await sender.next()
  recorder.report(diagnostics: [Data(#"{"crashDiagnostics":[]}"#.utf8)])
  recorder.stop(CocoaError(.fileWriteOutOfSpace))
  await recorder.settleWrites()
  start.answer(.stored(settings(rate: 0.5)))
  await recorder.settle()
  #expect(try sealed(LogQueue(dir: dir)).map(\.launchStart) == [true, false])
  #expect(
    KeptSettings.read(in: dir)?.settings.rate == 1, "the settings call's answer, before the stop")
  #expect(sender.count == 2)
  #expect(recording.said.lines.count == 1, "\(recording.said.lines)")
}

/// A failure's backoff holds for the settings call and the batches alike, one sealed while the failing call was under way
/// too.
@Test(.ownFolder) func aSettingsCallThatFailsHoldsBackItselfAndTheBatches() async throws {
  let recording = Recording()
  let sender = HeldSender()
  let recorder = try recording.recorder(heldBy: sender)
  recorder.start()
  let ask = try await sender.next()
  let crash = #"{"crashDiagnostics":[]}"#
  recorder.report(diagnostics: [Data(crash.utf8)])
  await recorder.settleWrites()
  ask.answer(.later("offline"))
  await recorder.settle()
  recording.clock.now += 29
  await recorder.tickNow()
  #expect(sender.count == 1, "nothing is sent inside the backoff")
  recording.clock.now += 1
  await recorder.tickWrites()
  let again = try await sender.next()
  #expect(again.call == ask.call)
  again.answer(storedAtOne)
  for payloads in [[], [crash]] {
    let sent = try await sender.next()
    #expect(sent.batch?.payloads == payloads)
    sent.answer(storedAtOne)
  }
  await recorder.settle()
}

/// A launch is a session: its first batch is `launchStart` and holds nothing else, and later batches are not.
@Test(.ownFolder) func theLaunchsFirstBatchIsItsStartAndItsLinesFollowWithoutOne() async throws {
  let recording = Recording()
  let recorder = try recording.recorder()
  recorder.start()
  recorder.log(.info, "player.select ok", site: site)
  recorder.log(.warn, "indexer.pull_fail reason=offline", site: site)
  await recorder.tickNow()
  let sent = recording.sender.sent
  #expect(sent.map(\.launchStart) == [true, false])
  #expect(sent.map(\.logs.count) == [0, 2])
  #expect(sent.last?.logs.map(\.severity) == [.info, .warn])
  #expect(sent.last?.messages == ["player.select ok", "indexer.pull_fail reason=offline"])
  #expect(sent.last?.logs.first?.at == Date(timeIntervalSince1970: 1000))
  #expect(sent.allSatisfy { $0.launch == launch("2.2") })
  await recorder.tickNow()
  #expect(recording.sender.sent.count == 2, "a stored batch is deleted")
}

/// Two MetricKit payloads handed over at once, each under the cap and together past it, both arrive: nothing is
/// deleted before a send that may take it.
@Test(.ownFolder) func payloadsPastTheCapTogetherAllArriveWhereVigilAnswers() async throws {
  let recording = Recording()
  let recorder = try recording.recorder(cap: 4_096)
  recorder.start()
  await recorder.settle()
  let payloads = ["crash", "hang"].map { $0 + String(repeating: "x", count: 2_500) }
  recorder.report(diagnostics: payloads.map { Data($0.utf8) })
  await recorder.settle()
  // a trim's line would go with the next tick
  await recorder.tickNow()
  let sent = recording.sender.sent
  #expect(sent.flatMap(\.payloads) == payloads)
  #expect(sent.flatMap(\.messages) == [], "no line says that a batch was dropped")
}

/// While vigil cannot be reached the queue is held to its cap, as the send fails and at each tick of its backoff: log
/// batches go first, then the others oldest first, and a line says what went.
@Test(.ownFolder) func aQueuePastTheCapIsTrimmedWhileVigilCannotBeReached() async throws {
  let dir = try temporaryDirectory()
  let recording = Recording()
  let sender = HeldSender()
  let recorder = try recording.recorder(dir: dir, cap: 4_096, heldBy: sender)
  let left = { try sealed(LogQueue(dir: dir)).map { $0.payloads + $0.messages } }
  let said = {
    String(decoding: try Data(contentsOf: dir.appending(path: "current.items")), as: UTF8.self)
  }
  recorder.start()
  let ask = try await sender.next()
  // two payloads and the start fit the cap, and no line beside them
  let padding = String(repeating: "x", count: 1_400)
  recorder.log(.info, "nav login", site: site)
  recorder.report(diagnostics: [Data("crash\(padding)".utf8), Data("hang\(padding)".utf8)])
  recorder.log(.info, "nav home", site: site)
  await recorder.tickWrites()
  #expect(
    try left() == [[], ["crash\(padding)"], ["hang\(padding)"], ["nav login"], ["nav home"]],
    "past the cap while the send is under way")
  ask.answer(.later("offline"))
  await recorder.settle()
  #expect(
    try left() == [[], ["crash\(padding)"], ["hang\(padding)"]], "trimmed as the send failed")
  var line = try said()
  #expect(
    line.contains("vigil.queue status=full dropped_lines=2 dropped_payloads=0 dropped_starts=0"),
    "\(line)")

  // two payloads more inside the backoff, whose tick seals that line too
  recorder.report(diagnostics: [Data("disk\(padding)".utf8), Data("cpu\(padding)".utf8)])
  await recorder.settle()
  #expect(
    try left() == [["disk\(padding)"], ["cpu\(padding)"]], "trimmed at a tick of the backoff")
  line = try said()
  #expect(
    line.contains("vigil.queue status=full dropped_lines=1 dropped_payloads=2 dropped_starts=1"),
    "\(line)")
  #expect(sender.count == 1, "nothing is sent inside the backoff")
}

/// Each MetricKit payload is sent as Apple wrote it, a batch of its own under the launch that received it.
@Test(.ownFolder) func aMetricKitPayloadIsSentUnchangedInABatchOfItsOwn() async throws {
  let recording = Recording()
  let recorder = try recording.recorder()
  recorder.start()
  let crash = #"{"crashDiagnostics":[{"version":"1.0.0"}],  "timeStampEnd":"2026-11-14 23:59:00"}"#
  let hang = #"{"hangDiagnostics":[{}]}"#
  recorder.report(diagnostics: [Data(crash.utf8), Data(hang.utf8)])
  await recorder.tickNow()
  let sent = recording.sender.sent.dropFirst()
  #expect(sent.map(\.payloads) == [[crash], [hang]])
  #expect(sent.map(\.logs.count) == [0, 0])
  #expect(Set(sent.map(\.batchID)).count == 2, "each batch its own id")
}

/// An error or a fatal is also a logged error, sent once a launch for each site (file, function and line) in a batch
/// of its own, at the tick after it with the times the site came until then; an info or a warn is a line alone, and
/// every call is a line too.
@Test(.ownFolder) func aSiteLoggedManyTimesInOneLaunchIsOneEvent() async throws {
  let recording = Recording()
  let recorder = try recording.recorder()
  recorder.start()
  let pay = API.SwiftSite(fileID: "Shop/Checkout.swift", function: "pay(for:)", line: 12)
  let load = API.SwiftSite(fileID: "Shop/Checkout.swift", function: "load()", line: 30)
  for n in 0..<3 {
    recorder.log(.error, "order \(n) failed", site: pay)
  }
  recorder.log(.fatal, "no profile", site: load)
  recorder.log(.warn, "slow", site: load)
  await recorder.tickNow()
  let reports = recording.sender.sent.flatMap(\.reports).compactMap { report -> API.LoggedError? in
    if case .loggedError(let logged) = report { logged } else { nil }
  }
  #expect(reports.map(\.message) == ["order 0 failed", "no profile"])
  #expect(reports.map(\.severity) == [.error, .fatal])
  #expect(reports.map(\.site) == [.swift(pay), .swift(load)])
  #expect(reports.map(\.count) == [3, 1])
  #expect(
    recording.sender.sent.filter { !$0.loggedErrors.isEmpty }.map(\.records.count) == [1, 1],
    "a batch of its own")
  #expect(recording.sender.sent.flatMap(\.messages).count == 5)
  recorder.log(.error, "order 3 failed", site: pay)
  await recorder.tickNow()
  #expect(recording.sender.sent.flatMap(\.loggedErrors).count == 2, "sent once a launch")
}

/// A launch killed before its tick leaves its logged errors held: the next launch sends them as they were written.
@Test(.ownFolder) func aHeldLoggedErrorIsSentWhenTheProcessIsKilled() async throws {
  let dir = try temporaryDirectory()
  let recording = Recording()
  recording.sender.answer = .later("offline")
  let killed = try recording.recorder(dir: dir)
  killed.start()
  let load = API.SwiftSite(fileID: "Shop/Checkout.swift", function: "load()", line: 30)
  killed.log(.error, "no profile", site: load)
  killed.log(.error, "no profile again", site: load)
  // no tick: the process is killed once its queue wrote what it was given
  killed.stop(CocoaError(.userCancelled))
  await killed.settle()
  recording.sender.answer = storedAtOne
  let next = try recording.recorder(dir: dir)
  next.start()
  await next.tickNow()
  #expect(
    recording.sender.sent.flatMap(\.loggedErrors).map { "\($0.message) \($0.count)" } == [
      "no profile 1"
    ])
}

/// A payload past the limit is never queued; a line says how large it was.
@Test(.ownFolder) func aPayloadPastTheLimitIsDroppedAndSaid() async throws {
  let recording = Recording()
  let recorder = try recording.recorder(cap: 4096)
  recorder.start()
  recorder.report(diagnostics: [Data(String(repeating: "x", count: 5000).utf8)])
  await recorder.tickNow()
  #expect(recording.sender.sent.map(\.payloads) == [[], []])
  #expect(
    recording.sender.sent.last?.messages == [
      "vigil.queue status=too_large dropped_payload_bytes=5000"
    ])
}

/// 500 lines seal a batch without waiting for the tick.
@Test(.ownFolder) func linesPastFiveHundredAreSentInBatchesOfFiveHundred() async throws {
  let recording = Recording()
  let recorder = try recording.recorder()
  recorder.start()
  for n in 0...1000 {
    recorder.log(.info, "line \(n)", site: site)
  }
  await recorder.tickNow()
  let sent = recording.sender.sent.dropFirst()
  #expect(sent.map(\.logs.count) == [500, 500, 1])
  #expect(sent.map(\.messages.first) == ["line 0", "line 500", "line 1000"])
}

/// A launch killed mid-write: its whole lines are sent under its launch, and this launch counts the cut one.
@Test(.ownFolder) func aKilledLaunchsCutLineIsCountedInALineOfThisLaunch() async throws {
  let dir = try temporaryDirectory()
  let killed = LogQueue(dir: dir)
  _ = try killed.open(launch: launch("2.1"))
  _ = try killed.append(line("nav login"))
  try cutLineAtTheEnd(of: dir, [9, 0, 0, 0, 1])

  let recording = Recording()
  let recorder = try recording.recorder(dir: dir)
  recorder.start()
  await recorder.tickNow()
  let sent = recording.sender.sent
  #expect(sent.map(\.version) == ["2.1", "2.2", "2.2"])
  #expect(
    sent.map(\.messages) == [
      ["nav login"], [], ["vigil.queue status=unreadable dropped_lines=1"],
    ])
  #expect(sent.last?.logs.map(\.severity) == [.warn])
}

/// Six batches of just under 1 MiB pass the 5 MiB a device keeps: the oldest lines go, the launch's start stays,
/// and a line says what went.
@Test(.ownFolder) func aDeviceKeepsItsNewestFiveMebibytesAndSaysHowManyLinesItDropped() async throws
{
  let recording = Recording()
  let recorder = try recording.recorder()
  recording.sender.answer = .later("unavailable")
  recorder.start()
  let padding = String(repeating: "x", count: (1 << 20) - 1000)
  for n in 1...6 {
    recorder.log(.info, "line \(n) \(padding)", site: site)
    await recorder.tickNow()
  }
  #expect(recording.sender.sent.count == 1, "only the first tick is outside the backoff")
  recording.sender.answer = storedAtOne
  recording.clock.now += 30
  await recorder.tickNow()
  // the first send, the start's, was answered later: it is sent again first, ahead of the lines kept
  let delivered = recording.sender.sent.dropFirst().map {
    $0.messages.map { $0.hasPrefix("line ") ? String($0.prefix(6)) : $0 }
  }
  #expect(
    delivered == [
      [], ["line 2"], ["line 3"], ["line 4"], ["line 5"], ["line 6"],
      ["vigil.queue status=full dropped_lines=1 dropped_payloads=0 dropped_starts=0"],
    ])
}

@Test(.ownFolder) func theWaitBetweenSendsDoublesFrom30SecondsUpTo30Minutes() async throws {
  let recording = Recording()
  let recorder = try recording.recorder()
  recording.sender.answer = .later("unavailable")
  recorder.start()
  await recorder.tickNow()
  var sends = 1
  for wait in [30.0, 60, 120, 240, 480, 960, 1800, 1800] {
    recording.clock.now += wait - 1
    await recorder.tickNow()
    #expect(recording.sender.sent.count == sends, "sent \(wait - 1) s after failure \(sends)")
    recording.clock.now += 1
    await recorder.tickNow()
    sends += 1
    #expect(recording.sender.sent.count == sends, "not sent \(wait) s after failure \(sends - 1)")
  }
}

/// The wait after a failed send is measured by the monotonic clock: the device's date set right, a day back or a day on,
/// neither holds a send up nor sends sooner.
@Test(.ownFolder) func theWaitAfterAFailedSendIsNotMeasuredByTheDevicesDate() async throws {
  let day: TimeInterval = 24 * 60 * 60
  for step in [-day, day] {
    let recording = Recording()
    let uptime = Clock()
    let recorder = try recording.recorder(uptime: uptime)
    recording.sender.answer = .later("unavailable")
    recorder.start()
    await recorder.settle()
    recording.clock.now += step
    uptime.now += 29
    await recorder.tickNow()
    #expect(recording.sender.sent.count == 1, "29 s after the failure, the date \(step) s off")
    uptime.now += 1
    await recorder.tickNow()
    #expect(recording.sender.sent.count == 2, "30 s after the failure, the date \(step) s off")
  }
}

/// A tick inside the backoff, which trims, sends nothing though the backoff ends while it trims: a trim right before a
/// send would delete what the send could take.
@Test(.ownFolder) func aTickThatTrimsSendsNothingThoughTheBackoffEndsMeanwhile() async throws {
  let recording = Recording()
  let uptime = Clock()
  let recorder = try recording.recorder(uptime: uptime)
  recording.sender.answer = .later("unavailable")
  recorder.start()
  await recorder.settle()
  uptime.now += 29
  uptime.step = 1
  await recorder.tickNow()
  #expect(recording.sender.sent.count == 1, "the tick began inside the backoff")
  await recorder.tickNow()
  #expect(recording.sender.sent.count == 2)
}

@Test(.ownFolder) func aBatchVigilCannotTakeNowWaitsItsBackoffAndIsSentAgainWhole() async throws {
  let recording = Recording()
  let recorder = try recording.recorder()
  recording.sender.answer = .later("unavailable")
  recorder.start()
  await recorder.tickNow()
  await recorder.tickNow()
  #expect(recording.sender.sent.count == 1, "no send inside the backoff")
  recording.sender.answer = storedAtOne
  recording.clock.now += 31
  await recorder.tickNow()
  let sent = recording.sender.sent
  #expect(sent.count == 2)
  #expect(sent.first == sent.last)
}

@Test(.ownFolder) func aFailureStreakIsSaidOnceAndTheNextStreakAgain() async throws {
  let recording = Recording()
  let recorder = try recording.recorder()
  recording.sender.answer = .later("http 503: UNAVAILABLE: ingest is behind")
  recorder.start()
  await recorder.tickNow()
  recording.clock.now += 31
  await recorder.tickNow()
  #expect(recording.sender.sent.count == 2)
  #expect(
    recording.said.lines == [
      "vigil could not send, will retry: http 503: UNAVAILABLE: ingest is behind"
    ])
  recording.sender.answer = storedAtOne
  recording.clock.now += 61
  await recorder.tickNow()
  #expect(recording.said.lines.count == 1)
  recorder.log(.info, "nav home", site: site)
  recording.sender.answer = .later("http 502")
  await recorder.tickNow()
  #expect(recording.said.lines.last == "vigil could not send, will retry: http 502")
  #expect(recording.said.lines.count == 2)
}

/// A 400 says the batch will never be stored: it is deleted, and a line says why.
/// A refused batch is deleted, said in a warn line once a launch for each reason.
@Test(.ownFolder) func aRefusedBatchIsDeletedAndSaysSo() async throws {
  let recording = Recording()
  let recorder = try recording.recorder()
  recorder.start()
  recorder.log(.info, "nav login", site: site)
  await recorder.settle()
  recording.sender.answer = .refused(
    "records[0].line.at is past what a timestamp holds")
  await recorder.tickNow()
  recording.sender.answer = storedAtOne
  await recorder.tickNow()
  // a batch of lines, refused for another reason
  recorder.log(.info, "nav home", site: site)
  await recorder.settle()
  recording.sender.answer = .refused("the body is not a batch")
  await recorder.tickNow()
  recording.sender.answer = storedAtOne
  await recorder.tickNow()
  let sent = recording.sender.sent
  #expect(sent.count == 5)
  let refusals = sent.flatMap(\.logs).filter { $0.severity == .warn }.map(\.message)
  #expect(
    refusals == [
      "vigil.send status=refused reason=records[0].line.at is past what a timestamp holds",
      "vigil.send status=refused reason=the body is not a batch",
    ])
}

/// The lines a killed launch left that would make a batch past the cap are dropped and said, as a seal's are.
@Test(.ownFolder) func linesAKilledLaunchLeftPastTheCapAreSaid() async throws {
  let dir = try temporaryDirectory()
  let killed = LogQueue(dir: dir)
  _ = try killed.open(launch: launch("2.1"))
  for _ in 0..<3 {
    _ = try killed.append(line(String(repeating: "x", count: 2_000)))
  }
  let recording = Recording()
  let recorder = try recording.recorder(dir: dir, cap: 4_000)
  recorder.start()
  await recorder.tickNow()
  #expect(
    recording.sender.sent.flatMap(\.messages) == ["vigil.queue status=too_large dropped_lines=3"])
}

/// A stopped recorder cancels its timer: left, it would wake the queue every tick for the life of the process, its
/// handler holding the recorder.
@Test(.ownFolder) func aStoppedRecorderCancelsItsTimer() async throws {
  let recording = Recording()
  let sender = HeldSender()
  weak var gone: Recorder?
  do {
    let recorder = try recording.recorder(heldBy: sender)
    recorder.start()
    // stopped while a send is under way, which `settle` then waits for: no Task holds the recorder after it
    let ask = try await sender.next()
    recorder.stop(CocoaError(.fileWriteOutOfSpace))
    await recorder.settleWrites()
    ask.answer(storedAtOne)
    await recorder.settle()
    gone = recorder
  }
  #expect(gone == nil, "the stopped recorder's timer still holds it")
}

/// A launch vigil refuses every batch of sends its refusal's line once: said at every refusal, the line's own batch
/// would be refused in turn, and sent again at every tick.
@Test(.ownFolder) func aLaunchVigilRefusesStopsSending() async throws {
  let recording = Recording()
  let recorder = try recording.recorder()
  recording.sender.answer = .refused("release is required")
  recorder.start()
  await recorder.settle()
  for _ in 0..<4 {
    await recorder.tickNow()
  }
  #expect(recording.sender.sent.count == 2, "the start's batch, then its refusal's line")
}

/// A sealed file without a field the API requires (an older SDK's) is answered as vigil would answer it: deleted
/// unsent, and a line says so.
@Test(.ownFolder) func aSealedFileThatHoldsNoBatchIsDeletedUnsentAndSaysSo() async throws {
  let dir = try temporaryDirectory()
  try Data(#"{"batchID":"0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b"}"#.utf8).write(
    to: dir.appending(path: "0000000000001-0001-1-0-0-0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b.batch"))
  let recording = Recording()
  let recorder = try recording.recorder(dir: dir)
  recorder.start()
  // the file is met after the settings call, and its line goes with the tick after that
  await recorder.settle()
  await recorder.tickNow()
  let sent = recording.sender.sent
  #expect(sent.map(\.launchStart) == [true, false])
  #expect(
    sent.last?.messages == [
      "vigil.send status=refused reason=the file holds no batch this SDK reads"
    ])
  #expect(try LogQueue(dir: dir).batches() == [])
}

@Test(.ownFolder) func aDiskFailureStopsTheRecorderAndNothingThrows() async throws {
  let file = try temporaryDirectory().appending(path: "not-a-directory")
  try Data().write(to: file)
  let recording = Recording()
  let broken = try recording.recorder(dir: file)
  broken.start()
  broken.log(.info, "nav login", site: site)
  await broken.tickNow()
  #expect(recording.sender.sent.isEmpty)
  #expect(recording.said.lines.count == 1)
  #expect(recording.said.lines.first?.hasPrefix("vigil stopped recording: ") == true)
  #expect(
    recording.said.lines.first?.contains("not-a-directory") == true,
    "the line carries the disk's error")
}

@Test(.ownFolder) func aStartWhoseDirectoryCannotBeMadeNamesTheInstallInMemoryAndStopsRecording()
  async
  throws
{
  let file = try temporaryDirectory().appending(path: "not-a-directory")
  try Data().write(to: file)
  let recording = Recording()
  let started = recording.open(file, version: "2.2")
  #expect(UUID(uuidString: started.installID) != nil)
  started.log(.info, "nav login", site: site)
  await started.tickNow()
  #expect(recording.sender.sent.isEmpty)
  #expect(recording.said.lines.count == 1)
  #expect(recording.said.lines.first?.hasPrefix("vigil stopped recording: ") == true)
}

@Test(.ownFolder) func aStartKeepsTheInstallIDForTheNextLaunchAndSendsUnderIt() async throws {
  let dir = try temporaryDirectory().appending(path: "vigil")
  let recording = Recording()
  let first = recording.open(dir, version: "2.1")
  first.log(.info, "nav login", site: site)
  await first.tickNow()
  let second = recording.open(dir, version: "2.2")
  await second.tickNow()
  #expect(UUID(uuidString: first.installID) != nil)
  #expect(first.installID == first.installID.lowercased())
  #expect(second.installID == first.installID)
  #expect(
    Set(recording.sender.sent.map(\.launch.installID)) == [
      first.installID
    ])
  // the first launch has no settings yet and sends no line of itself; the second samples by vigil's answer
  #expect(recording.sender.sent.map(\.launchStart) == [true])
  // each release asks once
  #expect(recording.sender.asked.map(\.version) == ["2.1", "2.2"])
  #expect(recording.said.lines == [])
}

/// The install id must not come back on another phone from a backup.
@Test(.ownFolder) func aStartLeavesItsDirectoryOutOfBackups() throws {
  let dir = try temporaryDirectory().appending(path: "vigil")
  _ = Recording().open(dir, version: "2.2")
  #expect(
    try URL(filePath: dir.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
      .isExcludedFromBackup == true)
}

/// The directory is there and the install id in it cannot be read: the launch is a new install under a new id, which
/// the next launch reads, and a line says so.
@Test(.ownFolder) func aStartThatCannotReadItsInstallIDIsANewInstallAndSaysSo() async throws {
  for written in ["a directory", "no uuid"] {
    let dir = try temporaryDirectory().appending(path: "vigil")
    let id = dir.appending(path: "install_id")
    if written == "a directory" {
      try FileManager.default.createDirectory(
        at: id.appending(path: "inside"), withIntermediateDirectories: true)
    } else {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try Data("install-1".utf8).write(to: id)
    }
    let recording = Recording()
    let started = recording.open(dir, version: "2.2")
    #expect(UUID(uuidString: started.installID) != nil, "\(written)")
    // a new install has no settings: its line goes as the context of its first problem
    started.log(.error, "cart.load_fail", site: site)
    await started.tickNow()
    #expect(
      recording.sender.sent.map(\.messages) == [
        ["vigil.install status=unreadable_id action=new_install", "cart.load_fail"]
      ],
      "\(written)")
    #expect(recording.said.lines == [], "\(written)")
    #expect(recording.open(dir, version: "2.3").installID == started.installID, "\(written)")
  }
}

/// No other work of the recorder's seals a line under a batch's share, so one that arrives was sent by the timer, and a
/// second by its repeat.
@Test(.ownFolder) func theTimerSendsWhatWasLoggedSinceItsLastTick() async throws {
  let sender = HeldSender()
  let recorder = try Recording().recorder(tickInterval: 0.05, heldBy: sender)
  recorder.start()
  try await sender.next().answer(storedAtOne)
  let start = try await sender.next()
  #expect(start.batch?.messages == [])
  start.answer(storedAtOne)
  for message in ["nav login", "nav home"] {
    recorder.log(.info, message, site: site)
    let sent = try await sender.next()
    #expect(sent.batch?.messages == [message])
    sent.answer(storedAtOne)
  }
}

/// An app that crashes at start, before the first 30 s tick, still sends its launch: the start batch goes at once,
/// and so does a MetricKit payload the moment it is queued.
@Test(.ownFolder) func theStartAndAPayloadAreSentWithoutWaitingForTheTick() async throws {
  let recording = Recording()
  let recorder = try recording.recorder()
  recorder.start()
  await recorder.settle()
  #expect(recording.sender.sent.map(\.launchStart) == [true])
  recorder.report(diagnostics: [Data(#"{"crashDiagnostics":[]}"#.utf8)])
  await recorder.settle()
  #expect(recording.sender.sent.map(\.payloads) == [[], [#"{"crashDiagnostics":[]}"#]])
}
