import Foundation
import Testing
import VigilServerWire

@testable import VigilServer

private func loose(_ message: String, isError: Bool = false) -> API.ServerRecord {
  let site = API.ServerSite(fileID: "Shop/Cart.swift", function: "pay()", line: 1)
  return .line(
    API.LooseLine(
      line: logged(message).line, errorSite: isError ? site : nil, sampledAt: 1, before: []))
}

private let now = Date(timeIntervalSince1970: 1_765_400_000)

/// Bounded in what it holds, the newest kept, and what went said in the apps' words by the next batch.
@Test func theServerQueueDropsItsOldestPastItsBound() {
  let one = loose("0", isError: true).wireBytes
  let recorder = makeRecorder(settings(rate: 1), draw: 0, queueBytes: one * 4)
  recorder.log("0", .error)
  recorder.log("1", .error)
  for n in 2..<6 {
    recorder.log("\(n)")
  }
  let sent = recorder.sent()
  #expect(
    sent.own == ["vigil.queue status=full dropped_lines=0 dropped_payloads=2 dropped_starts=0"])
  #expect(sent.loose.map(\.line.message) == ["2", "3", "4", "5"])
  if case .own(let line) = sent.first {
    #expect(line.severity == .warn)
  } else {
    Issue.record("first stands \(String(describing: sent.first)), and not the line of what went")
  }
  #expect(recorder.sent().isEmpty, "said once")
}

/// The bound is of memory: what was dropped is let go then, and not when its place is.
@Test func aDroppedRecordIsLetGoAtOnce() {
  var queue = Queue(limit: loose("0").wireBytes * 4)
  for n in 0..<7 {
    queue.append(loose("\(n)"))
    #expect(queue.waiting.count { $0 != nil } == min(n + 1, 4))
  }
}

/// The batch on its way is held too: with it the queue is no larger than its bound.
@Test func aBatchBeingSentIsInTheBound() {
  let one = loose("0").wireBytes
  var queue = Queue(limit: one * 4)
  for n in 0..<4 {
    queue.append(loose("\(n)"))
  }
  #expect(queue.takeBatch(bytesAtMost: one * 3, at: now).loose.count == 3)
  #expect(queue.bytes == one * 4)
  queue.append(loose("4"))
  #expect(queue.bytes == one * 4)
  queue.finishBatch()
  #expect(queue.bytes == one)
  let next = queue.takeBatch(bytesAtMost: one * 3, at: now)
  #expect(next.loose.map(\.line.message) == ["4"])
  #expect(next.own.count == 1)
}

/// One larger than what is asked for goes alone, or it would stand before all the others for good.
@Test func aBatchHoldsARecordAtLeast() {
  var queue = Queue(limit: 1 << 20)
  queue.append(loose(String(repeating: "x", count: 10_000)))
  queue.append(loose("next"))
  #expect(queue.takeBatch(bytesAtMost: 1_000, at: now).count == 1)
  #expect(queue.takeBatch(bytesAtMost: 1_000, at: now).loose.map(\.line.message) == ["next"])
  #expect(queue.takeBatch(bytesAtMost: 1_000, at: now).isEmpty)
}

/// In order, through many more records than it holds at once.
@Test func theQueueIsInOrder() {
  var queue = Queue(limit: 1 << 30)
  var taken: [String] = []
  for n in 0..<1_000 {
    queue.append(loose("\(n)"))
    if n % 3 == 0 {
      taken += queue.takeBatch(bytesAtMost: 1_200, at: now).loose.map(\.line.message)
    }
  }
  while case let batch = queue.takeBatch(bytesAtMost: 1 << 20, at: now), !batch.isEmpty {
    taken += batch.loose.map(\.line.message)
  }
  #expect(taken == (0..<1_000).map(String.init))
  #expect(queue.count == 0)
}

/// What the queue and a batch are measured by is never under what is sent, or a batch would be past ingest's limit.
@Test func aRecordsSizeIsAtLeastWhatItTakesInABatch() throws {
  let nasty = "\"\\/\u{0}\u{1F}\n\u{7F}é\u{2028}家族👨‍👩‍👧"
  let attributes = (0..<maxAttributes).map {
    API.ServerAttribute(key: "\(nasty)\($0)", value: nasty)
  }
  let line = API.ServerLine(
    at: Date(timeIntervalSince1970: -62_135_596_800.123), severity: .fatal, message: nasty,
    attributes: attributes)
  let site = API.ServerSite(fileID: nasty, function: nasty, line: .max)
  let id = String(repeating: "f", count: 32)
  let spanID = String(repeating: "f", count: 16)
  let span = API.Span(
    spanID: spanID, parent: .remote(API.ParentSpan(spanID: spanID)), name: nasty, start: now,
    durationMicroseconds: .max, outcome: .failed, reason: nasty, isPastBudget: false,
    attributes: attributes)
  let context = API.ContextLine(line: line, span: API.SpanPlace(traceID: id, spanID: spanID))
  let records: [API.ServerRecord] = [
    .own(line),
    .line(
      API.LooseLine(line: line, errorSite: site, sampledAt: 1.0 / 3, before: [context, context])),
    .trace(
      API.TracePart(
        traceID: id, origin: nasty, sampledAt: 1.0 / 3, spans: [span, span],
        lines: [API.SpanLine(spanID: spanID, line: line, errorSite: site)])),
    .counted(
      API.CountedProblems(
        of: .loggedError(API.CountedError(site: site, severity: .fatal, message: nasty)),
        count: .max)),
    .counted(
      API.CountedProblems(
        of: .operation(API.CountedOperation(name: nasty, origin: nasty)), count: .max)),
    loose(""),
  ]
  for record in records {
    let bytes = try JSONEncoder().encode(record).count
    // and the comma after it
    #expect(record.wireBytes > bytes, "\(bytes)")
    #expect(record.wireBytes < bytes * 3 + 2_000)
  }
}
