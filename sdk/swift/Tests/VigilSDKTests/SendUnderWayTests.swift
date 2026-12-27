import Foundation
import Synchronization
import Testing
import VigilWire

@testable import VigilSDK

private let crash = #"{"crashDiagnostics":[]}"#

extension Recorder {
  fileprivate func report(_ payload: String) {
    report(diagnostics: [
      DiagnosticPayload(json: Data(payload.utf8), end: Date(timeIntervalSince1970: 0))
    ])
  }
}

/// A send never holds what the app does back: a line, its error, an operation begun and one ended are on the disk while
/// vigil has not answered yet, so an app that crashes then loses none.
@Test(.ownFolder) func whatIsLoggedBegunAndEndedWhileASendIsUnderWayIsOnTheDisk() async throws {
  let dir = try temporaryDirectory()
  let sender = HeldSender()
  let recorder = try Device().recorder(dir: dir, sender: sender)
  recorder.start()
  let start = try await sender.next()
  recorder.log(.error, "card declined", site: site)
  _ = recorder.begin("checkout")
  recorder.begin("sync").end()
  await recorder.settleWrites()
  let written = { (name: String) in
    try String(contentsOf: dir.appending(path: name), encoding: .utf8)
  }
  #expect(try kept(in: dir) == ["card declined"])
  let records = try written("current.records")
  #expect(records.contains("card declined"), "the error: \(records)")
  #expect(records.contains(#""name":"sync""#), "ended: \(records)")
  let running = try written("operations.running")
  #expect(running.contains("checkout"), "still running: \(running)")
  #expect(!running.contains("sync"), "still running: \(running)")
  start.answer(.stored)
  await recorder.settle()
}

/// A MetricKit payload Apple hands over while a send is under way, which it hands over once, is on the disk before the
/// answer, and is sent after it without waiting for the timer.
@Test(.ownFolder) func aPayloadReportedWhileASendIsUnderWayIsOnTheDiskAndGoesAfterIt() async throws
{
  let dir = try temporaryDirectory()
  let sender = HeldSender()
  let recorder = try Device().recorder(dir: dir, sender: sender)
  recorder.start()
  let start = try await sender.next()
  #expect(start.batch.launchStart)
  recorder.report(crash)
  await recorder.settleWrites()
  #expect(try batchNames(in: dir).count == 2)
  start.answer(.stored)
  let payload = try await sender.next()
  #expect([payload.batch].diagnostics.map(\.diagnostic.payloadJSON) == [crash])
  payload.answer(.stored)
  await recorder.settle()
  #expect(try batchNames(in: dir) == [])
}

/// One send at a time: a tick while one is under way makes its batch and leaves the sending to it, so no batch is sent
/// twice.
@Test(.ownFolder) func aTickWhileASendIsUnderWaySealsAndLeavesTheSendingToIt() async throws {
  let dir = try temporaryDirectory()
  let sender = HeldSender()
  let recorder = try Device().recorder(dir: dir, sender: sender)
  recorder.start()
  let start = try await sender.next()
  for name in ["checkout", "sync"] {
    recorder.begin(name).end()
    await recorder.tickWrites()
  }
  #expect(
    try sealed(in: dir).map { $0.records.operations.map(\.name) } == [[], ["checkout"], ["sync"]])
  #expect(sender.count == 1)
  start.answer(.stored)
  for name in ["checkout", "sync"] {
    let sent = try await sender.next()
    #expect(sent.batch.records.operations.map(\.name) == [name])
    sent.answer(.stored)
  }
  await recorder.settle()
  #expect(sender.count == 3, "the start and the two, once each")
  #expect(try batchNames(in: dir) == [])
}

/// While a send is under way each tick still holds the queue to its limit: the oldest batches go but the one being sent,
/// which its answer alone deletes and whose bytes count.
@Test(.ownFolder) func aQueuePastItsLimitIsTrimmedAroundTheBatchBeingSent() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let sender = HeldSender()
  let recorder = try device.recorder(
    dir: dir, limits: BatchQueue.Limits(batch: batchLimitBytes, queue: 2_000), sender: sender)
  recorder.start()
  let start = try await sender.next()
  let file = try #require(try batchNames(in: dir).first)
  for n in 1...8 {
    recorder.begin("operation \(n)").end()
    await recorder.tickWrites()
  }
  let left = try batchNames(in: dir)
  #expect(left.first == file, "the one being sent stays")
  #expect(left.count < 8, "the oldest after it went")
  let bytes = try left.map { try Data(contentsOf: dir.appending(path: $0)).count }.reduce(0, +)
  #expect(bytes <= 2_000, "its bytes count")
  #expect(try sealed(in: dir).last?.records.operations.map(\.name) == ["operation 8"])
  start.answer(.stored)
  _ = try await sender.next()
  #expect(try !batchNames(in: dir).contains(file), "deleted by its answer")
  #expect(device.said.lines == [], "the recorder records on")
}

/// A batch whose send failed is protected no longer: the next tick, inside the backoff, takes it with the oldest.
@Test(.ownFolder) func aBatchWhoseSendFailedGoesWithTheOldest() async throws {
  let dir = try temporaryDirectory()
  let sender = HeldSender()
  let recorder = try Device().recorder(
    // room for the start or an operation, and not for both
    dir: dir, limits: BatchQueue.Limits(batch: batchLimitBytes, queue: 900), sender: sender)
  recorder.start()
  let start = try await sender.next()
  let file = try batchNames(in: dir)
  recorder.begin("checkout").end()
  await recorder.tickWrites()
  #expect(try batchNames(in: dir) == file, "while its answer is awaited")
  start.answer(.later("offline"))
  await recorder.settle()
  recorder.begin("sync").end()
  await recorder.tickNow()
  #expect(try sealed(in: dir).map { $0.records.operations.map(\.name) } == [["sync"]])
  #expect(sender.count == 1, "nothing is sent inside the backoff")
}

/// A queue that launches ended before their first answer left past its limit is held to it by the start's own send, before
/// vigil answers anything.
@Test(.ownFolder) func aQueueLeftPastItsLimitIsTrimmedAtTheStart() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  device.sender.answer = .later("offline")
  for _ in 1...6 {
    let killed = try device.recorder(dir: dir, version: "2.1")
    killed.start()
    await killed.settle()
  }
  #expect(try batchNames(in: dir).count == 6)
  let sender = HeldSender()
  let recorder = try device.recorder(
    dir: dir, limits: BatchQueue.Limits(batch: batchLimitBytes, queue: 1_500), sender: sender)
  recorder.start()
  let first = try await sender.next()
  let left = try sealed(in: dir)
  #expect(left.count < 7)
  #expect(left.last?.head.launch.version == "2.2", "the newest stay")
  first.answer(.later("offline"))
  await recorder.settle()
}

/// An answer that comes after a disk failure stopped the recorder does nothing: the batch stays for the next launch, and
/// nothing more is sent.
@Test(.ownFolder) func anAnswerAfterTheRecorderStoppedDoesNothing() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let sender = HeldSender()
  let recorder = try device.recorder(dir: dir, sender: sender)
  recorder.start()
  let start = try await sender.next()
  recorder.report(crash)
  recorder.stop(CocoaError(.fileWriteOutOfSpace))
  await recorder.settleWrites()
  start.answer(.stored)
  await recorder.settle()
  #expect(try sealed(in: dir).map(\.head.launchStart) == [true, false])
  #expect(sender.count == 1)
  #expect(device.said.lines.count == 1, "\(device.said.lines)")
}

/// A batch that was picked and is not on its way yet as the recorder stops is not sent: it stays for the next launch. The
/// stop is given to the recorder's queue behind the start, which picks the launch's first batch, and so before the first step
/// of the task that sends it.
@Test(.ownFolder) func aBatchPickedBeforeTheRecorderStoppedIsNotSentAfterIt() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let recorder = try device.recorder(dir: dir)
  recorder.whileHeld {
    recorder.start()
    recorder.stop(CocoaError(.fileWriteOutOfSpace))
  }
  await recorder.settleWrites()
  await recorder.settle()
  #expect(device.sent.isEmpty)
  #expect(try sealed(in: dir).map(\.head.launchStart) == [true])
  let held = await recorder.idOfTheBatchPicked
  #expect(held == nil, "a batch may be some MB, held for the life of the process")
}

/// Nor does a recorder hold a batch that it picked where what stops it is that the count of one thrown away before it cannot
/// be written: at a send of its own, and as an answer brings the next.
@Test(.ownFolder, arguments: [false, true])
func aBatchPickedByWhatStopsTheRecorderIsLetGo(asAnAnswerIsTaken: Bool) async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let sender = HeldSender()
  let recorder = try device.recorder(dir: dir, sender: sender)
  recorder.start()
  let start = try await sender.next()
  if !asAnAnswerIsTaken {
    start.answer(.stored)
    await recorder.settle()
  }
  // before the payload's in the queue's order
  try Data("{}\n".utf8).write(to: dir.appending(path: "0000000000001-cut.batch"))
  // a folder stands where the count is written
  try FileManager.default.createDirectory(
    at: dir.appending(path: "current.records"), withIntermediateDirectories: false)
  recorder.report(crash)
  await recorder.settleWrites()
  if asAnAnswerIsTaken { start.answer(.stored) }
  await recorder.settle()
  #expect(device.said.lines.last?.hasPrefix("vigil stopped recording: ") == true)
  #expect(try batchNames(in: dir) == ["0000000000002.batch"], "the payload's, for the next launch")
  #expect(sender.count == 1, "the start alone")
  let held = await recorder.idOfTheBatchPicked
  #expect(held == nil)
}

/// A failure's wait holds back what was sealed while the failing call was under way too.
@Test(.ownFolder) func aFailureHoldsBackWhatWasSealedMeanwhile() async throws {
  let device = Device()
  let sender = HeldSender()
  let recorder = try device.recorder(sender: sender)
  recorder.start()
  let start = try await sender.next()
  recorder.report(crash)
  await recorder.settleWrites()
  start.answer(.later("offline"))
  await recorder.settle()
  device.clock.now += 29
  await recorder.tickNow()
  #expect(sender.count == 1, "nothing is sent inside the backoff")
  device.clock.now += 1
  await recorder.tickWrites()
  let again = try await sender.next()
  #expect(again.batch.batchID == start.batch.batchID)
  again.answer(.stored)
  let payload = try await sender.next()
  #expect([payload.batch].diagnostics.count == 1)
  payload.answer(.stored)
  await recorder.settle()
}

/// A batch that vigil stored and that cannot be deleted is a disk failure: the recorder stops, and sends it no second time.
@Test(.ownFolder) func aBatchThatCannotBeDeletedIsSentOnce() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let sender = HeldSender()
  let recorder = try device.recorder(dir: dir, sender: sender)
  recorder.start()
  let start = try await sender.next()
  try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
  defer {
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
  }
  start.answer(.stored)
  await recorder.settle()
  await recorder.tickNow()
  #expect(sender.count == 1)
  #expect(device.said.lines.count == 1)
  #expect(device.said.lines.first?.hasPrefix("vigil stopped recording: ") == true)
}

/// A kill before the answer would else lose the count, as the batches are gone.
@Test(.ownFolder) func whatIsTrimmedWhileASendIsUnderWayIsCountedOnTheDisk() async throws {
  let dir = try temporaryDirectory()
  let sender = HeldSender()
  let recorder = try Device().recorder(
    // room for one operation, and not for two
    dir: dir, limits: BatchQueue.Limits(batch: batchLimitBytes, queue: 900), sender: sender)
  recorder.start()
  try await sender.next().answer(.stored)
  await recorder.settle()
  recorder.begin("first").end()
  await recorder.tickWrites()
  _ = try await sender.next()
  recorder.begin("second").end()
  await recorder.tickWrites()
  let pending = try String(
    contentsOf: dir.appending(path: "current.records"), encoding: .utf8)
  #expect(pending.contains(#""what":"batches""#), "\(pending)")
}
