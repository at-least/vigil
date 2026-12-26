import Foundation
import Testing
import VigilWire

@testable import VigilSDK

/// A process killed mid-write leaves a partial line: the next launch seals the lines before it under the launch that
/// wrote them, counts the cut one, and starts its own batch.
@Test(.ownFolder) func aKilledLaunchsLinesAreSealedUnderItsOwnLaunchByTheNext() throws {
  let dir = try temporaryDirectory()
  let first = LogQueue(dir: dir)
  _ = try first.open(launch: launch("2.1"))
  _ = try first.append(line("a"))
  _ = try first.append(line("b"))
  try cutLineAtTheEnd(of: dir, Array(#"{"at_ms"#.utf8))

  let second = LogQueue(dir: dir)
  #expect(try second.open(launch: launch("2.2")).unreadable == 1)
  _ = try second.append(line("c"))
  _ = try second.seal()

  let batches = try sealed(second)
  #expect(batches.map(\.version) == ["2.1", "2.2"])
  #expect(batches.map(\.messages) == [["a", "b"], ["c"]])
  #expect(Set(batches.map(\.batchID)).count == 2)
}

/// A launch killed after it wrote a batch and before it emptied the current files leaves the same lines in both: the next
/// launch seals them no second time, as vigil would store both batches. So it is where the kill came between two of the
/// files: `current.batch`, written last, names the batch in the folder until then.
@Test(
  .ownFolder,
  arguments: [
    ["current.batch", "current.operations", "current.items"], ["current.batch", "current.items"],
    ["current.batch"],
  ])
func linesThatAKilledLaunchHadSealedAreSealedNoSecondTime(left: [String]) throws {
  let dir = try temporaryDirectory()
  let first = LogQueue(dir: dir)
  _ = try first.open(launch: launch("2.1"))
  _ = try first.append(line("a"))
  _ = try first.append(line("b"))
  _ = try first.append(
    Begun(
      name: "sync", traceID: String(repeating: "1", count: 32),
      spanID: String(repeating: "2", count: 16), startMs: 5, attributes: []
    ).record(.ok, durationMs: 1, count: 1))
  let before = try left.map {
    let file = dir.appendingPathComponent($0)
    return (file, try Data(contentsOf: file))
  }
  _ = try first.seal()
  for (file, bytes) in before {
    try bytes.write(to: file)
  }

  let second = LogQueue(dir: dir)
  _ = try second.open(launch: launch("2.2"))
  // of the launch that runs, and the same text again
  _ = try second.append(line("b"))
  _ = try second.seal()
  #expect(try sealed(second).map(\.messages) == [["a", "b"], ["b"]])
}

/// A line equal in every field to one just sealed is another line: what a killed launch left had been sealed where the
/// batch that `current.batch` names is in the folder, whatever the lines say.
@Test(.ownFolder) func aLineEqualToOneJustSealedIsSealedByTheNextLaunch() throws {
  let dir = try temporaryDirectory()
  let killed = LogQueue(dir: dir)
  _ = try killed.open(launch: launch("2.1"))
  _ = try killed.append(line("a"))
  _ = try killed.seal()
  _ = try killed.append(line("a"))

  let next = LogQueue(dir: dir)
  _ = try next.open(launch: launch("2.1"))
  let batches = try sealed(next)
  #expect(batches.map(\.logs) == [[line("a")], [line("a")]])
  #expect(Set(batches.map(\.batchID)).count == 2, "each batch its own id")
}

/// A seal keeps the next batch's id last: until it is written the lines are gone and the id is the sealed batch's, so a
/// kill at any point leaves nothing that is sealed again.
@Test(.ownFolder) func aSealKeepsTheNextIDOnceTheLinesAreEmptied() throws {
  let dir = try temporaryDirectory()
  let queue = LogQueue(dir: dir)
  _ = try queue.open(launch: launch("2.1"))
  _ = try queue.append(line("a"))
  let file = dir.appending(path: "current.batch")
  let sealedAs = try String(contentsOf: file, encoding: .utf8)
  // a file that is locked refuses the write that would replace it
  try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
  defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
  #expect(throws: CocoaError.self) { try queue.seal() }
  #expect(try Data(contentsOf: dir.appending(path: "current.items")).isEmpty, "the lines left")
  #expect(try String(contentsOf: file, encoding: .utf8) == sealedAs)
  #expect(try sealed(queue).map(\.batchID) == [sealedAs])
}

/// A batch of lines has the id that `current.batch` held while they were appended.
@Test(.ownFolder) func aSealNamesItsBatchByTheIDKeptBeforeItsFirstLine() throws {
  let dir = try temporaryDirectory()
  let queue = LogQueue(dir: dir)
  _ = try queue.open(launch: launch("2.1"))
  let kept = try ["a", "b"].map {
    let id = try String(contentsOf: dir.appending(path: "current.batch"), encoding: .utf8)
    _ = try queue.append(line($0))
    _ = try queue.seal()
    return id
  }
  #expect(try sealed(queue).map(\.batchID) == kept)
}

/// What an older SDK left, which kept no id, is sealed. So is what is beside a `current.batch` that holds none, which the
/// recorder says: vigil refuses a batch whose id is no lowercase UUID.
@Test(.ownFolder, arguments: [nil, "", "batch-1", installA.uppercased()])
func linesLeftWithNoBatchIDAreSealed(kept: String?) throws {
  let dir = try temporaryDirectory()
  let before = LogQueue(dir: dir)
  _ = try before.open(launch: launch("2.1"))
  _ = try before.append(line("a"))
  let file = dir.appending(path: "current.batch")
  if let kept {
    try Data(kept.utf8).write(to: file)
  } else {
    try FileManager.default.removeItem(at: file)
  }

  let next = LogQueue(dir: dir)
  #expect(try next.open(launch: launch("2.2")).isBatchIDUnreadable == (kept != nil))
  let batches = try sealed(next)
  #expect(batches.map(\.messages) == [["a"]])
  for id in batches.map(\.batchID) {
    #expect(UUID(uuidString: id)?.uuidString.lowercased() == id)
  }
}

/// An operation that a killed launch began and whose line cannot be read is left out, and counted with the lines that cannot
/// be.
@Test(.ownFolder) func aRunningOperationThatCannotBeReadIsCounted() throws {
  let dir = try temporaryDirectory()
  let killed = LogQueue(dir: dir)
  _ = try killed.open(launch: launch("2.1"))
  try killed.begin(
    Begun(
      name: "sync", traceID: String(repeating: "1", count: 32),
      spanID: String(repeating: "2", count: 16), startMs: 5, attributes: []))
  let running = dir.appending(path: "operations.running")
  try (Data(contentsOf: running) + Data(#"{"name":"check"#.utf8)).write(to: running)
  try cutLineAtTheEnd(of: dir, Array(#"{"at"#.utf8))
  let next = LogQueue(dir: dir)
  #expect(try next.open(launch: launch("2.2")).unreadable == 2)
  #expect(try sealed(next).flatMap(\.operations).map(\.name) == ["sync"])
}

/// ü is two bytes: a cut between them is no line either.
@Test(.ownFolder) func aTailCutInsideACharacterIsLeftOutAndCounted() throws {
  let dir = try temporaryDirectory()
  let first = LogQueue(dir: dir)
  _ = try first.open(launch: launch("2.1"))
  _ = try first.append(line("a"))
  try cutLineAtTheEnd(of: dir, Array(#"{"message":"\#u{FC}"#.utf8).dropLast())

  let second = LogQueue(dir: dir)
  #expect(try second.open(launch: launch("2.2")).unreadable == 1)
  #expect(try sealed(second).map(\.messages) == [["a"]])
}

/// A launch file that holds no launch this SDK reads (an older SDK's shape, a corrupt disk) leaves its lines
/// unsendable: they are counted and dropped, and the queue opens.
@Test(.ownFolder) func linesUnderAnUnreadableLaunchAreCountedAndDropped() throws {
  let dir = try temporaryDirectory()
  try Data(#"{"install_id":"install-1","release":"1.2+34"}"#.utf8)
    .write(to: dir.appending(path: "current.launch"))
  let left = try ["a", "b"].map {
    try OneRPCWire.json(of: line($0), nameOfTheWhole: "the item") + Data("\n".utf8)
  }
  try Data(left.joined()).write(to: dir.appending(path: "current.items"))
  let queue = LogQueue(dir: dir)
  #expect(try queue.open(launch: launch("2.2")).unreadable == 2)
  #expect(try queue.batches() == [])
  _ = try queue.append(line("c"))
  _ = try queue.seal()
  #expect(try sealed(queue).map(\.messages) == [["c"]])
}

@Test(.ownFolder) func aLaunchThatWroteNoLinesLeavesNoBatch() throws {
  let dir = try temporaryDirectory()
  _ = try LogQueue(dir: dir).open(launch: launch("2.1"))
  let second = LogQueue(dir: dir)
  #expect(try second.open(launch: launch("2.2")).unreadable == 0)
  #expect(try second.batches() == [])
}

/// A launch can end after it wrote `current.launch` and before `current.items` exists.
@Test(.ownFolder) func aLaunchThatEndedBeforeItsItemsFileExistedIsOpenedOver() throws {
  let dir = try temporaryDirectory()
  try OneRPCWire.json(of: launch("2.1"), nameOfTheWhole: "the item").write(
    to: dir.appending(path: "current.launch"))
  let queue = LogQueue(dir: dir)
  #expect(try queue.open(launch: launch("2.2")).unreadable == 0)
  _ = try queue.append(line("a"))
  _ = try queue.seal()
  #expect(try sealed(queue).map(\.version) == ["2.2"])
}

/// 70 000 bytes, past any buffer a reader of the file might cut at.
@Test(.ownFolder) func aLineLongerThan64KilobytesIsReadBackWhole() throws {
  let queue = LogQueue(dir: try temporaryDirectory())
  _ = try queue.open(launch: launch("2.1"))
  let long = String(repeating: "x", count: 70000)
  _ = try queue.append(line(long))
  _ = try queue.append(line("after"))
  #expect(try queue.seal() == 0)
  #expect(try sealed(queue).map(\.messages) == [[long, "after"]])
}

/// Batches are sent in this order, a later launch's after those the launches before left.
@Test(.ownFolder) func batchesAreOldestFirstAcrossLaunches() throws {
  let dir = try temporaryDirectory()
  let first = LogQueue(dir: dir)
  _ = try first.open(launch: launch("2.1"))
  for n in 0..<20 {
    _ = try first.append(line("\(n)"))
    _ = try first.seal()
  }
  let second = LogQueue(dir: dir)
  _ = try second.open(launch: launch("2.2"))
  _ = try second.append(line("20"))
  _ = try second.seal()
  #expect(try sealed(second).map(\.messages) == (0...20).map { ["\($0)"] })
}

/// A phone back after weeks has thousands of batches: the folder is listed once as the tick trims and once more as those
/// are gone, which finds what was sealed meanwhile, and not for each batch.
@Test(.ownFolder) func aThousandBatchesAreTakenByTwoListings() throws {
  let dir = try temporaryDirectory()
  var listings = 0
  let queue = LogQueue(dir: dir) {
    listings += 1
    return try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
  }
  _ = try queue.open(launch: launch("2.1"))
  for n in 0..<1_000 {
    _ = try queue.append(line("\(n)"))
    _ = try queue.seal()
  }
  listings = 0
  _ = try queue.trim(beingSent: nil)
  _ = try queue.append(line("sealed after the tick"))
  _ = try queue.seal()
  var taken: [String] = []
  while taken.count < 1_001, let file = try queue.takeOldest() {
    taken += try #require(try queue.read(file)).messages
    try FileManager.default.removeItem(at: file)
  }
  #expect(taken == (0..<1_000).map { "\($0)" } + ["sealed after the tick"])
  #expect(listings == 2)
}

/// What a tick lists for the sends after it has neither the batch that is being sent, whose answer deletes it, nor one that
/// the trim deleted.
@Test(.ownFolder) func whatATickListsIsNeitherBeingSentNorGone() throws {
  let dir = try temporaryDirectory()
  let queue = LogQueue(dir: dir)
  _ = try queue.open(launch: launch("2.1"))
  for n in 0..<4 {
    _ = try queue.append(line("\(n)"))
    _ = try queue.seal()
  }
  let files = try queue.batches()
  let size = try Data(contentsOf: files[0]).count
  let keepingThree = LogQueue(
    dir: dir, limits: LogQueue.Limits(batch: batchLimitBytes, queue: 3 * size))
  #expect(try keepingThree.trim(beingSent: files[0]).lines == 1)
  #expect(try keepingThree.takeOldest() == files[2])
}

/// The device's clock was years ahead as a batch was named by it, and is set right: what is sealed after it still goes after
/// it, and a trim keeps the newer.
@Test(.ownFolder) func whatIsSealedLaterIsLaterWhateverAClockSaid() throws {
  let dir = try temporaryDirectory()
  let ahead = LogQueue(dir: dir)
  _ = try ahead.open(launch: launch("2.1"))
  _ = try ahead.append(line("older"))
  _ = try ahead.seal()
  let named = try #require(try ahead.batches().first)
  try FileManager.default.moveItem(
    at: named,
    to: dir.appending(path: "9000000000000" + named.lastPathComponent.dropFirst(13)))
  let next = LogQueue(dir: dir)
  _ = try next.open(launch: launch("2.2"))
  _ = try next.append(line("newer"))
  _ = try next.seal()
  #expect(try sealed(next).map(\.messages) == [["older"], ["newer"]])
  let newest = try Data(contentsOf: try #require(try next.batches().last)).count
  let keepingOne = LogQueue(
    dir: dir, limits: LogQueue.Limits(batch: batchLimitBytes, queue: newest))
  #expect(try keepingOne.trim(beingSent: nil).lines == 1)
  #expect(try sealed(keepingOne).map(\.messages) == [["newer"]])
}

/// Past the queue's limit, lines go before a launch's start or a crash: log batches oldest first, then the others oldest first,
/// and every kind deleted is counted.
@Test(.ownFolder) func trimDeletesLogBatchesFirstAndCountsEachKind() throws {
  let dir = try temporaryDirectory()
  let queue = LogQueue(dir: dir)
  _ = try queue.open(launch: launch("2.1"))
  try queue.sealStart()
  #expect(
    try queue.seal(
      .metricKitDiagnostic(API.MetricKitDiagnostic(payloadJSON: #"{"crashDiagnostics":[]}"#))))
  for lines in [["oldest 1", "oldest 2"], ["old"], ["new"]] {
    for message in lines {
      _ = try queue.append(line(message))
    }
    _ = try queue.seal()
  }
  let sizes = try queue.batches().map { try Data(contentsOf: $0).count }
  let keepingTwo = LogQueue(
    dir: dir, limits: LogQueue.Limits(batch: batchLimitBytes, queue: sizes[0] + sizes[1]))
  #expect(try keepingTwo.trim(beingSent: nil) == LogQueue.Dropped(lines: 4, payloads: 0, starts: 0))
  #expect(try sealed(keepingTwo).map(\.launchStart) == [true, false])
  #expect(try sealed(keepingTwo).map(\.payloads.count) == [0, 1])
  let keepingNone = LogQueue(
    dir: dir, limits: LogQueue.Limits(batch: batchLimitBytes, queue: 0))
  #expect(
    try keepingNone.trim(beingSent: nil) == LogQueue.Dropped(lines: 0, payloads: 1, starts: 1))
}

/// The queue an app runs with has a bound, of several batches at their limit: a fifth such batch deletes the oldest.
@Test(.ownFolder) func anAppsQueueKeepsFourBatchesAtTheirLimit() throws {
  let dir = try temporaryDirectory()
  let names = (1...5).map { "176540000000\($0)-1-0-0-\(UUID().uuidString.lowercased()).batch" }
  for name in names {
    let file = dir.appending(path: name)
    try Data().write(to: file)
    // a hole of the size, as a trim reads names and sizes alone
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: UInt64(batchLimitBytes))
    try handle.close()
  }
  let queue = LogQueue(dir: dir)
  #expect(try queue.trim(beingSent: nil) == LogQueue.Dropped(lines: 1, payloads: 0, starts: 0))
  #expect(try batchNames(in: dir) == Array(names.dropFirst()))
}

/// A batch file this queue did not name (an older SDK's) is trimmed as a log batch of nothing, never trapping the app.
@Test(.ownFolder) func aBatchNameThisQueueDidNotWriteIsTrimmedWithoutTrapping() throws {
  let dir = try temporaryDirectory()
  try Data("{}".utf8).write(
    to: dir.appending(path: "1765400000000-3-0f8e1234-6c1d-4e5f-9a7b-2c3d4e5f6a7b.batch"))
  let queue = LogQueue(dir: dir, limits: LogQueue.Limits(batch: batchLimitBytes, queue: 0))
  #expect(try queue.trim(beingSent: nil) == LogQueue.Dropped(lines: 0, payloads: 0, starts: 0))
  #expect(try queue.batches() == [])
}

/// No batch past its limit is ever written, so none is sent that ingest would refuse for its size.
@Test(.ownFolder) func aBatchPastItsLimitIsNeverKept() throws {
  let queue = LogQueue(
    dir: try temporaryDirectory(), limits: LogQueue.Limits(batch: 4_096, queue: 16_384))
  _ = try queue.open(launch: launch("2.1"))
  #expect(
    try !queue.seal(
      .metricKitDiagnostic(
        API.MetricKitDiagnostic(payloadJSON: String(repeating: "x", count: 5000)))))
  _ = try queue.append(line(String(repeating: "y", count: 5000)))
  #expect(try queue.seal() == 1)
  #expect(try queue.batches() == [])
}

/// Lines are sealed before they pass half a batch's limit, so long lines are sent in more batches, not dropped.
@Test(.ownFolder) func linesPastHalfTheLimitAreSealedBeforeTheyPassIt() throws {
  let queue = LogQueue(dir: try temporaryDirectory())
  _ = try queue.open(launch: launch("2.1"))
  let quarter = String(repeating: "z", count: batchLimitBytes / 4)
  for _ in 0..<5 {
    #expect(try queue.append(line(quarter)) == 0)
  }
  #expect(try queue.seal() == 0)
  let batches = try sealed(queue)
  #expect(batches.map(\.logs.count) == [1, 1, 1, 1, 1])
  #expect(try queue.batches().allSatisfy { try Data(contentsOf: $0).count <= batchLimitBytes })
}

/// Lines are sealed before they pass half the batch's limit the queue was given, not ingest's: under a smaller one, three
/// lines of half of it go in three batches, none past it.
@Test(.ownFolder) func linesPastHalfTheGivenLimitAreSealedBeforeTheyPassIt() throws {
  let queue = LogQueue(
    dir: try temporaryDirectory(), limits: LogQueue.Limits(batch: 4_096, queue: 16_384))
  _ = try queue.open(launch: launch("2.1"))
  var tooLarge = 0
  for _ in 0..<3 {
    tooLarge += try queue.append(line(String(repeating: "z", count: 2_000)))
  }
  tooLarge += try queue.seal()
  #expect(tooLarge == 0)
  #expect(try sealed(queue).map(\.logs.count) == [1, 1, 1])
}

/// A launch outside the sample: its batches send no line of itself.
private func unsampled(_ version: String) -> API.Launch {
  var outside = launch(version)
  outside.sampled = false
  return outside
}

private let declined = API.BatchRecord.loggedError(
  API.LoggedError(
    at: Date(timeIntervalSince1970: 0.005), severity: .error, message: "card declined", count: 1,
    site: .swift(site)))

/// A problem outside the sample goes with its context while the batch fits its limit, and without it past that: the
/// problem is worth more than the lines before it, and a batch past its limit is never sent.
@Test(.ownFolder) func aContextThatWouldPassTheLimitIsLeftOutAndTheProblemSent() throws {
  for (lineCharacters, contextLines) in [(10, 3), (2_000, 0)] {
    let queue = LogQueue(
      dir: try temporaryDirectory(), limits: LogQueue.Limits(batch: 4_000, queue: 16_000))
    _ = try queue.open(launch: unsampled("2.2"))
    for _ in 0..<3 {
      _ = try queue.append(line(String(repeating: "x", count: lineCharacters)))
    }
    try queue.release(try #require(try queue.hold(declined), "the problem was held"), count: 1)
    let batches = try sealed(queue)
    #expect(batches.map(\.logs.count) == [contextLines], "lines of \(lineCharacters) characters")
    #expect(batches.flatMap(\.loggedErrors).map(\.message) == ["card declined"])
  }
}

/// A held problem's count, written 1, is rewritten at its release: the batch was written with room for the count's
/// widest, so no count carries it past its limit, where it would be dropped unsent. Each width of context is tried, so
/// one lands within a count's digits of the limit.
@Test(.ownFolder) func aCountedBatchStaysWithinItsLimit() throws {
  let limits = LogQueue.Limits(batch: 4_000, queue: 16_000)
  var past: [Int] = []
  for lineCharacters in 900...1_400 {
    let dir = try temporaryDirectory()
    let queue = LogQueue(dir: dir, limits: limits)
    _ = try queue.open(launch: unsampled("2.2"))
    for _ in 0..<3 {
      _ = try queue.append(line(String(repeating: "x", count: lineCharacters)))
    }
    if let held = try queue.hold(declined) {
      try queue.release(held, count: .max)
    }
    let sizes = try queue.batches().map { try Data(contentsOf: $0).count }
    if sizes.contains(where: { $0 > limits.batch }) {
      past.append(lineCharacters)
    }
    try FileManager.default.removeItem(at: dir)
  }
  #expect(past == [], "the widths of context whose counted batch passed its limit")
}

/// A logged error held, counted and written as a batch, then killed before its held file went: the next launch keeps
/// the batch with its count.
@Test(.ownFolder) func aCountedBatchOutlivesItsHeldFile() throws {
  let dir = try temporaryDirectory()
  let queue = LogQueue(dir: dir)
  _ = try queue.open(launch: unsampled("2.2"))
  let held = try #require(try queue.hold(declined), "the problem was held")
  let body = try Data(contentsOf: held)
  try queue.release(held, count: 3)
  try body.write(to: held)
  let next = LogQueue(dir: dir)
  _ = try next.open(launch: unsampled("2.2"))
  #expect(try sealed(next).flatMap(\.loggedErrors).map(\.count) == [3])
  #expect(
    try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".held") }
      == [])
}

/// What vigil refuses of a launch's sampling is never written, as a 400 deletes the batch and a problem with it: a
/// start or a line of itself outside the sample.
@Test(.ownFolder) func aBatchVigilWouldRefuseForItsSamplingIsNeverWritten() throws {
  let queue = LogQueue(dir: try temporaryDirectory())
  _ = try queue.open(launch: unsampled("2.2"))
  #expect(throws: LogQueue.Unsendable.self) { try queue.sealStart() }
  _ = try queue.append(line("a line of itself"))
  #expect(try queue.seal() == 0)
  #expect(try queue.batches() == [], "its lines go to the ring alone")
}
