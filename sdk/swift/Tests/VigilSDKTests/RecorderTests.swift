import Foundation
import Synchronization
import Testing
import VigilWire

@testable import VigilSDK

/// A test that ends while a recorder of its own sends, its timer running: the folder stands until the recorder has
/// stopped, and the answer that comes after writes nothing.
@Test(arguments: [false, true]) func aTestsFolderGoesOnceItsRecordersHaveEnded(isFailing: Bool)
  async throws
{
  let sender = HeldSender()
  let made = Mutex<(recorder: Recorder, folder: URL, start: HeldSender.Held)?>(nil)
  let said = Said()
  // whether the folder stood for as long as the stop took, which its line, said on the recorder's queue, draws out: a
  // folder deleted before the stop, or without waiting for its end, is gone within it
  let stoodThroughTheStop = Mutex<Bool?>(nil)
  let test = try #require(Test.current)
  do {
    try await OwnFolder().provideScope(for: test, testCase: Test.Case.current) {
      let folder = try #require(OwnFolder.current).folder
      let stands: @Sendable () -> Bool = { FileManager.default.fileExists(atPath: folder.path) }
      let recorder = endedBeforeItsFolderGoes(
        Recorder(
          dir: try temporaryDirectory(), launch: launch("2.2"), sender: sender,
          now: { Date(timeIntervalSince1970: 1000) }, elapsedMs: { 0 },
          say: { line in
            let end = ContinuousClock.now + .milliseconds(500)
            while stands(), ContinuousClock.now < end { Thread.sleep(forTimeInterval: 0.005) }
            stoodThroughTheStop.withLock { $0 = stands() }
            said.append(line)
          },
          tickInterval: 0.05))
      recorder.start()
      let start = try await sender.next()
      made.withLock { $0 = (recorder, folder, start) }
      if isFailing { throw CocoaError(.featureUnsupported) }
    }
    #expect(!isFailing)
  } catch let error as CocoaError where error.code == .featureUnsupported {
    #expect(isFailing)
  }
  let (recorder, folder, start) = try #require(made.withLock { $0 })
  #expect(!FileManager.default.fileExists(atPath: folder.path))
  start.answer(.stored)
  await recorder.settle()
  #expect(!FileManager.default.fileExists(atPath: folder.path), "the answer made the folder again")
  // the stop at the test's end alone: a recorder still at work would have said that its folder is gone
  #expect(said.lines == ["vigil stopped recording: the test ended"])
  let stood = stoodThroughTheStop.withLock { $0 }
  #expect(stood == true, "the folder went before the recorder had stopped")
  #expect(sender.count == 1)
}

/// What a tick finds is one batch, under the launch that recorded it, and a stored batch is deleted.
@Test(.ownFolder) func aTicksRecordsAreOneBatchWithTheLaunchAndAStoredBatchIsDeleted() async throws
{
  let dir = try temporaryDirectory()
  let device = Device()
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  recorder.begin("checkout").end()
  recorder.log(.error, "card declined", attributes: ["cart": "3"], site: site)
  await recorder.tickNow()
  let sent = device.sent
  #expect(sent.map(\.launchStart) == [true, false])
  #expect(sent.map(\.records.count) == [0, 2])
  #expect(sent.allSatisfy { $0.launch == launch("2.2") })
  #expect(sent.errors.map(\.attributes) == [[API.Attribute(key: "cart", value: "3")]])
  #expect(sent.errors.map(\.at) == [device.clock.now])
  #expect(try batchNames(in: dir) == [])
  await recorder.tickNow()
  #expect(device.sent.count == 2)
}

/// An app that crashes at start, before the first tick, still sends its launch: the start's batch goes at once.
@Test(.ownFolder) func aLaunchsFirstBatchIsItsStartAndGoesAtOnce() async throws {
  let device = Device()
  let recorder = try device.recorder()
  recorder.start()
  await recorder.settle()
  #expect(device.sent.map(\.launchStart) == [true])
  #expect(device.sent.map(\.records) == [[]])
}

/// An error or a fatal is sent once a launch for each site (file, function and line), at the tick after it with the times
/// the site came until then; an info or a warn is none.
@Test(.ownFolder) func aSiteLoggedManyTimesInOneLaunchIsOneErrorWithItsCount() async throws {
  let device = Device()
  let recorder = try device.recorder()
  recorder.start()
  for n in 0..<3 { recorder.log(.error, "order \(n) failed", site: site(12)) }
  recorder.log(.fatal, "no profile", site: site(30))
  recorder.log(.warn, "slow", site: site(30))
  await recorder.tickNow()
  let errors = device.sent.errors
  #expect(errors.map(\.message) == ["order 0 failed", "no profile"])
  #expect(errors.map(\.severity) == [.error, .fatal])
  #expect(errors.map(\.site) == [.swift(site(12)), .swift(site(30))])
  #expect(errors.map(\.count) == [3, 1])
  recorder.log(.error, "order 3 failed", site: site(12))
  await recorder.tickNow()
  #expect(device.sent.errors.count == 2, "sent once a launch")
}

/// An error takes the trace and the span of the operation begun last and not yet ended, and none where none runs.
@Test(.ownFolder) func anErrorIsInTheTraceOfTheOperationThatRuns() async throws {
  let device = Device()
  let recorder = try device.recorder()
  recorder.start()
  recorder.log(.error, "before", site: site(1))
  let outer = recorder.begin("checkout")
  let inner = recorder.begin("coupon")
  recorder.log(.error, "in coupon", site: site(2))
  inner.end()
  recorder.log(.error, "in checkout", site: site(3))
  outer.end()
  recorder.log(.error, "after", site: site(4))
  await recorder.tickNow()
  let traces = device.sent.errors.map { error in
    error.traceID.map { "00-\($0)-\(error.spanID ?? "")-01" }
  }
  #expect(traces == [nil, inner.traceparent, outer.traceparent, nil])
}

/// A launch killed before its tick leaves its errors: the next launch sends them, under the launch that logged them.
@Test(.ownFolder) func anErrorIsSentWhenTheProcessIsKilled() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let killed = try device.recorder(dir: dir, version: "2.1")
  killed.start()
  killed.log(.error, "no profile", site: site)
  await killed.settle()
  #expect(device.sent.errors == [])
  let next = try device.recorder(dir: dir, version: "2.2")
  next.start()
  await next.settle()
  #expect(device.sent.errors.map(\.message) == ["no profile"])
  #expect(device.sent.withRecords.map(\.launch.version) == ["2.1"])
}

/// vigil cuts a message past the most, so a longer one is cut here, where it is written, and says how much went: the
/// line's and its error's.
@Test(.ownFolder) func aLongMessageIsCutByItsBytes() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  recorder.log(.error, String(repeating: "購", count: 30_000), site: site)
  await recorder.tickNow()
  let cut = String(repeating: "購", count: 21_841) + "+24477_bytes"
  #expect(device.sent.errors.map(\.message) == [cut])
  #expect(try kept(in: dir) == [cut])
}

/// What the app asks of the recorder is written in the order it was asked, however much is asked at once.
@Test(.ownFolder) func whatIsAskedIsWrittenInTheOrderItWasAsked() async throws {
  let dir = try temporaryDirectory()
  let recorder = try Device().recorder(dir: dir)
  recorder.start()
  for n in 0..<300 { recorder.log(.info, "line \(n)", site: site) }
  await recorder.settle()
  #expect(try kept(in: dir) == (0..<300).map { "line \($0)" })
}

/// A batch is sealed as its records are as many as vigil keeps, or a megabyte, without waiting for the tick.
@Test(.ownFolder) func aFullBatchIsSealedWithoutWaitingForTheTick() async throws {
  let dir = try temporaryDirectory()
  let recorder = try Device().recorder(
    dir: dir, sender: FakeSender { _ in .later("offline") })
  recorder.start()
  for _ in 0..<100 { recorder.begin("checkout").end() }
  await recorder.settle()
  // the first is the start of the launch, alone
  let counts = { try sealed(in: dir).map(\.records.count) }
  let first = try counts()
  #expect(first == [0, 100])
  // of the widest that JSON writes a byte, six
  let wide = String(repeating: "\u{1}", count: maxMessageBytes)
  recorder.log(.error, wide, site: site(1))
  await recorder.settle()
  let second = try counts()
  #expect(second == [0, 100])
  // with the line before it, which is as wide
  recorder.log(.error, wide, site: site(2))
  await recorder.settle()
  let third = try counts()
  #expect(third.count == 3, "\(third)")
}

/// Each MetricKit payload is sent as Apple wrote it, a batch of its own under the launch that received it, and at once.
@Test(.ownFolder) func aMetricKitPayloadIsSentUnchangedInABatchOfItsOwn() async throws {
  let device = Device()
  let recorder = try device.recorder()
  recorder.start()
  let crash = #"{"crashDiagnostics":[{"version":"1.0.0"}],  "timeStampEnd":"2026-11-14 23:59:00"}"#
  let hang = #"{"hangDiagnostics":[{}]}"#
  recorder.report(
    diagnostics: [crash, hang].map {
      DiagnosticPayload(json: Data($0.utf8), end: device.clock.now)
    })
  await recorder.settle()
  let sent = device.sent.withRecords
  #expect(sent.map(\.records.count) == [1, 1])
  #expect(sent.diagnostics.map(\.diagnostic.payloadJSON) == [crash, hang])
  #expect(Set(sent.map(\.batchID)).count == 2, "each batch its own id")
}

/// Two MetricKit payloads handed over at once, each under a batch's limit and together past it, both arrive: the queue an
/// app runs with holds several batches.
@Test(.ownFolder) func payloadsPastABatchsLimitTogetherAllArrive() async throws {
  let device = Device()
  // an app's limits, each a sixteenth, as reading megabytes back takes a test long
  let limits = BatchQueue.Limits(
    batch: batchLimitBytes / 16, queue: BatchQueue.queueLimitBytes / 16)
  let recorder = try device.recorder(limits: limits)
  recorder.start()
  let payloads = ["crash", "hang"].map {
    $0 + String(repeating: "x", count: limits.batch * 3 / 5)
  }
  recorder.report(
    diagnostics: payloads.map { DiagnosticPayload(json: Data($0.utf8), end: device.clock.now) })
  await recorder.settle()
  await recorder.tickNow()
  // compared outside the macro, which would print megabytes
  let arrived = device.sent.diagnostics.map(\.diagnostic.payloadJSON)
  let haveAllArrived = arrived == payloads
  #expect(haveAllArrived, "\(arrived.map(\.utf8.count)) bytes arrived")
  #expect(device.sent.dropped == [])
}

/// An operation ends once: called again and again while the disk is slow, `end` gives the writing thread one piece of work,
/// as an end is outside the bound of the calls that wait. Each piece reads the monotonic clock once as it is made, and
/// nothing else does while that thread is held, so the readings count them.
@Test(.ownFolder) func anOperationEndedManyTimesGivesTheWritingThreadOnePieceOfWork() async throws {
  let device = Device()
  let readings = Mutex(0)
  let recorder = try device.recorder(elapsedMs: {
    readings.withLock { $0 += 1 }
    return 0
  })
  recorder.start()
  let operation = recorder.begin("checkout")
  await recorder.settle()
  var pieces = 0
  recorder.whileHeld {
    let before = readings.withLock { $0 }
    for n in 0..<1_000 { operation.end(.failed(AnyWord(word: "end \(n)"))) }
    pieces = readings.withLock { $0 } - before
  }
  #expect(pieces == 1, "the pieces of work that 1,000 ends gave")
  await recorder.tickNow()
  #expect(device.sent.operations.map(\.word) == ["end 0"])
}

@Test(.ownFolder) func theWaitBetweenSendsDoublesFrom30SecondsUpTo30Minutes() async throws {
  let device = Device()
  let recorder = try device.recorder()
  device.sender.answer = .later("unavailable")
  recorder.start()
  await recorder.tickNow()
  var sends = 1
  for wait in [30.0, 60, 120, 240, 480, 960, 1800, 1800] {
    device.clock.now += wait - 1
    await recorder.tickNow()
    #expect(device.sent.count == sends, "sent \(wait - 1) s after failure \(sends)")
    device.clock.now += 1
    await recorder.tickNow()
    sends += 1
    #expect(device.sent.count == sends, "not sent \(wait) s after failure \(sends - 1)")
  }
}

/// The wait after a failed send is measured by the monotonic clock: the device's date set right, a day back or a day on,
/// neither holds a send up nor sends sooner.
@Test(.ownFolder) func theWaitAfterAFailedSendIsNotMeasuredByTheDevicesDate() async throws {
  let day: TimeInterval = 24 * 60 * 60
  for step in [-day, day] {
    let device = Device()
    let uptime = Clock()
    let recorder = try device.recorder(elapsedMs: { milliseconds(uptime.now) })
    device.sender.answer = .later("unavailable")
    recorder.start()
    await recorder.settle()
    device.clock.now += step
    uptime.now += 29
    await recorder.tickNow()
    #expect(device.sent.count == 1, "29 s after the failure, the date \(step) s off")
    uptime.now += 1
    await recorder.tickNow()
    #expect(device.sent.count == 2, "30 s after the failure, the date \(step) s off")
  }
}

/// `sentAt` is the device's clock as each call is made, not as the batch was sealed or tried before: vigil sets every time
/// in the batch right by it, so a clock set right between two tries is told as it is at the second.
@Test(.ownFolder) func eachTryTellsTheClockAsTheCallIsMade() async throws {
  let device = Device()
  let uptime = Clock()
  let recorder = try device.recorder(elapsedMs: { milliseconds(uptime.now) })
  device.sender.answer = .later("offline")
  recorder.start()
  await recorder.settle()
  let first = device.clock.now
  // set back two hours, half a minute on
  device.clock.now -= 7_200
  uptime.now += 30
  device.sender.answer = .stored
  await recorder.tickNow()
  #expect(device.sent.map(\.sentAt) == [first, first - 7_200])
  #expect(Set(device.sent.map(\.batchID)).count == 1)
}

/// A device that sleeps through the whole wait as a send fails sends no later batch before the one that failed: the next
/// call is the next tick's, and is the first batch's.
@Test(.ownFolder) func aSendThatFailedIsFollowedByNoCallUntilTheNextTick() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  device.sender.answer = .later("offline")
  let before = try device.recorder(dir: dir, version: "2.1")
  before.start()
  before.begin("checkout").end()
  await before.tickNow()
  device.sender.forget()
  let uptimeMs = Mutex<Int64>(0)
  // 30 s pass between two readings, the whole of the first wait
  let recorder = try device.recorder(
    dir: dir, version: "2.2",
    elapsedMs: {
      uptimeMs.withLock {
        $0 += 30_000
        return $0
      }
    })
  recorder.start()
  await recorder.settle()
  #expect(device.sent.count == 1, "the calls before the next tick")
  device.sender.answer = .stored
  await recorder.tickNow()
  let sent = device.sent
  #expect(sent.map(\.launch.version) == ["2.1", "2.1", "2.1", "2.2"])
  #expect(sent.map(\.launchStart) == [true, true, false, true])
}

/// A time to wait that vigil names is the wait, shorter or longer than the backoff, which is 30 s here, and never longer than
/// the longest backoff.
@Test(.ownFolder, arguments: [(20, 20), (40, 40), (604_800, 1_800), (Int.max, 1_800)])
func theWaitThatVigilNamesIsTheWait(named: Int, waited: Int) async throws {
  let device = Device()
  device.sender.answer = .later("http 429", after: .seconds(named))
  let recorder = try device.recorder()
  recorder.start()
  await recorder.settle()
  device.clock.now += Double(waited) - 0.001
  await recorder.tickNow()
  #expect(device.sent.count == 1, "not before the \(waited) s")
  device.clock.now += 0.001
  await recorder.tickNow()
  #expect(device.sent.count == 2, "after the \(waited) s")
}

/// Thirty small batches queued while the device was offline, and a vigil that takes twenty and has the 21st wait a second:
/// all arrive, in order, soon after that second and with no tick, as the wait of a second is no backoff of half a minute.
@Test(.ownFolder, .timeLimit(.minutes(10)))
func aQueueThatIsToldToWaitASecondArrivesSoonAfterItInOrder() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  device.sender.answer = .later("offline")
  let offline = try device.recorder(dir: dir, version: "2.1")
  offline.start()
  for n in 1...29 {
    offline.begin("operation \(n)").end()
    await offline.tickNow()
  }
  #expect(try batchNames(in: dir).count == 30)

  let (arrivals, arrived) = AsyncStream.makeStream(of: API.SendBatch.Input.self)
  let calls = Mutex(0)
  // the 21st call alone is told to wait
  let sender = FakeSender { batch in
    let call = calls.withLock {
      $0 += 1
      return $0
    }
    if call == 21 { return .later("http 429: too many", after: .seconds(1)) }
    arrived.yield(batch)
    return .stored
  }
  let began = ContinuousClock.now
  // the real clock, as the wait is a real one
  let recorder = try device.recorder(
    dir: dir, version: "2.2", sender: sender,
    elapsedMs: { Int64((ContinuousClock.now - began) / .milliseconds(1)) })
  recorder.start()
  // the thirty, and the start of the launch that sends them
  var all: [API.SendBatch.Input] = []
  for await batch in arrivals {
    all.append(batch)
    if all.count == 31 { break }
  }
  let took = ContinuousClock.now - began
  #expect(took >= .seconds(1))
  #expect(took < .seconds(15), "half a minute is the tick's and the backoff's")
  #expect(all.operations.map(\.name) == (1...29).map { "operation \($0)" })
  #expect(all.first?.launch.version == "2.1")
  #expect(all.last?.launch.version == "2.2")
  #expect(sender.sent.count == 32, "one call was told to wait")
}

/// A stored batch ends a streak of failures, though more wait behind it: the next failure's wait is the first again.
@Test(.ownFolder) func theBackoffBeginsAnewAfterAStoredBatch() async throws {
  let device = Device()
  let calls = Mutex(0)
  let sender = FakeSender { _ in
    let call = calls.withLock {
      $0 += 1
      return $0
    }
    // the start's three failures, then its answer, and the operation's failure right after, as the queue was not empty
    return [4, 6].contains(call) ? .stored : .later("offline")
  }
  let recorder = try device.recorder(sender: sender)
  recorder.start()
  recorder.begin("checkout").end()
  await recorder.settle()
  for wait in [30.0, 60, 120] {
    device.clock.now += wait
    await recorder.tickNow()
  }
  #expect(sender.sent.count == 5)
  device.clock.now += 30
  await recorder.tickNow()
  #expect(sender.sent.count == 6, "30 s after the first failure of the streak")
  #expect(sender.sent.last?.records.operations.count == 1)
}

@Test(.ownFolder) func aBatchVigilCannotTakeNowWaitsItsBackoffAndIsSentAgainWhole() async throws {
  let device = Device()
  let recorder = try device.recorder()
  device.sender.answer = .later("unavailable")
  recorder.start()
  await recorder.tickNow()
  await recorder.tickNow()
  #expect(device.sent.count == 1, "no send inside the backoff")
  device.sender.answer = .stored
  device.clock.now += 31
  await recorder.tickNow()
  var sent = device.sent
  #expect(sent.count == 2)
  sent[1].sentAt = sent[0].sentAt
  #expect(sent[0] == sent[1])
}

@Test(.ownFolder) func aFailureStreakIsSaidOnceAndTheNextStreakAgain() async throws {
  let device = Device()
  let recorder = try device.recorder()
  device.sender.answer = .later("http 503: UNAVAILABLE: ingest is behind")
  recorder.start()
  await recorder.tickNow()
  device.clock.now += 31
  await recorder.tickNow()
  #expect(device.sent.count == 2)
  #expect(
    device.said.lines == [
      "vigil could not send, will retry: http 503: UNAVAILABLE: ingest is behind"
    ])
  device.sender.answer = .stored
  device.clock.now += 61
  await recorder.tickNow()
  #expect(device.said.lines.count == 1)
  recorder.begin("checkout").end()
  device.sender.answer = .later("http 502")
  await recorder.tickNow()
  #expect(device.said.lines.last == "vigil could not send, will retry: http 502")
  #expect(device.said.lines.count == 2)
}

/// A refused batch is deleted, said in a line on the device once a launch for each reason, and the ones after it are sent.
@Test(.ownFolder) func aRefusedBatchIsDeletedAndSaysSo() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  device.sender.answer = .refused("release is required")
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  await recorder.settle()
  recorder.begin("checkout").end()
  await recorder.tickNow()
  device.sender.answer = .refused("the body is not a batch")
  recorder.begin("sync").end()
  await recorder.tickNow()
  #expect(device.sent.count == 3, "each sent once")
  #expect(try batchNames(in: dir) == [])
  #expect(
    try kept(in: dir)
      == ["release is required", "the body is not a batch"].map {
        "vigil.send status=refused reason=\($0)"
      })
  for _ in 0..<4 { await recorder.tickNow() }
  #expect(device.sent.count == 3, "nothing is sent of a refusal")
}

/// A stopped recorder cancels its timer: left, it would wake the queue every tick for the life of the process, its
/// handler holding the recorder.
@Test(.ownFolder, .timeLimit(.minutes(10))) func aStoppedRecorderCancelsItsTimer() async throws {
  let device = Device()
  let sender = HeldSender()
  let (timer, end) = AsyncStream.makeStream(of: Void.self)
  weak var gone: Recorder?
  do {
    let recorder = try device.recorder(sender: sender, whenTimerIsCancelled: { end.finish() })
    recorder.start()
    // stopped while a send is under way, which `settle` then waits for: no Task holds the recorder after it
    let start = try await sender.next()
    recorder.stop(CocoaError(.fileWriteOutOfSpace))
    await recorder.settleWrites()
    start.answer(.stored)
    await recorder.settle()
    gone = recorder
  }
  for await _ in timer {}
  #expect(gone == nil, "the stopped recorder's timer still holds it")
}

/// A recorder that stops while a failure's wait lasts cancels that wait's timer too, which holds it for as long.
@Test(.ownFolder, .timeLimit(.minutes(10))) func aStoppedRecorderCancelsTheWaitAfterAFailure()
  async throws
{
  let device = Device()
  device.sender.answer = .later("offline")
  let (timers, end) = AsyncStream.makeStream(of: Void.self)
  weak var gone: Recorder?
  do {
    let recorder = try device.recorder(whenTimerIsCancelled: { end.yield() })
    recorder.start()
    await recorder.settle()
    recorder.stop(CocoaError(.fileWriteOutOfSpace))
    await recorder.settleWrites()
    gone = recorder
  }
  // the tick's and the wait's
  var cancelled = 0
  for await _ in timers {
    cancelled += 1
    if cancelled == 2 { break }
  }
  #expect(gone == nil, "a timer still holds the stopped recorder")
}

@Test(.ownFolder) func aDiskFailureStopsTheRecorderAndNothingThrows() async throws {
  let file = try temporaryDirectory().appending(path: "not-a-directory")
  try Data().write(to: file)
  let device = Device()
  let broken = try device.recorder(dir: file)
  broken.start()
  broken.log(.info, "nav login", site: site)
  await broken.tickNow()
  #expect(device.sent.isEmpty)
  #expect(device.said.lines.count == 1)
  #expect(device.said.lines.first?.hasPrefix("vigil stopped recording: ") == true)
  #expect(
    device.said.lines.first?.contains("not-a-directory") == true,
    "the line carries the disk's error")
}

@Test(.ownFolder) func aStartWhoseDirectoryCannotBeMadeNamesTheInstallInMemoryAndStopsRecording()
  async
  throws
{
  let file = try temporaryDirectory().appending(path: "not-a-directory")
  try Data().write(to: file)
  let device = Device()
  let started = device.open(file, version: "2.2")
  #expect(UUID(uuidString: started.installID) != nil)
  started.log(.info, "nav login", site: site)
  await started.tickNow()
  #expect(device.sent.isEmpty)
  #expect(device.said.lines.count == 1)
  #expect(device.said.lines.first?.hasPrefix("vigil stopped recording: ") == true)
}

@Test(.ownFolder) func aStartKeepsTheInstallIDForTheNextLaunchAndSendsUnderIt() async throws {
  let dir = try temporaryDirectory().appending(path: "vigil")
  let device = Device()
  let first = device.open(dir, version: "2.1")
  first.log(.info, "nav login", site: site)
  await first.tickNow()
  let second = device.open(dir, version: "2.2")
  await second.tickNow()
  #expect(UUID(uuidString: first.installID) != nil)
  #expect(first.installID == first.installID.lowercased())
  #expect(second.installID == first.installID)
  #expect(
    Set(device.sent.map(\.launch.installID)) == [
      first.installID
    ])
  #expect(device.sent.map(\.launch.version) == ["2.1", "2.2"])
  #expect(device.said.lines == [])
}

/// The install id must not come back on another phone from a backup.
@Test(.ownFolder) func aStartLeavesItsDirectoryOutOfBackups() throws {
  let dir = try temporaryDirectory().appending(path: "vigil")
  _ = Device().open(dir, version: "2.2")
  #expect(
    try URL(filePath: dir.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
      .isExcludedFromBackup == true)
}

/// The directory is there and what stands for the install id in it is none, a lowercase UUID as the SDK writes and vigil
/// takes: the launch is a new install under a new id, which the next launch reads, and a line says so.
@Test(.ownFolder) func aStartThatCannotReadItsInstallIDIsANewInstallAndSaysSo() async throws {
  for written in ["a directory", "install-1", installA.uppercased()] {
    let dir = try temporaryDirectory().appending(path: "vigil")
    let id = dir.appending(path: "install_id")
    if written == "a directory" {
      try FileManager.default.createDirectory(
        at: id.appending(path: "inside"), withIntermediateDirectories: true)
    } else {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try Data(written.utf8).write(to: id)
    }
    let device = Device()
    let started = device.open(dir, version: "2.2")
    #expect(UUID(uuidString: started.installID) != nil, "\(written)")
    await started.settle()
    #expect(
      try kept(in: dir) == ["vigil.install status=unreadable_id action=new_install"], "\(written)")
    #expect(device.said.lines == [], "\(written)")
    #expect(device.open(dir, version: "2.3").installID == started.installID, "\(written)")
  }
}

/// An `install_id` longer than an id holds none, which its size says: it is replaced and not read, as one of any length would
/// be held whole in the app's memory. This one lets nobody read it, so a launch that tried would record nothing.
@Test(.ownFolder) func anInstallIDFileLongerThanAnIDIsReplacedUnread() async throws {
  let dir = try temporaryDirectory()
  let file = dir.appending(path: "install_id")
  try Data((installA + "\n").utf8).write(to: file)
  try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
  let device = Device()
  let started = device.open(dir, version: "2.2")
  await started.settle()
  #expect(device.said.lines == [])
  #expect(try kept(in: dir) == ["vigil.install status=unreadable_id action=new_install"])
  #expect(try String(contentsOf: file, encoding: .utf8) == started.installID)
}

/// An `install_id` that holds a good id and does not read now (iOS keeps a file closed until the first unlock after a
/// restart, a disk answers an error) stays: the launch records nothing and says so, and the next that reads it is of the
/// same install.
@Test(.ownFolder) func anInstallIDThatCannotBeReadNowStaysAndTheLaunchRecordsNothing() async throws
{
  let dir = try temporaryDirectory().appending(path: "vigil")
  let device = Device()
  let first = device.open(dir, version: "2.1")
  await first.tickNow()
  let kept = first.installID
  let file = dir.appending(path: "install_id").path
  try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file)
  let closed = device.open(dir, version: "2.2")
  closed.log(.info, "nav login", site: site)
  await closed.tickNow()
  #expect(device.said.lines.count == 1)
  #expect(device.said.lines.first?.hasPrefix("vigil stopped recording: ") == true)
  #expect(device.sent.map(\.launch.version) == ["2.1"], "the closed launch sends nothing")
  try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
  #expect(try String(contentsOfFile: file, encoding: .utf8) == kept)
  #expect(device.open(dir, version: "2.3").installID == kept)
}

/// Nothing else sends an operation that ends, so one that arrives was sent by the timer, and a second by its repeat.
@Test(.ownFolder) func theTimerSendsWhatWasRecordedSinceItsLastTick() async throws {
  let sender = HeldSender()
  let recorder = try Device().recorder(tickInterval: 0.05, sender: sender)
  recorder.start()
  try await sender.next().answer(.stored)
  for name in ["checkout", "sync"] {
    recorder.begin(name).end()
    let sent = try await sender.next()
    #expect(sent.batch.records.operations.map(\.name) == [name])
    sent.answer(.stored)
  }
}

/// What the SDK holds in memory is one batch and no more, however many wait: a queue of many megabytes, which a trim
/// throws half of away and a vigil that answers takes the rest of, one after the other. In a process of its own, whose peak is
/// no other test's.
@Test(.ownFolder) func whatIsHeldOfAQueueIsOneBatch() async throws {
  let folder = try temporaryDirectory().path
  await #expect(processExitsWith: .success) { [folder = folder as String] in
    let dir = URL(filePath: folder)
    let count = 80
    // each a quarter of a megabyte
    let limit = 256 << 10
    let queue = BatchQueue(
      dir: dir, limits: BatchQueue.Limits(batch: limit, queue: .max), say: { _ in })
    _ = try queue.open(launch: launch("2.1"), at: Date(timeIntervalSince1970: 1_000))
    try autoreleasepool {
      let diagnostic = API.AppDiagnostic(
        at: Date(timeIntervalSince1970: 1_000),
        diagnostic: API.MetricKitDiagnostic(
          payloadJSON: String(repeating: "x", count: limit - 2_000)), before: [])
      for _ in 0..<count {
        let isSealed = try queue.seal(diagnostic)
        #expect(isSealed)
      }
    }
    let before = try peakBytes()
    let taken = Mutex(0)
    let recorder = Recorder(
      dir: dir, launch: launch("2.2"),
      sender: CountingSender(taken: { taken.withLock { $0 += 1 } }),
      now: { Date(timeIntervalSince1970: 1_000) }, elapsedMs: { 0 }, say: { _ in },
      limits: BatchQueue.Limits(batch: limit, queue: count / 2 * limit),
      tickInterval: neverTicks)
    recorder.start()
    await recorder.settle()
    // the forty and the start of the launch
    #expect(taken.withLock { $0 } == count / 2 + 1)
    let grown = try peakBytes() - before
    // reading, decoding and writing one batch takes some times its bytes
    #expect(grown < 20 * limit, "grew by \(grown) bytes, of a queue of \(count * limit)")
  }
}

/// Keeps nothing of a batch, unlike a sender that a test reads.
private struct CountingSender: Sender {
  let taken: @Sendable () -> Void

  func send(_ batch: API.SendBatch.Input) async -> Sent {
    taken()
    return .stored
  }
}

/// The most memory that the process has held at once.
private func peakBytes() throws -> Int {
  var usage = rusage_info_current()
  // unsafe: proc_pid_rusage fills the struct of the version it is told
  let status = withUnsafeMutablePointer(to: &usage) {
    unsafe $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
      unsafe proc_pid_rusage(getpid(), RUSAGE_INFO_CURRENT, $0)
    }
  }
  try #require(status == 0, "proc_pid_rusage: errno \(errno)")
  return Int(usage.ri_lifetime_max_phys_footprint)
}
