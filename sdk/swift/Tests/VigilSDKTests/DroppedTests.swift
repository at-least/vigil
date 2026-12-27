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

/// What the queue's folder holds, each file by its name.
private func contents(of dir: URL) throws -> [String: Data] {
  try FileManager.default.contentsOfDirectory(atPath: dir.path).reduce(into: [:]) {
    $0[$1] = try Data(contentsOf: dir.appending(path: $1))
  }
}

/// What came, went or changed in a folder from `before` to `after`, each file by its name and with its bytes.
private func changes(from before: [String: Data], to after: [String: Data]) -> [String] {
  Set(before.keys).union(after.keys).sorted().compactMap { name in
    switch (before[name], after[name]) {
    case (nil, let came?): "\(name) came, of \(came.count) bytes"
    case (let gone?, nil): "\(name) went, of \(gone.count) bytes"
    case (let old?, let new?) where old != new:
      "\(name) changed, from \(old.count) bytes to \(new.count)"
    default: nil
    }
  }
}

/// A queue that holds a few batches of one operation each.
private let fewBatches = BatchQueue.Limits(batch: batchLimitBytes, queue: 3_000)

/// A launch with no network that recorded twenty operations, far more than `fewBatches` holds.
private func offlineWithAFullQueue(_ device: Device, _ dir: URL) async throws -> Recorder {
  device.sender.answer = .later("offline")
  let recorder = try device.recorder(dir: dir, limits: fewBatches)
  recorder.start()
  for n in 0..<20 {
    recorder.begin("operation \(n)").end()
    await recorder.tickNow()
  }
  return recorder
}

/// An app that does nothing, its queue at its limit and vigil out of reach, writes nothing and loses no batch: the count
/// of what was trimmed waits for a batch of something else, or for vigil.
@Test(.ownFolder) func anIdleAppWithNoNetworkLosesNoBatchAndWritesNothing() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let recorder = try await offlineWithAFullQueue(device, dir)
  let before = try contents(of: dir)
  for _ in 0..<1_000 {
    device.clock.now += 30
    await recorder.tickNow()
  }
  // reckoned outside the macro, which would print every file
  let changed = changes(from: before, to: try contents(of: dir))
  #expect(changed == [])
  let kept = try batchNames(in: dir).count
  device.sender.forget()
  device.sender.answer = .stored
  device.clock.now += 30 * 60
  await recorder.tickNow()
  await recorder.tickNow()
  #expect(device.sent.operations.map(\.name) == (20 - kept..<20).map { "operation \($0)" })
  #expect(counts(device.sent) == [.batches: 21 - kept])
}

/// Counts that waited for vigil longer than it takes a batch take no record with them that comes after: they are sent as
/// of then.
@Test(.ownFolder) func countsThatWaitedForDaysLeaveANewRecordItsBatch() async throws {
  let device = Device()
  let recorder = try await offlineWithAFullQueue(device, try temporaryDirectory())
  device.clock.now += 8 * 24 * 60 * 60
  recorder.begin("after").end()
  device.sender.forget()
  device.sender.answer = .stored
  for _ in 0..<3 { await recorder.tickNow() }
  #expect(device.sent.operations.map(\.name) == ["after"])
  #expect(counts(device.sent) == [.batches: 21], "all the others and the start")
}

private let aSecondUnderSevenDays: TimeInterval = 604_799
private let eightDays: TimeInterval = 691_200

/// Counts that no record joins are of the time that they are sealed at: the batch of ones that waited as the app was
/// suspended for days is not deleted as too old, and vigil, which takes no record of more than 7 days ago, takes them.
@Test(.ownFolder, arguments: [aSecondUnderSevenDays, eightDays])
func countsSealedAloneAreOfWhenTheyAreSealed(suspended: TimeInterval) async throws {
  let device = Device()
  let recorder = try device.recorder()
  recorder.start()
  await recorder.settle()
  recorder.whileHeld {
    for _ in 0..<10_000 { recorder.log(.info, String(repeating: "x", count: 1_024), site: site) }
  }
  // a send's trim records what was thrown away, which waits for the tick
  recorder.report(diagnostics: [])
  await recorder.settle()
  device.clock.now += suspended
  await recorder.tickNow()
  let sent = device.sent.flatMap(\.records).compactMap(\.dropped)
  #expect(sent.map(\.what) == [.lines])
  #expect(sent.map(\.at) == [device.clock.now])
  #expect(device.said.lines == [])
}

/// Counts of several batches that are thrown away one after another, as they are too old, end no process where no Int holds
/// their sum: they are the most that one holds.
@Test(.ownFolder) func countsOfBatchesTooOldAreTheMostAnIntHolds() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let killed = BatchQueue(dir: dir, say: { Issue.record("\($0)") })
  let then = device.clock.now
  #expect(try killed.open(launch: launch("2.1"), at: then) == 0)
  for _ in 0..<2 {
    try killed.append(
      .dropped(API.Dropped(at: then, what: .lines, count: .max)), at: then, now: then)
    try killed.seal()
  }
  device.clock.now += 8 * 24 * 60 * 60
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  await recorder.settle()
  await recorder.tickNow()
  #expect(device.sent.dropped == ["batches 1", "lines \(Int.max)"])
}

/// A process may stand still for days, its app suspended, with an operation that no tick has sealed yet: that one is too old
/// for vigil, and takes with it no operation, no error and no count that comes after it.
@Test(.ownFolder) func whatStoodStillForDaysTakesNothingNewWithIt() async throws {
  let device = Device()
  let recorder = try device.recorder()
  recorder.start()
  await recorder.settle()
  recorder.begin("before").end()
  await recorder.settle()
  device.clock.now += 8 * 24 * 60 * 60
  recorder.whileHeld {
    for _ in 0..<10_000 { recorder.log(.info, String(repeating: "x", count: 1_024), site: site) }
  }
  // a send's trim records what was thrown away, behind what waits for the tick
  recorder.report(diagnostics: [])
  recorder.begin("after").end()
  recorder.log(.error, "card declined", site: site)
  for _ in 0..<2 { await recorder.tickNow() }
  #expect(device.sent.operations.map(\.name) == ["after"])
  #expect(device.sent.errors.map(\.message) == ["card declined"])
  let gone = counts(device.sent)
  #expect(gone[.batches] == 1, "the one of before")
  #expect((gone[.lines] ?? 0) > 0)
}

/// Launches with no network at the queue's limit each push out what their own start takes the place of and no batch for
/// their counts, at their ticks and as they stop. All that came is told once vigil answers.
@Test(.ownFolder) func launchesWithNoNetworkSealNoCountsAlone() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  let first = try await offlineWithAFullQueue(device, dir)
  first.stop(TestEnded())
  await first.settle()
  for n in 1...8 {
    let launched = try device.recorder(dir: dir, limits: fewBatches)
    launched.start()
    await launched.settle()
    await launched.tickNow()
    launched.stop(TestEnded())
    await launched.settle()
    let ofCountsAlone = try sealed(in: dir).filter { batch in
      !batch.records.isEmpty && batch.records.allSatisfy { $0.dropped != nil }
    }
    #expect(ofCountsAlone.isEmpty, "launch \(n)")
  }
  device.sender.forget()
  device.sender.answer = .stored
  let last = try device.recorder(dir: dir, limits: fewBatches)
  last.start()
  await last.tickNow()
  await last.tickNow()
  // the operations, and the starts of the first launch, the eight and the last
  let arrived = device.sent.operations.count + device.sent.count { $0.launchStart }
  #expect(arrived + (counts(device.sent)[.batches] ?? 0) == 30)
}

/// Nor does the count of what went push out another batch while an answer is awaited, no call having failed: it waits
/// until there is room for it.
@Test(.ownFolder) func theCountOfWhatWentTakesNoBatchsPlace() async throws {
  let dir = try temporaryDirectory()
  let sender = HeldSender()
  let limit = 2_000
  let recorder = try Device().recorder(
    dir: dir, limits: BatchQueue.Limits(batch: batchLimitBytes, queue: limit), sender: sender)
  recorder.start()
  _ = try await sender.next()
  for n in 1...8 {
    recorder.begin("operation \(n)").end()
    await recorder.tickWrites()
  }
  await recorder.tickWrites()
  let names = try batchNames(in: dir)
  let bytes = try (names + ["current.records"]).reduce(0) {
    $0 + (try Data(contentsOf: dir.appending(path: $1)).count)
  }
  for _ in 0..<10 { await recorder.tickWrites() }
  #expect(try batchNames(in: dir) == names)
  #expect(bytes > limit, "the counts have no room beside the batches")
}

/// Counts that come where records wait fill their batch to the most records it takes and no further.
@Test(.ownFolder) func countsBesideRecordsFillNoBatchPastItsRecords() async throws {
  let dir = try temporaryDirectory()
  let device = Device()
  device.sender.answer = .later("offline")
  let recorder = try device.recorder(dir: dir)
  recorder.start()
  await recorder.settle()
  for _ in 1..<BatchQueue.maxRecordsPerBatch { recorder.begin("checkout").end() }
  await recorder.settle()
  recorder.whileHeld {
    for _ in 0..<10_000 { recorder.log(.info, String(repeating: "x", count: 1_024), site: site) }
    for _ in 0..<100 { recorder.log(.info, "", site: site) }
    recorder.begin("dropped").end()
  }
  await recorder.settle()
  // a send's trim records what was thrown away, beside what waits for the tick
  recorder.report(diagnostics: [])
  await recorder.settle()
  await recorder.tickNow()
  #expect(try sealed(in: dir).map(\.records.count).max() == BatchQueue.maxRecordsPerBatch)
}
