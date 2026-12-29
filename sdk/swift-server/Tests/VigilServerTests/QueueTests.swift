import Foundation
import Testing
import VigilServerWire

@testable import VigilServer

private let now = Date(timeIntervalSince1970: 1_765_400_000)

private func operation(_ name: String) -> API.ServerSent {
  .operation(
    API.ServerOperation(
      kind: .request, name: name, traceID: callersTrace, spanID: "00f067aa0ba902b7", start: now,
      durationMicroseconds: 1, outcome: .ok, databaseMicroseconds: 0, outsideMicroseconds: 0,
      calls: [], callsLeftOut: 0))
}

/// Bounded in what it holds, the newest kept, and what went counted by the next batch.
@Test func theServerQueueDropsItsOldestPastItsBound() {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock, queueLimit: operation("0").wireBytes * 4)
  for n in 0..<6 {
    if case .operation(let one) = operation("\(n)") { recorder.end(one, of: nil) }
  }
  let sent = recorder.sent()
  #expect(sent.first == .dropped(API.Dropped(at: clock.date, what: .records, count: 2)))
  #expect(sent.dropped.count == 1)
  #expect(sent.operations.map(\.name) == ["2", "3", "4", "5"])
  #expect(recorder.sent().isEmpty, "said once")
}

/// The bound is of memory: what was dropped is let go then, and not when its place is.
@Test func aDroppedRecordIsLetGoAtOnce() {
  var queue = Queue(limit: 1 << 20)
  for n in 0..<7 {
    queue.append(SizedRecord(operation("\(n)")))
  }
  for left in (3..<7).reversed() {
    #expect(queue.dropOldest() != nil)
    #expect(queue.waiting.count { $0 != nil } == left)
  }
  #expect(queue.dropped == DroppedCounts(batches: 0, records: 4))
}

/// A count of errors stands for as many as it holds: dropped, it is as many that vigil never hears of.
@Test func aDroppedCountOfErrorsIsAsManyAsItHolds() {
  var queue = Queue(limit: 1 << 20)
  queue.append(SizedRecord(operation("0")))
  queue.append(
    SizedRecord(
      .moreErrors(
        API.MoreErrors(
          at: now, site: API.ServerSite(fileID: "Shop/Cart.swift", function: "pay()", line: 1),
          severity: .error, message: "no stock", count: 7))))
  while queue.dropOldest() != nil {}
  #expect(queue.dropped == DroppedCounts(batches: 0, records: 8))
}

/// Its texts are read before the recorder's lock is taken, and its lines before it are put in behind that: the sum is what the
/// record as it is sent takes.
@Test func anErrorIsMeasuredWithTheLinesBeforeIt() throws {
  let recorder = makeRecorder()
  recorder.log("of none")
  recorder.request { request in
    recorder.log("asked \"twice\"", in: request)
    recorder.log("no stock", .error, in: request)
  }
  recorder.log("no database", .error)
  let bytes = recorder.with { recording, _ in recording.queue.bytes }
  let sent = recorder.sent()
  #expect(sent.errors.map(\.before.count) == [1, 3])
  #expect(bytes == sent.reduce(0) { $0 + $1.wireBytes })
}

/// The batch on its way is held too: with it the queue is no larger than its bound.
@Test func aBatchBeingSentIsInTheBound() {
  let one = operation("0").wireBytes
  var queue = Queue(limit: one * 4)
  for n in 0..<4 {
    queue.append(SizedRecord(operation("\(n)")))
  }
  #expect(queue.takeBatch(bytesAtMost: one * 3).operations.count == 3)
  #expect(queue.bytes == one * 4)
  queue.finishBatch()
  #expect(queue.bytes == one)
  #expect(queue.takeBatch(bytesAtMost: one * 3).operations.map(\.name) == ["3"])
}

/// A refused batch is thrown away with what it said of others, which vigil never stored.
@Test func whatARefusedBatchSaidOfOthersIsSaidAgain() {
  var queue = Queue(limit: 1 << 20)
  queue.throwAwayBatch([
    .dropped(API.Dropped(at: now, what: .records, count: 7)),
    .dropped(API.Dropped(at: now, what: .batches, count: 2)), operation("0"),
  ])
  #expect(queue.dropped == DroppedCounts(batches: 3, records: 7))
  #expect(
    queue.takeDropped(at: now) == [
      .dropped(API.Dropped(at: now, what: .batches, count: 3)),
      .dropped(API.Dropped(at: now, what: .records, count: 7)),
    ])
  #expect(queue.takeDropped(at: now).isEmpty, "said once")
}

/// One larger than what is asked for goes alone, or it would stand before all the others for good.
@Test func aBatchHoldsARecordAtLeast() {
  var queue = Queue(limit: 1 << 20)
  queue.append(SizedRecord(operation(String(repeating: "x", count: 10_000))))
  queue.append(SizedRecord(operation("next")))
  #expect(queue.takeBatch(bytesAtMost: 1_000).count == 1)
  #expect(queue.takeBatch(bytesAtMost: 1_000).operations.map(\.name) == ["next"])
  #expect(queue.takeBatch(bytesAtMost: 1_000).isEmpty)
}

/// In order, through many more records than it holds at once.
@Test func theQueueIsInOrder() {
  var queue = Queue(limit: 1 << 30)
  var taken: [String] = []
  let two = operation("0000").wireBytes * 2
  for n in 0..<1_000 {
    queue.append(SizedRecord(operation("\(n)")))
    if n % 3 == 0 {
      taken += queue.takeBatch(bytesAtMost: two).operations.map(\.name)
    }
  }
  while case let batch = queue.takeBatch(bytesAtMost: 1 << 20), !batch.isEmpty {
    taken += batch.operations.map(\.name)
  }
  #expect(taken == (0..<1_000).map(String.init))
  #expect(queue.count == 0)
}

/// The room that a request's id takes, which a record has only once its batch is made, is in the batch's bytes.
@Test func aRequestsIdIsInItsBatchsBytes() {
  let names = RequestNames()
  let one = operation("0").wireBytes
  var queue = Queue(limit: 1 << 20)
  for n in 0..<3 {
    queue.append(SizedRecord(operation("\(n)")), of: names)
  }
  names.set(id: String(repeating: "f", count: 100))
  let batch = queue.takeBatch(bytesAtMost: one * 2 + 150)
  #expect(batch.operations.map(\.name) == ["0"], "two of them are past it with their ids")
  #expect(batch.operations.map(\.requestID?.utf8.count) == [100])
}

/// What the queue and a batch are measured by is never under what is sent, or a batch would be past ingest's limit.
@Test func aRecordsSizeIsAtLeastWhatItTakesInABatch() throws {
  let nasty = "\"\\/\u{0}\u{1F}\n\u{7F}é\u{2028}家族👨‍👩‍👧"
  let attributes = (0..<maxAttributes).map {
    API.ServerAttribute(key: "\(nasty)\($0)", value: nasty)
  }
  let longAgo = Date(timeIntervalSince1970: -62_135_596_800.123)
  let line = API.LineBefore(
    at: longAgo, severity: .fatal, message: nasty, attributes: attributes)
  let site = API.ServerSite(fileID: nasty, function: nasty, line: .max)
  let id = String(repeating: "f", count: 32)
  let spanID = String(repeating: "f", count: 16)
  let call = API.CallsMade(to: .database, name: nasty, count: .max, microseconds: .max)
  let records: [API.ServerSent] = [
    .operation(
      API.ServerOperation(
        kind: .request, name: nasty, part: nasty, traceID: id, spanID: spanID,
        parentSpanID: spanID, start: longAgo, durationMicroseconds: .max, outcome: .refused,
        word: nasty, detail: nasty, caller: API.Caller(kind: .browser, id: nasty), subject: nasty,
        requestID: nasty, databaseMicroseconds: .max, outsideMicroseconds: .max,
        calls: [call, call, call], callsLeftOut: .max)),
    .loggedError(
      API.ServerError(
        at: longAgo, severity: .fatal, message: nasty, attributes: attributes, site: site,
        traceID: id, spanID: spanID, requestID: nasty, before: [line, line])),
    .moreErrors(
      API.MoreErrors(at: longAgo, site: site, severity: .fatal, message: nasty, count: .max)),
    .flow(
      API.FlowRule(
        name: nasty, faults: [nasty, nasty], repeatedAfter: .max, longestSilenceSeconds: .max,
        followedBy: [
          API.FollowRule(word: nasty, flow: nasty, withinSeconds: .max),
          API.FollowRule(word: nil, flow: nasty, withinSeconds: .max),
        ])),
    .stopped(API.Stopped(at: longAgo)),
    .dropped(API.Dropped(at: longAgo, what: .batches, count: .max)),
    operation(""),
  ]
  for record in records {
    let bytes = try JSONEncoder().encode(record).count
    // and the comma after it
    #expect(record.wireBytes > bytes, "\(bytes)")
    #expect(record.wireBytes < bytes * 3 + 2_000)
  }
}
