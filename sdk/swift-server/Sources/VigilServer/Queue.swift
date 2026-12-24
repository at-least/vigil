import Foundation
import VigilServerWire

/// The records waiting to be sent, in memory, at most `limit` bytes of them as they are sent, those of the batch being
/// sent among them: past it the oldest go, and the next batch says what went. `Recording` holds it and the traces not yet
/// in it to the one limit together.
struct Queue: Sendable {
  struct Waiting {
    var record: API.ServerRecord
    var bytes: Int
  }

  let limit: Int
  /// Nil where one was taken: its record is let go at once, and its place later, with others.
  private(set) var waiting: [Waiting?] = []
  /// Where the oldest is in `waiting`: taking it from the front moves this, and the places behind go in one step.
  private var first = 0
  private var waitingBytes = 0
  /// Of the batch taken and not yet answered.
  private var takenBytes = 0
  private var dropped = Dropped()

  init(limit: Int) {
    self.limit = limit
  }

  var count: Int { waiting.count - first }
  /// What it holds, the batch being sent among it.
  var bytes: Int { waitingBytes + takenBytes }

  mutating func append(_ record: API.ServerRecord) {
    append(record, bytes: record.wireBytes)
  }

  /// `bytes` is the record's `wireBytes`, where the caller has them: to read them off its strings takes a pass over each.
  mutating func append(_ record: API.ServerRecord, bytes: Int) {
    waiting.append(Waiting(record: record, bytes: bytes))
    waitingBytes += bytes
    while self.bytes > limit, dropOldest() {}
  }

  /// Lets the oldest that waits go, which the next batch says: false where none waits.
  mutating func dropOldest() -> Bool {
    guard let oldest = popFirst() else { return false }
    dropped.count(oldest.record)
    return true
  }

  /// The oldest records, as many as `bytesAtMost` holds and one at least, until `finishBatch` still counted in what the
  /// queue holds: empty when nothing waits. A line of the SDK's own first says what was dropped since the batch before.
  mutating func takeBatch(bytesAtMost: Int, at now: Date) -> [API.ServerRecord] {
    var records: [API.ServerRecord] = []
    if !dropped.isEmpty {
      records.append(.own(ownLine(dropped.line, at: now)))
      dropped = Dropped()
    }
    takenBytes = records.wireBytes
    while let next = waiting[first...].first ?? nil,
      records.isEmpty || takenBytes + next.bytes <= bytesAtMost
    {
      _ = popFirst()
      records.append(next.record)
      takenBytes += next.bytes
    }
    return records
  }

  /// The batch taken was stored, or refused for good.
  mutating func finishBatch() {
    takenBytes = 0
  }

  /// What waits, which a stop that cannot send it loses.
  var unsent: Dropped {
    waiting[first...].reduce(into: dropped) { dropped, held in
      if let held { dropped.count(held.record) }
    }
  }

  private mutating func popFirst() -> Waiting? {
    guard first < waiting.count, let oldest = waiting[first] else { return nil }
    waiting[first] = nil
    first += 1
    waitingBytes -= oldest.bytes
    // half of it gone: each record is moved once at most for each that left
    if first * 2 >= waiting.count {
      waiting.removeFirst(first)
      first = 0
    }
    return oldest
  }
}

/// What a trim lost, counted as an app's SDK counts it: a logged error and a problem span are payloads, any other line
/// and span a line.
struct Dropped: Equatable, Sendable {
  var lines = 0
  var payloads = 0
  /// A server has no start to lose, and its line says so, as a query of every SDK's trims reads the number.
  let starts = 0

  var isEmpty: Bool { lines == 0 && payloads == 0 }

  /// The apps' SDKs' words, so one query reads every SDK's trims.
  var line: String {
    "vigil.queue status=full dropped_lines=\(lines) dropped_payloads=\(payloads) dropped_starts=\(starts)"
  }

  mutating func count(_ record: API.ServerRecord) {
    switch record {
    case .trace(let part):
      let problems =
        part.spans.count(where: \.isProblem) + part.lines.count { $0.errorSite != nil }
      payloads += problems
      lines += part.spans.count + part.lines.count - problems
    case .line(let loose):
      lines += loose.before.count
      if loose.errorSite == nil {
        lines += 1
      } else {
        payloads += 1
      }
    case .counted(let problems):
      payloads += problems.count
    case .own:
      lines += 1
    }
  }
}

extension API.Span {
  var isProblem: Bool { outcome == .failed || isPastBudget }
}

/// A line the SDK writes of itself: each is a `warn`, as each says what it could not do.
func ownLine(_ message: String, at now: Date) -> API.ServerLine {
  API.ServerLine(at: now, severity: .warn, message: message, attributes: [])
}
