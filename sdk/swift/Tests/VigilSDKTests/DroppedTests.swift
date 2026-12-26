import Foundation
import Testing
import VigilWire

@testable import VigilSDK

/// What `dropped` counts, together by what it was.
private func counts(_ dropped: [API.SendBatch.Input]) -> [API.DroppedKind: Int] {
  dropped.flatMap(\.records).compactMap(\.dropped).reduce(into: [:]) {
    $0[$1.what, default: 0] += $1.count
  }
}

/// A batch of more than 7 days ago by the device's clock is deleted unsent and counted, as vigil takes nothing older; the
/// ones after it are sent.
@Test(.ownFolder) func aBatchOfEightDaysAgoIsDeletedUnsentAndCounted() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  device.sender.answer = .later("offline")
  let older = try device.recorder(dir: dir)
  older.start()
  await older.settle()
  device.sender.forget()
  device.clock.now += 8 * 24 * 60 * 60
  device.sender.answer = .stored
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  await recorder.settle()
  #expect(device.sent.count == 1, "the second launch's start alone")
  #expect(
    device.said.lines.last
      == "vigil deletes the batch 0000000000001.batch unsent: it is of more than 7 days ago")
  await recorder.tickNow()
  #expect(device.sent.dropped == ["batches 1"])
  #expect(try batchNames(in: dir) == [])
}

/// Batches trimmed as the queue was full are counted, and the newest stay.
@Test(.ownFolder) func batchesTrimmedFromAFullQueueAreCounted() async throws {
  let device = Device()
  device.sender.answer = .later("offline")
  let recorder = try device.recorder(
    limits: BatchQueue.Limits(batch: batchLimitBytes, queue: 3_000))
  recorder.start()
  for n in 0..<20 {
    recorder.begin("operation \(n)").end()
    await recorder.tickNow()
  }
  device.sender.forget()
  device.sender.answer = .stored
  device.clock.now += 60
  await recorder.tickNow()
  await recorder.tickNow()
  let names = device.sent.operations.map(\.name)
  #expect(names == ((20 - names.count)..<20).map { "operation \($0)" }, "the newest stay")
  let gone = counts(device.sent)
  #expect(Array(gone.keys) == [.batches])
  // a batch that goes gives on the counts that are in it: what came and what went are all, the first launch's start
  // among them
  #expect((gone[.batches] ?? 0) + names.count == 21)
}

/// A file that does not read, an earlier SDK's or one cut, is deleted and counted, and the batches after it are sent.
@Test(.ownFolder) func aBatchFileThatDoesNotReadIsDeletedAndCounted() async throws {
  let dir = try temporaryDirectory()
  for (name, text) in [
    ("0000000000001-1-0-0-\(installA).batch", #"{"batchID":"\#(installA)"}"#),
    // more levels than are read
    (
      "0000000000001.batch",
      #"{"x":"# + String(repeating: "[", count: 65) + String(repeating: "]", count: 65) + "}"
    ),
    ("current.batch", installA),
  ] {
    try Data(text.utf8).write(to: dir.appending(path: name))
  }
  let device = Device()
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  await recorder.settle()
  #expect(device.said.lines.count == 3, "each is said once: \(device.said.lines)")
  await recorder.tickNow()
  // each send counts what it met: the start's the two before it in the queue, and the next the one after
  #expect(counts(device.sent) == [.batches: 3])
  #expect(device.sent.count { $0.launchStart } == 1)
  #expect(try batchNames(in: dir) == [])
}

/// Files that a kill cut are read up to the cut, the rest counted by what it was, and the launch records on: the ring's line
/// a line, a record and an operation begun a record each.
@Test(.ownFolder) func whatAKillCutIsCountedByWhatItWas() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let killed = try device.recorder(dir: dir)
  killed.start()
  killed.log(.info, "opened the cart", site: site)
  _ = killed.begin("checkout")
  killed.begin("sync").end()
  await killed.settle()
  for name in ["ring.lines", "current.records", "operations.running"] {
    try cutLine(#"{"at"#, atTheEndOf: name, in: dir)
  }
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  await recorder.tickNow()
  #expect(counts(device.sent) == [.lines: 1, .records: 2])
  #expect(device.sent.operations.map(\.name) == ["sync", "checkout"])
}

/// An app that logs faster than the disk writes holds no more of its calls in memory than a bound: those past it are dropped
/// and counted, an operation's begin and an error as a record, any other line as a line. Each line here takes 1,024 bytes
/// and what a call holds beside its texts, 256.
@Test(.ownFolder) func theCallsThatWaitForTheDiskAreBoundedAndTheRestCounted() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  await recorder.settle()
  let line = String(repeating: "x", count: 1_024)
  recorder.whileHeld {
    for _ in 0..<10_000 { recorder.log(.info, line, site: site) }
    // empty ones, until there is no room for a call of any kind
    for _ in 0..<100 { recorder.log(.info, "", site: site) }
    recorder.begin("checkout").end()
    recorder.log(.error, "card declined", site: site)
  }
  await recorder.tickNow()
  await recorder.tickNow()
  let long = Recorder.maxWaitingBytes / (1_024 + Recorder.callBytes)
  let empty = Recorder.maxWaitingBytes % (1_024 + Recorder.callBytes) / Recorder.callBytes
  #expect(counts(device.sent) == [.lines: 10_100 - long - empty, .records: 2])
  #expect(device.sent.operations.isEmpty, "no begin, no end")
  recorder.log(.info, "the room is given back", site: site)
  await recorder.settle()
  #expect(try kept(in: dir).last == "the room is given back")
}

/// The lines for support are asked for by a person once: they go however much waits for the disk.
@Test(.ownFolder) func theLinesForSupportGoHoweverMuchWaits() async throws {
  let device = Device()
  let recorder = try device.recorder()
  recorder.start()
  recorder.whileHeld {
    for _ in 0..<4_000 {
      recorder.log(.info, String(repeating: "x", count: 1_024), site: site)
    }
    recorder.sendLines()
  }
  await recorder.settle()
  #expect(device.sent.lines.count == 1)
}

/// A MetricKit payload past what a batch holds is never written, and counted as a record.
@Test(.ownFolder) func aPayloadPastTheLimitIsDroppedAndCounted() async throws {
  let device = Device()
  let recorder = try device.recorder(limits: BatchQueue.Limits(batch: 4_096, queue: 16_384))
  recorder.start()
  recorder.report(diagnostics: [
    DiagnosticPayload(
      json: Data(String(repeating: "x", count: 5_000).utf8), end: device.clock.now)
  ])
  await recorder.settle()
  await recorder.tickNow()
  #expect(device.sent.diagnostics == [])
  #expect(device.sent.dropped == ["records 1"])
}
