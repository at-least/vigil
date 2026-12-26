import Foundation
import Testing
import VigilWire

@testable import VigilSDK

extension Recorder {
  fileprivate func info(_ messages: String...) {
    for message in messages { log(.info, message, site: site) }
  }
}

/// A line under `error` is sent by nothing but a problem after it and `sendLines`.
@Test(.ownFolder) func aLineStaysOnTheDevice() async throws {
  let device = Device()
  let recorder = try device.recorder()
  recorder.start()
  recorder.info("opened the cart")
  recorder.log(.warn, "slow", site: site)
  recorder.begin("checkout").end()
  recorder.begin("coupon").end(.refused(Declined.card))
  await recorder.tickNow()
  #expect(device.sent.operations.map(\.before.count) == [0, 0])
  #expect(device.sent.map(\.records.count).reduce(0, +) == 2, "the two alone")
}

/// An error and a failed operation go with the 50 lines before them, those of the launch before among them where this one
/// logged fewer, and without the error's own.
@Test(.ownFolder) func anErrorAndAFailedOperationGoWithTheFiftyLinesBeforeThem() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let before = try device.recorder(dir: dir)
  before.start()
  for n in 1...60 { before.info("before \(n)") }
  await before.settle()
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  recorder.info("opened the cart")
  recorder.log(.error, "card declined", site: site)
  recorder.info("shown")
  recorder.begin("checkout").end(.failed(Declined.card))
  recorder.info("after both")
  await recorder.tickNow()
  #expect(
    device.sent.errors.map(\.before.messages)
      == [(12...60).map { "before \($0)" } + ["opened the cart"]])
  #expect(
    device.sent.operations.map(\.before.messages)
      == [(14...60).map { "before \($0)" } + ["opened the cart", "card declined", "shown"]])
}

/// A diagnostic goes with the last 50 lines logged before the time it tells of ends, which are none of the launch that
/// MetricKit gives it to; one whose time the ring has no line of goes with none.
@Test(.ownFolder) func aDiagnosticGoesWithTheLinesBeforeItsEnd() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let ended = try device.recorder(dir: dir, version: "2.1")
  let first = device.clock.now
  ended.start()
  for n in 1...60 { ended.info("ended \(n)") }
  await ended.settle()
  device.clock.now += 60
  let end = device.clock.now
  device.clock.now += 3_600
  let recorder = try device.recorder(dir: dir, version: "2.2")
  recorder.start()
  for n in 1...60 { recorder.info("of the launch that is given it \(n)") }
  let crash = Data(#"{"crashDiagnostics":[]}"#.utf8)
  recorder.report(diagnostics: [
    DiagnosticPayload(json: crash, end: end), DiagnosticPayload(json: crash, end: first),
  ])
  await recorder.settle()
  let sent = device.sent.diagnostics
  #expect(sent.map(\.before.messages) == [(11...60).map { "ended \($0)" }, []])
  #expect(sent.map(\.at) == [device.clock.now, device.clock.now], "as MetricKit gave them")
}

/// `sendLines` sends every line on the device, those of the launches before among them, at once and alone in its batch: what
/// was recorded beside it waits for its tick.
@Test(.ownFolder) func theLinesGoAloneInTheirBatchAndAtOnce() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let before = try device.recorder(dir: dir, version: "2.1")
  before.start()
  before.info("yesterday")
  await before.settle()
  let recorder = try device.recorder(dir: dir, version: "2.2")
  recorder.start()
  // the start's send would else take the lines with it
  await recorder.settle()
  recorder.info("today")
  recorder.begin("checkout").end()
  recorder.sendLines()
  await recorder.settle()
  let sent = device.sent.withRecords
  #expect(sent.map(\.records.count) == [1])
  #expect(sent.map(\.launch.version) == ["2.2"])
  let lines = try #require(sent.lines.first)
  #expect(lines.lines.messages == ["yesterday", "today"])
  #expect(lines.leftOut == 0)
  #expect(lines.at == device.clock.now)
  await recorder.tickNow()
  #expect(device.sent.last?.records.operations.map(\.name) == ["checkout"])
}

/// Each of the lines on the device goes, however many: a full ring is one batch.
@Test(.ownFolder) func aFullRingGoesWhole() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  let filler = String(repeating: "x", count: 1_000)
  for n in 0..<800 { recorder.info("line \(n) \(filler)") }
  recorder.sendLines()
  await recorder.settle()
  let sent = device.sent.lines.flatMap(\.lines).messages
  let ring = try kept(in: dir)
  let isWhole = sent == ring
  #expect(isWhole, "\(sent.count) lines of \(ring.count)")
  #expect(sent.count > 400)
  #expect(sent.last?.hasPrefix("line 799 ") == true)
}

/// Offline the lines wait as any batch does. Asked for twice, the later batch, which holds the lines of the earlier too,
/// takes its place, and nothing is counted as thrown away.
@Test(.ownFolder) func linesThatWaitGiveTheirPlaceToNewerOnes() async throws {
  let device = Device()
  device.sender.answer = .later("offline")
  let recorder = try device.recorder()
  recorder.start()
  recorder.info("first")
  recorder.sendLines()
  recorder.begin("checkout").end()
  await recorder.tickNow()
  recorder.info("second")
  recorder.sendLines()
  await recorder.settle()
  #expect(device.sent.withRecords == [], "nothing but the start was tried")
  device.sender.forget()
  device.sender.answer = .stored
  device.clock.now += 30
  await recorder.tickNow()
  await recorder.tickNow()
  #expect(device.sent.lines.map(\.lines.messages) == [["first", "second"]])
  #expect(device.sent.operations.map(\.name) == ["checkout"])
  #expect(device.sent.dropped == [])
}

/// Lines whose send is under way stay as it ends, and the newer go after them.
@Test(.ownFolder) func linesBeingSentAreLeftToTheirAnswer() async throws {
  let dir = try temporaryDirectory()
  let held = HeldSender()
  let recorder = try Device().recorder(dir: dir, sender: held)
  recorder.start()
  try await held.next().answer(.stored)
  recorder.info("first")
  recorder.sendLines()
  let first = try await held.next()
  recorder.sendLines()
  await recorder.settleWrites()
  #expect(try batchNames(in: dir).count == 2)
  first.answer(.stored)
  try await held.next().answer(.stored)
  await recorder.settle()
  #expect(try batchNames(in: dir) == [])
}

/// The older of two that wait would be the one that vigil takes.
@Test(.ownFolder) func linesWhoseSendFailedGiveTheirPlaceToNewerOnes() async throws {
  let device = Device()
  let held = HeldSender()
  let recorder = try device.recorder(sender: held)
  recorder.start()
  try await held.next().answer(.stored)
  await recorder.settle()
  recorder.info("first")
  recorder.sendLines()
  let first = try await held.next()
  recorder.info("second")
  recorder.sendLines()
  await recorder.settleWrites()
  first.answer(.later("offline"))
  await recorder.settle()
  device.clock.now += 30
  await recorder.tickWrites()
  let next = try await held.next()
  #expect([next.batch].lines.map(\.lines.messages) == [["first", "second"]])
  next.answer(.stored)
  await recorder.settle()
  #expect(held.count == 3, "the start, the first and the second")
}

/// With no line on the device nothing is sent.
@Test(.ownFolder) func noLinesSendNothing() async throws {
  let device = Device()
  let recorder = try device.recorder()
  recorder.start()
  recorder.sendLines()
  await recorder.tickNow()
  #expect(device.sent.map(\.launchStart) == [true], "the start alone")
}

/// Lines that do not read are told by their number beside those that do.
@Test(.ownFolder) func theLinesLeftOutAreCounted() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let recorder = try device.recorder(dir: dir)
  try cutLine("{}\n{}\n", atTheEndOf: "ring.lines", in: dir)
  recorder.start()
  recorder.info("whole")
  recorder.sendLines()
  await recorder.settle()
  #expect(device.sent.lines.map(\.lines.messages) == [["whole"]])
  #expect(device.sent.lines.map(\.leftOut) == [2])
}
