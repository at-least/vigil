import Foundation
import Testing
import VigilWire

@testable import VigilSDK

private let atOnce = Date(timeIntervalSince1970: 0.01)

private func queue(
  _ dir: URL, limits: BatchQueue.Limits = .app, say: @escaping (String) -> Void = { _ in }
) -> BatchQueue { BatchQueue(dir: dir, limits: limits, say: say) }

private func opened(_ dir: URL, _ version: String = "2.1", at now: Date = atOnce) throws
  -> BatchQueue
{
  let opened = queue(dir)
  _ = try opened.open(launch: launch(version), at: now)
  return opened
}

extension BatchQueue {
  fileprivate func append(_ message: String) throws {
    try append(error(message), at: atOnce, now: atOnce)
  }
}

extension SealedBatch {
  /// What it holds of errors, by their messages.
  fileprivate var messages: [String] { records.errors.map(\.message) }
}

private func begun(_ name: String, span: Character, startMs: Int64 = 5) -> Begun {
  Begun(
    name: name, traceID: String(repeating: "1", count: 32),
    spanID: String(repeating: span, count: 16),
    startMs: startMs)
}

/// A process killed mid-write leaves a partial record: the next launch seals the whole ones before it under the launch that
/// wrote them, answers how many did not read, and starts its own.
@Test(.ownFolder) func aKilledLaunchsRecordsAreSealedUnderItsOwnLaunchByTheNext() throws {
  let dir = try temporaryDirectory()
  let first = try opened(dir)
  try first.append("a")
  try first.append("b")
  // ü is two bytes: a cut between them is no record either
  try append(
    Data(#"{"loggedError":"\#u{FC}"#.utf8).dropLast(), to: dir.appending(path: "current.records"))

  let second = queue(dir)
  #expect(try second.open(launch: launch("2.2"), at: atOnce) == 1)
  try second.append("c")
  try second.seal()
  let batches = try sealed(in: dir)
  #expect(batches.map(\.head.launch.version) == ["2.1", "2.1", "2.2", "2.2"])
  #expect(batches.map(\.head.launchStart) == [true, false, true, false])
  #expect(batches.map(\.messages) == [[], ["a", "b"], [], ["c"]])
  #expect(Set(batches.map(\.head.batchID)).count == 4, "each batch has its own id")
}

/// A record equal in every field to one just sealed is another record: what a killed launch left has the id of its own batch
/// in its first line, and is no part of the batch in the folder, whatever the records say.
@Test(.ownFolder) func aRecordEqualToOneJustSealedIsSealedByTheNextLaunch() throws {
  let dir = try temporaryDirectory()
  let killed = try opened(dir)
  try killed.append("a")
  try killed.seal()
  try killed.append("a")
  _ = try opened(dir, "2.2")
  let batches = try sealed(in: dir).filter { !$0.records.isEmpty }
  #expect(batches.map(\.messages) == [["a"], ["a"]])
  #expect(Set(batches.map(\.head.batchID)).count == 2, "each batch its own id")
}

/// A batch is the file its records were appended to, under the id written before the first of them and renamed: a kill at any
/// point leaves a record in one of the two, so the next launch seals no record a second time, under another id, by which vigil
/// would store both.
@Test(.ownFolder) func recordsThatAKilledLaunchHadSealedAreSealedNoSecondTime() throws {
  let dir = try temporaryDirectory()
  let killed = try opened(dir)
  try killed.append("a")
  let current = dir.appending(path: "current.records")
  let text = try Data(contentsOf: current)
  try killed.seal()
  #expect(!FileManager.default.fileExists(atPath: current.path), "what is not sealed")
  let batch = try #require(try killed.batches().last)
  #expect(try Data(contentsOf: batch) == text, "the batch, with the id it had before")
  _ = try opened(dir, "2.2")
  #expect(try sealed(in: dir).flatMap(\.messages) == ["a"])
}

/// What is pending is renamed and not read where each site came once, so a file that does not read is said once, as it is to
/// be sent.
@Test(.ownFolder) func aBatchWhoseSitesCameOnceIsRenamedAndNotRead() throws {
  let dir = try temporaryDirectory()
  let said = Said()
  let queue = queue(dir, say: { said.append($0) })
  _ = try queue.open(launch: launch("2.1"), at: atOnce)
  try queue.append("a")
  try cutLine("{\n", atTheEndOf: "current.records", in: dir)
  try queue.seal()
  #expect(said.lines == [])
  let file = try #require(try queue.batches().last)
  #expect(try queue.read(file, at: atOnce) == nil)
  _ = try queue.throwAway(file)
  #expect(
    said.lines == [
      "vigil could not read a record of \(file.lastPathComponent): not JSON: it ends too early"
    ])
}

/// A kill as the file of records was begun leaves no record, and no batch of none.
@Test(.ownFolder) func aHeadWithNoRecordIsNoBatch() throws {
  let dir = try temporaryDirectory()
  try opened(dir).append("a")
  let records = dir.appending(path: "current.records")
  let head = try #require(try Data(contentsOf: records).split(separator: newline).first)
  try Data(head + Data("\n{\"kind".utf8)).write(to: records)
  #expect(try queue(dir).open(launch: launch("2.2"), at: atOnce) == 1)
  #expect(try sealed(in: dir).map(\.head.launchStart) == [true, true])
}

/// A batch is what its file holds, the same id at each try, but for the time it is sent.
@Test(.ownFolder) func aBatchsFileSaysNothingOfWhenItIsSent() throws {
  let dir = try temporaryDirectory()
  let queue = try opened(dir)
  try queue.append("a")
  try queue.seal()
  let file = try #require(try queue.batches().last)
  #expect(try !String(contentsOf: file, encoding: .utf8).contains("sentAt"))
  let batch = try #require(try queue.read(file, at: atOnce))
  let tries = [1.0, 2.0].map { batch.sent(at: Date(timeIntervalSince1970: $0)) }
  #expect(tries.map(\.sentAt.timeIntervalSince1970) == [1, 2])
  var second = tries[1]
  second.sentAt = tries[0].sentAt
  #expect(second == tries[0])
}

/// Batches are sent in this order, a later launch's after those the launches before left.
@Test(.ownFolder) func batchesAreOldestFirstAcrossLaunches() throws {
  let dir = try temporaryDirectory()
  let first = try opened(dir)
  for n in 0..<20 {
    try first.append("\(n)")
    try first.seal()
  }
  let second = try opened(dir, "2.2")
  try second.append("20")
  try second.seal()
  #expect(try sealed(in: dir).flatMap(\.messages) == (0...20).map { "\($0)" })
}

/// A phone back after days has thousands of batches: the folder is listed once as the tick trims and once more as those are
/// gone, which finds what was sealed meanwhile, and not for each batch.
@Test(.ownFolder) func aThousandBatchesAreTakenByTwoListings() throws {
  let dir = try temporaryDirectory()
  var listings = 0
  let queue = BatchQueue(
    dir: dir, say: { _ in },
    list: {
      listings += 1
      return try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
    })
  _ = try queue.open(launch: launch("2.1"), at: atOnce)
  let all = (1...1_000).map { "\($0)" } + ["sealed after the tick"]
  for message in all {
    if message == all.last {
      listings = 0
      _ = try queue.trim(beingSent: nil)
    }
    try queue.append(message)
    try queue.seal()
  }
  var taken: [String] = []
  while taken.count < all.count, let file = try queue.takeOldest() {
    taken += try #require(try queue.read(file, at: atOnce)).messages
    try FileManager.default.removeItem(at: file)
  }
  #expect(taken == all)
  #expect(listings == 2)
}

/// What a tick lists for the sends after it has neither the batch that is being sent, whose answer deletes it, nor one that
/// the trim deleted.
@Test(.ownFolder) func whatATickListsIsNeitherBeingSentNorGone() throws {
  let dir = try temporaryDirectory()
  let first = try opened(dir)
  try FileManager.default.removeItem(at: try #require(try first.batches().first))
  for n in 1...4 {
    try first.append("\(n)")
    try first.seal()
  }
  let files = try first.batches()
  let size = try Data(contentsOf: files[0]).count
  let keepingThree = queue(dir, limits: BatchQueue.Limits(batch: batchLimitBytes, queue: 3 * size))
  #expect(try keepingThree.trim(beingSent: files[0]) == [.batches: 1])
  #expect(try keepingThree.takeOldest()?.lastPathComponent == files[2].lastPathComponent)
}

/// What is sealed later is later in the queue, over launches too, whatever the device's clock says: a trim keeps the newer.
@Test(.ownFolder) func whatIsSealedLaterIsLaterWhateverAClockSaid() throws {
  let dir = try temporaryDirectory()
  _ = try opened(dir, at: Date(timeIntervalSince1970: 9_000_000_000))
  let next = try opened(dir, "2.2")
  #expect(try sealed(in: dir).map(\.head.launch.version) == ["2.1", "2.2"])
  let newest = try #require(try next.batches().last)
  let limits = BatchQueue.Limits(
    batch: batchLimitBytes, queue: try Data(contentsOf: newest).count)
  #expect(try queue(dir, limits: limits).trim(beingSent: nil) == [.batches: 1])
  #expect(try batchNames(in: dir) == [newest.lastPathComponent])
}

/// An app's queue holds several batches of a batch's limit, as two payloads handed over together are.
@Test func anAppsQueueKeepsFourBatchesAtTheirLimit() {
  #expect(BatchQueue.Limits.app.batch == batchLimitBytes)
  #expect(BatchQueue.Limits.app.queue == 4 * batchLimitBytes)
}

/// An operation whose record is written and that a kill left in `operations.running` ended once: the next launch records it
/// no second time, as vigil would count both.
@Test(.ownFolder) func anOperationThatIsRecordedIsNotRecordedAsNotEndedToo() throws {
  let dir = try temporaryDirectory()
  let killed = try opened(dir)
  let ended = begun("pay", span: "2")
  try killed.begin(ended)
  try killed.begin(begun("sync", span: "3"))
  try killed.append(
    .operation(ended.record(End(outcome: .ok, word: nil), durationMs: 1, before: [])), at: atOnce,
    now: atOnce)
  // killed before ended() wrote operations.running anew
  _ = try opened(dir, "2.2")
  let operations = try sealed(in: dir).flatMap(\.records).operations
  #expect(operations.map(\.name) == ["pay", "sync"])
  #expect(operations.map(\.word) == [nil, "not_ended"])
}

/// An operation begun whose line a kill cut is counted, as nothing of it can be recorded.
@Test(.ownFolder) func aRunningOperationThatCannotBeReadIsCounted() throws {
  let dir = try temporaryDirectory()
  try opened(dir).begin(begun("sync", span: "2"))
  try cutLine(#"{"name":"sy"#, atTheEndOf: "operations.running", in: dir)
  #expect(try queue(dir).open(launch: launch("2.2"), at: atOnce) == 1)
  #expect(try sealed(in: dir).flatMap(\.records).operations.map(\.name) == ["sync"])
}

/// A launch file that does not read (an earlier SDK's, a corrupt disk) leaves what that launch never ended under the launch
/// that runs, and the queue opens.
@Test(.ownFolder) func aLaunchThatDoesNotReadLeavesItsOperationsToTheOneThatRuns() throws {
  let dir = try temporaryDirectory()
  try opened(dir).begin(begun("sync", span: "2"))
  try Data(#"{"install_id":"install-1"}"#.utf8).write(to: dir.appending(path: "current.launch"))
  let said = Said()
  #expect(
    try queue(dir, say: { said.append($0) }).open(launch: launch("2.2"), at: atOnce) == 0)
  #expect(
    said.lines == ["vigil could not read current.launch, the launch before: installID: missing"])
  let batch = try #require(try sealed(in: dir).first { !$0.records.isEmpty })
  #expect(batch.head.launch.version == "2.2")
}

/// A batch that began more than 7 days ago is not sent: vigil takes no record of it. One of 7 days is.
@Test(.ownFolder) func aBatchOfMoreThanSevenDaysAgoIsNotRead() throws {
  let said = Said()
  let queue = queue(try temporaryDirectory(), say: { said.append($0) })
  _ = try queue.open(launch: launch("2.1"), at: atOnce)
  let file = try #require(try queue.batches().first)
  let sevenDays: TimeInterval = 7 * 24 * 60 * 60
  #expect(try queue.read(file, at: atOnce + sevenDays)?.head.launchStart == true)
  #expect(try queue.read(file, at: atOnce + sevenDays + 0.001) == nil)
  #expect(
    said.lines == [
      "vigil deletes the batch 0000000000001.batch unsent: it is of more than 7 days ago"
    ])
}

/// A process killed mid-write leaves the `.tmp` it was writing, up to a batch's size, which nothing reads: the next launch
/// deletes it.
@Test(.ownFolder) func aLaunchDeletesTheTemporaryFilesAKillLeft() throws {
  let dir = try temporaryDirectory()
  try Data("{".utf8).write(to: dir.appending(path: "0000000000001.batch.tmp"))
  _ = try opened(dir)
  #expect(try files(in: dir, endingIn: ".tmp") == [])
}

/// A file is replaced whole by a rename and never written into, so a process killed mid-write leaves the old file: writing
/// into this read-only file would fail.
@Test(.ownFolder) func aWriteReplacesTheFileByRenameAndNeverWritesIntoIt() throws {
  let dir = try temporaryDirectory()
  let file = dir.appending(path: "current.launch")
  try Data("old".utf8).write(to: file)
  try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
  try writeAtomically(Data("new".utf8), to: file)
  #expect(try String(contentsOf: file, encoding: .utf8) == "new")
  #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["current.launch"])
}

/// The largest records that the SDK writes are each a batch under vigil's limit: an error that ends a batch about to be
/// sealed, and the lines for support, the ring being full.
@Test(.ownFolder) func theLargestRecordsAreABatchUnderTheLimit() throws {
  let dir = try temporaryDirectory()
  let ring = Ring(file: dir.appending(path: "ring.lines"), say: { _ in })
  _ = try ring.open()
  // the widest that JSON writes a byte: six
  let wide = { String(repeating: "\u{1}", count: $0) }
  for _ in 0..<100 { try ring.append(line(wide(1_000))) }
  let before = try ring.last()
  #expect(before.count == linesBefore)
  let pairs = (10..<(10 + maxAttributes)).map { (wide(126) + "\($0)", wide(1_024)) }
  let largest = API.AppRecord.loggedError(
    API.AppError(
      at: atOnce, severity: .error, message: wide(maxMessageBytes),
      attributes: attributes(of: Dictionary(uniqueKeysWithValues: pairs)), count: .max,
      site: .swift(site), traceID: wide(32), spanID: wide(16), before: before))
  let lines = API.AppRecord.lines(
    API.KeptLines(at: atOnce, lines: try ring.all().lines, leftOut: 0))
  let head = BatchHead(batchID: installA, launch: launch("2.1"), launchStart: false, beganAtMs: 1)
  for (record, beside) in [(largest, BatchQueue.sealBytes), (lines, 0)] {
    let sent = SealedBatch(head: head, records: [record]).sent(at: atOnce)
    let bytes = try OneRPCWire.json(of: sent, nameOfTheWhole: "the batch").count + beside
    #expect(bytes <= batchLimitBytes)
  }
}

/// A diagnostic whose lines would carry its batch past the limit goes without them, as it is worth more, and one that is past
/// it by itself is never written.
@Test(.ownFolder) func aDiagnosticGoesWithoutTheLinesThatHaveNoRoom() throws {
  let dir = try temporaryDirectory()
  let queue = queue(dir, limits: BatchQueue.Limits(batch: 4_000, queue: 16_000))
  _ = try queue.open(launch: launch("2.1"), at: atOnce)
  let diagnostic = { (bytes: Int) in
    API.AppDiagnostic(
      at: atOnce,
      diagnostic: API.MetricKitDiagnostic(payloadJSON: String(repeating: "x", count: bytes)),
      before: [line(String(repeating: "y", count: 1_000))])
  }
  #expect(try queue.seal(diagnostic(100)))
  #expect(try queue.seal(diagnostic(3_000)))
  #expect(try !queue.seal(diagnostic(4_000)))
  #expect(
    try sealed(in: dir).flatMap(\.records).compactMap(\.diagnostic).map(\.before.count) == [1, 0])
}

/// An operation of a process that lived for days would take the others of its batch with it.
@Test(.ownFolder) func anOperationTooOldForVigilIsCountedAndLeavesTheOthersTheirBatch() throws {
  let dir = try temporaryDirectory()
  let day: Int64 = 24 * 60 * 60 * 1_000
  let killed = try opened(dir)
  try killed.begin(begun("old", span: "2", startMs: 0))
  try killed.begin(begun("new", span: "3", startMs: 8 * day))
  let next = queue(dir)
  let now = Date(timeIntervalSince1970: Double(8 * day) / 1_000 + 60)
  #expect(try next.open(launch: launch("2.2"), at: now) == 1)
  #expect(try sealed(in: dir).flatMap(\.records).operations.map(\.name) == ["new"])
}

/// What a killed launch left counts toward the most records of a batch.
@Test(.ownFolder) func aKilledLaunchsBatchHoldsNoMoreThanABatchsRecords() throws {
  let dir = try temporaryDirectory()
  let killed = try opened(dir)
  for n in 1..<BatchQueue.maxRecordsPerBatch { try killed.append("\(n)") }
  try killed.begin(begun("sync", span: "2"))
  try killed.begin(begun("checkout", span: "3"))
  _ = try opened(dir, "2.2")
  #expect(try sealed(in: dir).map(\.records.count) == [0, 100, 1, 0])
}

extension BatchQueue {
  fileprivate func count(_ what: API.DroppedKind, _ count: Int, at time: Date = atOnce) throws {
    try append(.dropped(API.Dropped(at: time, what: what, count: count)), at: time, now: time)
  }
}

extension SealedBatch {
  /// What it counts as thrown away, each as `what count`.
  fileprivate var counts: [String] {
    records.compactMap(\.dropped).map { "\($0.what.rawValue) \($0.count)" }
  }
}

/// What the next launch does until it could not write `cutWrite`, as a kill there leaves it: a folder stands where the
/// write's temporary file goes, which the listing leaves out so that the launch does not delete it first.
private func killed(atItsWriteOf cutWrite: String, in dir: URL) throws {
  let inTheWay = dir.appending(path: "\(cutWrite).tmp")
  try FileManager.default.createDirectory(
    at: inTheWay.appending(path: "file"), withIntermediateDirectories: true)
  let queue = BatchQueue(
    dir: dir, say: { _ in },
    list: {
      try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent != inTheWay.lastPathComponent }
    })
  _ = try #require(throws: (any Error).self) {
    try queue.open(launch: launch("2.2"), at: atOnce)
  }
  try FileManager.default.removeItem(at: inTheWay)
}

/// The records of a killed launch, the last of a full batch one whose operation is still in `operations.running`.
private func killedAtTheRecordThatFillsItsBatch(_ dir: URL) throws {
  let killed = try opened(dir)
  for n in 1..<BatchQueue.maxRecordsPerBatch { try killed.append("\(n)") }
  let ended = begun("pay", span: "2")
  try killed.begin(ended)
  try killed.begin(begun("sync", span: "3"))
  try killed.append(
    .operation(ended.record(End(outcome: .ok, word: nil), durationMs: 1, before: [])), at: atOnce,
    now: atOnce)
}

/// A kill between the record that fills a batch and its seal adds no other to the batch.
@Test(.ownFolder) func aKillBeforeAFullBatchIsSealedAddsNoRecordToIt() throws {
  let dir = try temporaryDirectory()
  try killedAtTheRecordThatFillsItsBatch(dir)
  _ = try opened(dir, "2.2")
  #expect(try sealed(in: dir).map(\.records.count) == [0, 100, 1, 0])
}

/// Nor is one added to a batch that a kill left full by its bytes.
@Test(.ownFolder) func aKillBeforeABatchFullByItsBytesIsSealedAddsNoRecordToIt() throws {
  let dir = try temporaryDirectory()
  let killed = try opened(dir)
  try killed.append(String(repeating: "x", count: BatchQueue.sealBytes))
  try killed.begin(begun("sync", span: "2"))
  _ = try opened(dir, "2.2")
  #expect(try sealed(in: dir).map(\.records.count) == [0, 1, 1, 0])
}

/// An operation that is recorded leaves `operations.running` before its record is sealed: a kill between the two has the
/// launch after it record none a second time.
@Test(.ownFolder) func aKillAsAFullBatchIsSealedRecordsNoOperationTwice() throws {
  let dir = try temporaryDirectory()
  try killedAtTheRecordThatFillsItsBatch(dir)
  try killed(atItsWriteOf: "operations.running", in: dir)
  _ = try opened(dir, "2.3")
  let operations = try sealed(in: dir).flatMap(\.records).operations
  #expect(operations.map(\.name) == ["pay", "sync"])
  #expect(operations.map(\.word) == [nil, "not_ended"])
}

/// Counts that launch after launch leaves alone make no batch: they join each other, and go with the first record of a
/// later launch, under that launch and as of then.
@Test(.ownFolder) func countsLeftAloneWaitOverLaunchesForARecord() throws {
  let dir = try temporaryDirectory()
  try opened(dir).count(.lines, 3)
  let later = Date(timeIntervalSince1970: 0.02)
  for n in 1...5 { try opened(dir, "2.2.\(n)", at: later).count(.batches, 1, at: later) }
  let last = try opened(dir, "2.3", at: later)
  #expect(try last.batches().count == 7, "the starts alone")
  #expect(try sealed(in: dir).flatMap(\.records).isEmpty, "with no record")
  let at = Date(timeIntervalSince1970: 0.03)
  try last.append(error("a", at: at), at: at, now: at)
  try last.seal()
  let batch = try #require(try sealed(in: dir).last)
  #expect(batch.head.launch.version == "2.3")
  #expect(batch.head.beganAtMs == 30)
  #expect(batch.counts == ["lines 3", "batches 5"])
  #expect(batch.records.count == 3)
}

/// A kill before or after the counts become the next launch's leaves each of them once.
@Test(.ownFolder, arguments: ["current.records", "current.launch"])
func aKillAsCountsAreTakenOverLeavesEachOnce(cutWrite: String) throws {
  let dir = try temporaryDirectory()
  try opened(dir).count(.lines, 3)
  try killed(atItsWriteOf: cutWrite, in: dir)
  try opened(dir, "2.3").seal()
  #expect(try sealed(in: dir).flatMap(\.counts) == ["lines 3"])
}

/// Counts alone are one of each kind, however many came, so that they never fill a batch.
@Test(.ownFolder) func countsAloneAreOneOfEachKind() throws {
  let dir = try temporaryDirectory()
  let queue = try opened(dir)
  for _ in 0..<BatchQueue.maxRecordsPerBatch {
    try queue.count(.lines, 2)
    try queue.count(.records, 1)
    try queue.sealIfFull()
  }
  #expect(try queue.batches().count == 1, "the start alone")
  try queue.seal()
  #expect(try sealed(in: dir).last?.counts == ["lines 200", "records 100"])
}

/// Counts that a killed launch left days ago take no operation of its with them that began since: they are as of then.
@Test(.ownFolder) func oldCountsLeaveAnOperationNotEndedItsBatch() throws {
  let dir = try temporaryDirectory()
  let eightDays: Int64 = 8 * 24 * 60 * 60 * 1_000
  let killed = try opened(dir)
  try killed.count(.lines, 3)
  try killed.begin(begun("sync", span: "2", startMs: eightDays))
  try killed.begin(begun("checkout", span: "3", startMs: eightDays))
  let now = date(ofMilliseconds: eightDays + 60_000)
  let next = queue(dir)
  _ = try next.open(launch: launch("2.2"), at: now)
  let left = try #require(try next.read(try next.batches()[1], at: now))
  #expect(left.head.beganAtMs == eightDays)
  #expect(left.counts == ["lines 3"])
  #expect(left.records.operations.map(\.name) == ["sync", "checkout"])
}

/// A batch that held counts alone is none that was lost: its counts go on as they were.
@Test(.ownFolder) func aBatchOfCountsAloneIsNoBatchLost() throws {
  let dir = try temporaryDirectory()
  let queue = try opened(dir)
  try queue.count(.lines, 3)
  try queue.seal()
  let files = try queue.batches()
  #expect(try queue.throwAway(files[1]) == [.lines: 3])
  #expect(try queue.throwAway(files[0]) == [.batches: 1])
}

private let eightDaysMs: Int64 = 8 * 24 * 60 * 60 * 1_000

extension BatchQueue {
  /// The batches that wait and are sent at `now`, and what is counted for those that are not.
  fileprivate func sentAndNot(at now: Date) throws -> (sent: [SealedBatch], not: ThrownAway) {
    var sent: [SealedBatch] = []
    var not: ThrownAway = [:]
    for file in try batches() {
      if let batch = try read(file, at: now) {
        sent.append(batch)
      } else {
        not.merge(try throwAway(file), uniquingKeysWith: +)
      }
    }
    return (sent, not)
  }
}

/// How the test below makes what the launch before left one that vigil is not sent.
enum NotSent: CaseIterable, Sendable {
  case itsHeadDoesNotRead, aRecordDoesNotRead, itBeganTooLongAgo
}

/// What the launch before left and vigil is not sent goes by itself, and is counted: the operations that never ended are a
/// batch of their own.
@Test(.ownFolder, arguments: NotSent.allCases)
func whatIsNotSentOfTheLaunchBeforeTakesNoOperationNotEndedWithIt(why: NotSent) throws {
  let dir = try temporaryDirectory()
  let now = date(ofMilliseconds: eightDaysMs + 60_000)
  let killed = try opened(dir, at: now)
  try killed.append("a")
  switch why {
  case .itsHeadDoesNotRead:
    let current = dir.appending(path: "current.records")
    let lines = try Data(contentsOf: current).split(separator: newline)
    try Data("{}\n".utf8 + lines[1] + [newline]).write(to: current)
  case .aRecordDoesNotRead: try cutLine("{}\n", atTheEndOf: "current.records", in: dir)
  case .itBeganTooLongAgo: break
  }
  try killed.begin(begun("sync", span: "2", startMs: eightDaysMs))
  try killed.begin(begun("checkout", span: "3", startMs: eightDaysMs))
  let next = queue(dir)
  #expect(try next.open(launch: launch("2.2"), at: now) == 0)
  let (sent, not) = try next.sentAndNot(at: now)
  #expect(sent.flatMap(\.records).operations.map(\.name) == ["sync", "checkout"])
  #expect(sent.filter { !$0.records.isEmpty }.map(\.head.launch.version) == ["2.1"])
  #expect(not == [.batches: 1])
}

/// An operation whose record stands in what is not sent ended as that says: it is no failure too.
@Test(.ownFolder, arguments: [eightDaysMs, 5])
func anOperationRecordedInWhatIsNotSentIsNotRecordedAsNotEnded(startMs: Int64) throws {
  let dir = try temporaryDirectory()
  let now = date(ofMilliseconds: eightDaysMs + 60_000)
  let killed = try opened(dir, at: now)
  let pay = begun("pay", span: "2", startMs: startMs)
  try killed.begin(pay)
  let at = date(ofMilliseconds: startMs)
  try killed.append(
    .operation(pay.record(End(outcome: .ok, word: nil), durationMs: 1, before: [])), at: at, now: at
  )
  if startMs == eightDaysMs { try cutLine("{}\n", atTheEndOf: "current.records", in: dir) }
  try killed.begin(begun("sync", span: "3", startMs: eightDaysMs))
  let next = queue(dir)
  #expect(try next.open(launch: launch("2.2"), at: now) == 0)
  let sent = try next.sentAndNot(at: now).sent
  #expect(sent.flatMap(\.records).operations.map(\.name) == ["sync"])
}

/// Counts that wait in a file that no longer reads take no record with them, and that it does not read is said once.
@Test(.ownFolder) func countsThatDoNotReadLeaveANewRecordItsBatch() throws {
  let dir = try temporaryDirectory()
  let said = Said()
  let queue = queue(dir, say: { said.append($0) })
  _ = try queue.open(launch: launch("2.1"), at: atOnce)
  try queue.count(.lines, 3)
  try cutLine("{}\n", atTheEndOf: "current.records", in: dir)
  try queue.append("a")
  try queue.seal()
  #expect(try queue.sentAndNot(at: atOnce).sent.flatMap(\.messages) == ["a"])
  #expect(said.lines.count == 1, "\(said.lines)")
}

/// Writes `number` for each of `fields` in the file `name`.
private func write(_ number: Int64, for fields: [String], in name: String, of dir: URL) throws {
  let file = dir.appending(path: name)
  var text = try String(contentsOf: file, encoding: .utf8)
  for field in fields {
    text.replace(try Regex("\"\(field)\":[0-9]+"), with: "\"\(field)\":\(number)")
  }
  try Data(text.utf8).write(to: file)
}

/// The first and the last millisecond of the years that vigil takes a time in.
private let firstTimeMs: Int64 = -377_705_116_800_000
private let lastTimeMs: Int64 = 253_402_300_799_999

/// A time on the disk that cannot be one, near the ends of what an Int64 holds among them, ends no process: what it stands in
/// does not read, which is said and counted.
@Test(
  .ownFolder, arguments: [.min, .min + 11, firstTimeMs - 1, lastTimeMs + 1, .max] as [Int64])
func aTimeThatCannotBeOneDoesNotRead(time: Int64) throws {
  let dir = try temporaryDirectory()
  let killed = try opened(dir)
  try killed.append("a")
  try killed.begin(begun("sync", span: "2"))
  try write(time, for: ["beganAtMs"], in: "current.records", of: dir)
  try write(time, for: ["startMs"], in: "operations.running", of: dir)
  let said = Said()
  let next = queue(dir, say: { said.append($0) })
  let lost = try next.open(
    launch: launch("2.2"), at: atOnce, previousLines: [line("a", at: date(ofMilliseconds: -1))])
  #expect(lost == 1, "the operation")
  let (sent, not) = try next.sentAndNot(at: atOnce)
  #expect(sent.flatMap(\.records).isEmpty)
  #expect(not == [.batches: 1])
  let why =
    "expected a time as the milliseconds since 1970, in the years -9999 to 9999, found another number"
  #expect(
    said.lines == [
      "vigil could not read a line of operations.running: startMs: \(why)",
      "vigil could not read the head of 0000000000002.batch: beganAtMs: \(why)",
    ])
}

/// The times that the SDK reads of its own files are those that vigil takes: the first and the last of them read, and each is
/// one that a record is written with, where the one beside it is not.
@Test(.ownFolder, arguments: [(firstTimeMs, firstTimeMs - 1), (lastTimeMs, lastTimeMs + 1)])
func theTimesOfTheDiskAreThoseOfTheAPI(time: Int64, beside: Int64) throws {
  let dir = try temporaryDirectory()
  let queue = queue(dir)
  _ = try queue.open(launch: launch("2.1"), at: date(ofMilliseconds: time))
  let file = try #require(try queue.batches().first)
  #expect(try queue.read(file, at: date(ofMilliseconds: time))?.head.beganAtMs == time)
  _ = try jsonLine(line("a", at: date(ofMilliseconds: time)))
  #expect(throws: OneRPCMisfit.self) {
    try jsonLine(line("a", at: date(ofMilliseconds: beside)))
  }
}

/// Counts whose sum no Int holds end no process, whichever way they are added up: they are the most that one holds.
@Test(.ownFolder) func countsPastWhatAnIntHoldsAreTheMostItHolds() throws {
  let dir = try temporaryDirectory()
  let killed = try opened(dir)
  try killed.count(.lines, 3)
  try write(.max, for: ["count"], in: "current.records", of: dir)
  let next = try opened(dir, "2.2")
  try next.count(.lines, 5)
  // beside a record each stands by itself
  try next.append("a")
  try next.count(.lines, 5)
  try next.seal()
  let batch = try #require(try next.batches().last)
  #expect(try next.read(batch, at: atOnce)?.counts == ["lines \(Int.max)", "lines 5"])
  #expect(try next.throwAway(batch) == [.lines: .max, .batches: 1])
}

/// Nor do counts that several batches of a queue hold.
@Test(.ownFolder) func countsOfBatchesTrimmedTogetherAreTheMostAnIntHolds() throws {
  let dir = try temporaryDirectory()
  let queue = try opened(dir)
  for _ in 0..<2 {
    try queue.count(.lines, .max)
    try queue.seal()
  }
  let none = BatchQueue(
    dir: dir, limits: BatchQueue.Limits(batch: batchLimitBytes, queue: 0), say: { _ in })
  #expect(try none.trim(beingSent: nil) == [.lines: .max, .batches: 1])
}

/// Nor does a batch that is thrown away with a count of batches in it, beside which it is one more.
@Test(.ownFolder) func aBatchBesideTheMostBatchesAnIntHoldsIsNoOneMore() throws {
  let queue = try opened(try temporaryDirectory())
  try queue.count(.batches, .max)
  try queue.append("a")
  try queue.seal()
  let batch = try #require(try queue.batches().last)
  #expect(try queue.throwAway(batch) == [.batches: .max])
}

/// A count under 0 is none: it does not read, as it would take from the others.
@Test(.ownFolder) func aCountUnderNoneDoesNotRead() throws {
  let dir = try temporaryDirectory()
  let killed = try opened(dir)
  try killed.count(.lines, 3)
  try write(.min, for: ["count"], in: "current.records", of: dir)
  let said = Said()
  let next = queue(dir, say: { said.append($0) })
  #expect(try next.open(launch: launch("2.2"), at: atOnce) == 0)
  #expect(try next.sentAndNot(at: atOnce).not == [.batches: 1])
  #expect(
    said.lines == [
      "vigil could not read a record of 0000000000002.batch: dropped.count: expected a number of 0 or more, "
        + "found one under 0"
    ])
}
