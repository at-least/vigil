import Blobs
import Domain
import Foundation
import Symbolicate
import Synchronization
import Testing
import VigilHarness
import VigilWire

@testable import Ingest
@testable import Service
@testable import Store

private let shop = ProjectID(rawValue: 1)
private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let mapID = String(repeating: "7", count: 64)

/// Begins a reading that has its turn once `count` wait.
private func waiting(
  _ turn: ReadingTurn, _ count: Int, _ read: @escaping @Sendable () -> Void
) async throws -> Task<Void, any Error> {
  let task = Task { try await turn.taking(waiting: nil) { read() } }
  try await expectWaiting(turn, count)
  return task
}

private func expectWaiting(_ turn: ReadingTurn, _ count: Int) async throws {
  let isWaiting = try await becomesTrue { await turn.waiting == count }
  try #require(isWaiting)
}

/// Runs `body` while a reading has the turn, which ends after it.
private func whileOneIsRead(_ turn: ReadingTurn, _ body: () async throws -> Void) async throws {
  let (isRead, begun) = AsyncStream<Never>.makeStream()
  let (mayEnd, end) = AsyncStream<Never>.makeStream()
  let first = Task {
    try await turn.taking(waiting: nil) {
      begun.finish()
      for await _ in mayEnd {}
    }
  }
  for await _ in isRead {}
  let ran: Result<Void, any Error>
  do { ran = .success(try await body()) } catch { ran = .failure(error) }
  end.finish()
  try await first.value
  try ran.get()
}

/// One reads at a time, the others after it in the order they asked, and a reading that failed leaves its turn.
@Test func readingsHaveTheirTurnOneAtATimeInTheOrderTheyAsked() async throws {
  struct Failed: Error {}
  let turn = ReadingTurn()
  let read = Mutex<[Int]>([])
  let last = 3
  var tasks: [Task<Void, any Error>] = []
  try await whileOneIsRead(turn) {
    for number in 1...last {
      tasks.append(try await waiting(turn, number) { read.withLock { $0.append(number) } })
    }
    let readBefore = read.withLock { $0 }
    #expect(readBefore == [])
  }
  for task in tasks { try await task.value }
  #expect(read.withLock { $0 } == Array(1...last))
  await #expect(throws: Failed.self) { try await turn.taking(waiting: nil) { throw Failed() } }
  #expect(try await turn.taking(waiting: nil) { 1 } == 1)
}

/// A stop ends each wait at once, and lets the reading under way end. One that would wait after it does not begin to.
@Test func aStopEndsTheWaitsAndNotTheReading() async throws {
  let turn = ReadingTurn()
  try await whileOneIsRead(turn) {
    let waits = [
      try await waiting(turn, 1) { Issue.record("read after the stop") },
      try await waiting(turn, 2) { Issue.record("read after the stop") },
    ]
    await turn.stop()
    for wait in waits { await #expect(throws: NoTurn.stopping) { try await wait.value } }
    await #expect(throws: NoTurn.stopping) { try await turn.taking(waiting: nil) {} }
  }
}

/// A wait that is over, by its bound or by the end of its caller's task, leaves the queue and takes no one's place.
@Test func aWaitThatIsOverLeavesTheTurnToTheNext() async throws {
  let turn = ReadingTurn()
  let read = Mutex(false)
  var next: Task<Void, any Error>?
  try await whileOneIsRead(turn) {
    let cancelled = try await waiting(turn, 1) {
      Issue.record("read though its task was cancelled")
    }
    next = try await waiting(turn, 2) { read.withLock { $0 = true } }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    let atMost: Duration = .milliseconds(1)
    await #expect(throws: NoTurn.waited(atMost: atMost)) {
      try await turn.taking(waiting: atMost) { Issue.record("read though its wait was over") }
    }
    try await expectWaiting(turn, 1)
  }
  try await next?.value
  #expect(read.withLock { $0 })
}

/// A batch of a crash of a build whose mapping is `mapID`'s, or that names none.
private func crash(_ pid: Int, ofRenamed: Bool) throws -> PlannedBatch {
  let file = ofRenamed ? "r8-map-id-\(mapID)" : "Cart.kt"
  return try appBatch([
    exit(pid, stack: "java.lang.IllegalStateException: gone\n\tat a.b.c(\(file):1)\n")
  ])
}

/// The one frame of the report read by `step`, as text.
private func namedFrame(_ step: WorkerStep?) -> String? {
  guard case .symbolicated(_, let read, _, _)? = step else { return nil }
  return read.resolved.exceptions.first?.frames.first.map { String(describing: $0) }
}

/// A report that names no stored file is read while another's files are, and one that names a stored one has its turn, with the
/// file that an upload before it put in the place of the first.
@Test func aReportOfNoStoredFileWaitsForNoTurnAndAnotherReadsTheFileThatStandsAtItsTurn()
  async throws
{
  try await withService { service, _, _ in
    try await store(mapping(mapID, "app.First -> a.b:\n    void save() -> c\n"), in: service)
    try await whileOneIsRead(service.readingTurn) {
      _ = try await service.ingest(try crash(1, ofRenamed: false), project: shop, now: now)
      #expect(namedFrame(try await service.symbolicateNext(now: now)) != nil)
    }
    _ = try await service.ingest(try crash(2, ofRenamed: true), project: shop, now: now)
    var between: Task<Void, any Error>?
    var reading: Task<WorkerStep?, any Error>?
    try await whileOneIsRead(service.readingTurn) {
      let uploading = Task {
        _ = try await store(
          mapping(mapID, "app.Second -> a.b:\n    void save() -> c\n"), in: service)
      }
      try await expectWaiting(service.readingTurn, 1)
      // an upload's rows are written once its turn is over: a reading between the two ends once they are
      between = Task {
        try await service.readingTurn.taking(waiting: nil) { try await uploading.value }
      }
      try await expectWaiting(service.readingTurn, 2)
      reading = Task { try await service.symbolicateNext(now: now) }
      try await expectWaiting(service.readingTurn, 3)
    }
    try await between?.value
    let named = namedFrame(try await reading?.value)
    #expect(named?.contains("app.Second") == true, "\(named ?? "nothing")")
  }
}

/// A queue of either lets the other in after the reading under way: whoever is read next asked before the one that asks again.
@Test func aQueueOfReportsAndUploadsAreReadInTurns() async throws {
  let turn = ReadingTurn()
  let read = Mutex<[String]>([])
  /// Reads as the worker does, and as release steps do: the next once the one before it ended.
  func queue(_ name: String) -> Task<Void, any Error> {
    Task {
      for _ in 0..<3 {
        try await turn.taking(waiting: nil) {
          read.withLock { $0.append(name) }
          // the other queue asks by the time that this reading ends, but once it has no more to read
          _ = try await becomesTrue {
            let readOfTheOther = read.withLock { read in read.count { $0 != name } }
            let isWaiting = await turn.waiting > 0
            return isWaiting || readOfTheOther == 3
          }
        }
      }
    }
  }
  let queues = [queue("report"), queue("upload")]
  for queue in queues { try await queue.value }
  let order = read.withLock { $0 }
  #expect(order.count == 6)
  #expect(zip(order, order.dropFirst()).allSatisfy { $0 != $1 }, "\(order)")
}

/// An upload whose turn does not come in time ends, and nothing of it stays.
@Test func anUploadWaitsNoLongerThanItsBoundAndLeavesNoFile() async throws {
  try await withService { service, _, _ in
    let atMost: Duration = .milliseconds(1)
    let hasty = Service(store: service.store, blobs: service.blobs, uploadWaits: atMost)
    try await whileOneIsRead(hasty.readingTurn) {
      await #expect(throws: NoTurn.waited(atMost: atMost)) {
        try await store(mapping("0a"), in: hasty)
      }
      let left = try symbolFiles(hasty)
      #expect(left == [])
    }
    #expect(try await store(mapping("0a"), in: hasty).count == 1)
  }
}

/// A stop leaves a report that waits for its turn as it was: due, with no reading of its that ended vigil.
@Test func aStopLeavesAReportThatWaitsForItsTurnDue() async throws {
  try await withService { service, _, _ in
    try await store(mapping(mapID, "app.First -> a.b:\n"), in: service)
    _ = try await service.ingest(try crash(1, ofRenamed: true), project: shop, now: now)
    try await whileOneIsRead(service.readingTurn) {
      let reading = Task { try await service.symbolicateNext(now: now) }
      try await expectWaiting(service.readingTurn, 1)
      await service.endTheWaitsToBeRead()
      await #expect(throws: CancellationError.self) { try await reading.value }
    }
    try await service.takeBackReading()
    #expect(try await service.countUnendedReading() == nil)
    let due = try await service.store.read { tx in try tx.nextDueReport(now: now) }
    #expect(due != nil)
  }
}

/// A stop may come while it is being stored that a reading begins: what a stop stores waits for that, and takes it back.
@Test func aStopTakesBackAReadingThatIsJustBeginning() async throws {
  try await withService { service, _, _ in
    _ = try await service.store(try crash(1, ofRenamed: false), of: shop, at: now)
    let id = ReportID(rawValue: 1)
    let (begun, begin) = AsyncStream<Void>.makeStream()
    async let beginning: Void = service.store.write { tx in
      try tx.beginReading(of: id)
      begin.finish()
      // the write goes on for longer than a stop that asked first whether a reading is on takes to have its answer
      for _ in 0..<20_000 {
        try tx.beginReading(of: id)
      }
    }
    for await _ in begun {}
    try await service.takeBackReading()
    try await beginning
    let isRead = try await service.store.read { tx in try tx.reportBeingRead() }
    #expect(isRead == nil)
  }
}
