import Foundation
import Synchronization
import Testing
import VigilHarness

@testable import HTTP

/// Begins an upload that is whole, whose reading is `read`, once `count` wait for their turn.
private func waiting(_ uploads: Uploads, _ count: Int, _ read: @escaping @Sendable () -> Void)
  async throws -> Task<Void, any Error>
{
  let task = Task { try await uploads.taking { try await uploads.reading { read() } } }
  let isWaiting = try await becomesTrue { await uploads.waiting.count == count }
  try #require(isWaiting)
  return task
}

/// Runs `body` while an upload of `uploads` is read, which ends after it.
private func whileOneIsRead(_ uploads: Uploads, _ body: () async throws -> Void) async throws {
  let (isRead, begun) = AsyncStream<Never>.makeStream()
  // a reading waits for nothing, so its thread stands here until it may end
  let mayEnd = Mutex(false)
  let first = Task {
    try await uploads.taking {
      try await uploads.reading {
        begun.finish()
        while !mayEnd.withLock({ $0 }) { usleep(1_000) }
      }
    }
  }
  for await _ in isRead {}
  let ran: Result<Void, any Error>
  do {
    ran = .success(try await body())
  } catch {
    ran = .failure(error)
  }
  mayEnd.withLock { $0 = true }
  try await first.value
  try ran.get()
}

/// One is read at a time, the others after it in the order they came whole.
@Test func uploadsAreReadOneAtATimeInTheOrderTheyCameWhole() async throws {
  let uploads = Uploads()
  let read = Mutex<[Int]>([])
  let last = 3
  var tasks: [Task<Void, any Error>] = []
  try await whileOneIsRead(uploads) {
    for number in 1...last {
      tasks.append(try await waiting(uploads, number) { read.withLock { $0.append(number) } })
    }
    let readBefore = read.withLock { $0 }
    #expect(readBefore == [])
  }
  for task in tasks { try await task.value }
  let readInAll = read.withLock { $0 }
  #expect(readInAll == Array(1...last))
  // and the turn is free again
  let answer = try await uploads.reading { 1 }
  #expect(answer == 1)
}

/// A stop ends each wait at once, and lets the one that is read end. One that would wait after it does not begin to.
@Test func aStopEndsTheWaitsAndNotTheReading() async throws {
  let uploads = Uploads()
  try await whileOneIsRead(uploads) {
    let waits = [
      try await waiting(uploads, 1) { Issue.record("read after the stop") },
      try await waiting(uploads, 2) { Issue.record("read after the stop") },
    ]
    await uploads.stop()
    for wait in waits {
      await #expect(throws: UploadNotTaken.stopping) { try await wait.value }
    }
    await #expect(throws: UploadNotTaken.stopping) { try await uploads.reading {} }
  }
}

/// As many as may be are under way, whatever each waits for, and one that ends, by a failure too, leaves its place and its
/// turn.
@Test func anUploadPastTheMostIsRefusedUntilOneEnds() async throws {
  struct Failed: Error {}
  let uploads = Uploads()
  func nested(_ count: Int, _ innermost: () async throws -> Void) async throws {
    guard count > 0 else { return try await innermost() }
    try await uploads.taking { try await nested(count - 1, innermost) }
  }
  try await nested(mostUploads) {
    await #expect(throws: UploadNotTaken.tooMany) { try await uploads.taking {} }
  }
  await #expect(throws: Failed.self) {
    try await nested(mostUploads) { try await uploads.reading { throw Failed() } }
  }
  try await nested(mostUploads) { try await uploads.reading {} }
}
