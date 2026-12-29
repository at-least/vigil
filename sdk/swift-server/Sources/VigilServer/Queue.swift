import Foundation
import Synchronization
import VigilServerWire

/// What a server says of a request that no span of its framework's tells: the request's id in the server's own log, and who
/// asked. A record holds it until its batch is made, so the id stands also on what was recorded before the server knew it.
final class RequestNames: Sendable {
  private struct State {
    var id: String?
    var caller: API.Caller?
  }

  private let state = Mutex(State())

  var id: String? { state.withLock { $0.id } }
  var caller: API.Caller? { state.withLock { $0.caller } }

  func set(id: String) { state.withLock { $0.id = id } }
  func set(caller: API.Caller) { state.withLock { $0.caller = caller } }
}

/// A record with the bytes it takes, which are read off all its texts: counted as this is made, before the recorder's lock is taken.
struct SizedRecord: Sendable {
  private(set) var record: API.ServerSent
  private(set) var bytes: Int

  init(_ record: API.ServerSent) {
    self.record = record
    bytes = record.wireBytes
  }

  /// Puts the lines before it, whose bytes are known, into an error that has none.
  mutating func put(before lines: LastLines) {
    guard case .loggedError(var error) = record else { return }
    error.before = lines.lines
    record = .loggedError(error)
    bytes += lines.bytes
  }
}

/// The records waiting to be sent, in memory, at most `limit` bytes of them as they are sent, those of the batch being sent
/// among them: past it `Recording` lets the oldest go, and the next batch says how many went.
struct Queue: Sendable {
  struct Waiting {
    var sized: SizedRecord
    /// The request that the record is of.
    var request: RequestNames?
  }

  let limit: Int
  /// Nil where one was taken: its record is let go at once, and its place later, with others.
  private(set) var waiting: [Waiting?] = []
  /// Where the oldest is in `waiting`: taking it from the front moves this, and the places behind go in one step.
  private var first = 0
  private var waitingBytes = 0
  /// Of the batch taken and not yet answered.
  private var takenBytes = 0
  /// What was dropped since the last batch was made.
  private(set) var dropped = DroppedCounts()

  init(limit: Int) {
    self.limit = limit
  }

  var count: Int { waiting.count - first }
  /// What it holds, the batch being sent among it.
  var bytes: Int { waitingBytes + takenBytes }

  mutating func append(_ sized: SizedRecord, of request: RequestNames? = nil) {
    waiting.append(Waiting(sized: sized, request: request))
    waitingBytes += sized.bytes
  }

  /// Lets the oldest that waits go, which the next batch counts: nil where none waits.
  mutating func dropOldest() -> API.ServerSent? {
    guard let oldest = popFirst() else { return nil }
    dropped.records += oldest.sized.record.count
    return oldest.sized.record
  }

  /// The oldest records, as many as `bytesAtMost` holds and one at least, until `finishBatch` still counted in what the
  /// queue holds: empty when nothing waits.
  mutating func takeBatch(bytesAtMost: Int) -> [API.ServerSent] {
    var records: [API.ServerSent] = []
    takenBytes = 0
    while let next = waiting[first...].first ?? nil {
      let id = next.request?.id
      let bytes = next.sized.bytes + id.wireBytes
      guard records.isEmpty || takenBytes + bytes <= bytesAtMost else { break }
      _ = popFirst()
      records.append(next.sized.record.withRequestID(id))
      takenBytes += bytes
    }
    return records
  }

  /// What was dropped since the last call, as records.
  mutating func takeDropped(at now: Date) -> [API.ServerSent] {
    defer { dropped = DroppedCounts() }
    return dropped.records(at: now)
  }

  /// The batch taken was stored.
  mutating func finishBatch() {
    takenBytes = 0
  }

  /// The batch taken, which held `records`, was refused for good: it is thrown away, with what it said of others.
  mutating func throwAwayBatch(_ records: [API.ServerSent]) {
    takenBytes = 0
    dropped.batches += 1
    for case .dropped(let said) in records {
      dropped.add(said)
    }
  }

  /// What waits, which a stop that cannot send it loses.
  var unsent: [API.ServerSent] { waiting[first...].compactMap { $0?.sized.record } }

  private mutating func popFirst() -> Waiting? {
    guard first < waiting.count, let oldest = waiting[first] else { return nil }
    waiting[first] = nil
    first += 1
    waitingBytes -= oldest.sized.bytes
    // half of it gone: each record is moved once at most for each that left
    if first * 2 >= waiting.count {
      waiting.removeFirst(first)
      first = 0
    }
    return oldest
  }
}

/// How much the SDK dropped, which the next batch says: whole batches, as vigil refused them, and records, as too many
/// waited.
struct DroppedCounts: Equatable, Sendable {
  var batches = 0
  var records = 0

  func records(at now: Date) -> [API.ServerSent] {
    [(API.DroppedKind.batches, batches), (.records, records)].filter { $0.1 > 0 }.map {
      .dropped(API.Dropped(at: now, what: $0.0, count: $0.1))
    }
  }

  mutating func add(_ said: API.Dropped) {
    if said.what == .batches {
      batches += said.count
    } else {
      records += said.count
    }
  }
}

extension API.ServerSent {
  /// How many things that happened it tells of: a count of errors is as many.
  fileprivate var count: Int {
    if case .moreErrors(let more) = self { more.count } else { 1 }
  }

  /// The record with its request's id, where it is of a request that the server named.
  fileprivate func withRequestID(_ id: String?) -> API.ServerSent {
    guard let id else { return self }
    switch self {
    case .operation(var operation):
      operation.requestID = id
      return .operation(operation)
    case .loggedError(var error):
      error.requestID = id
      return .loggedError(error)
    case .moreErrors, .flow, .stopped, .dropped:
      return self
    }
  }
}
