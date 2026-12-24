import VigilServerWire

/// The spans and the lines of a local root and what it began, held until the root ends.
struct HeldTrace: Sendable {
  let traceID: String
  let sampling: Sampling
  let since: ContinuousClock.Instant
  /// Its place among all the traces ever held here, by when each was first.
  fileprivate let number: Int
  private(set) var spans: [API.Span] = []
  private(set) var lines: [API.SpanLine] = []
  /// Of its `part`, as the queue counts it: a trace released takes as much there as it took here.
  private(set) var bytes: Int

  fileprivate init(of place: LocalSpan, number: Int, since: ContinuousClock.Instant) {
    traceID = place.traceID
    sampling = place.sampling
    self.since = since
    self.number = number
    bytes = 0
    bytes = API.ServerRecord.trace(part).wireBytes
  }

  mutating func add(_ span: API.Span) {
    spans.append(span)
    bytes += span.wireBytes
  }

  mutating func add(_ line: API.SpanLine) {
    lines.append(line)
    bytes += line.wireBytes
  }

  var isFull: Bool { spans.count + lines.count >= maxHeldRecords || bytes >= maxHeldBytes }

  /// What is sent of it, its spans as they ended: `asSent` puts them in the order they began.
  var part: API.TracePart {
    API.TracePart(
      traceID: traceID, origin: sampling.origin, sampledAt: sampling.sampledAt,
      spans: spans, lines: lines)
  }
}

extension API.ServerRecord {
  /// The record as a batch has it: a trace's spans in the order they began, where the queue has them as they ended. A
  /// recorder's lock is not held for it, as a trace has up to `maxHeldRecords` spans and many are released at once.
  var asSent: API.ServerRecord {
    guard case .trace(var part) = self else { return self }
    // those that began in one instant stay as they ended
    part.spans = part.spans.enumerated().sorted {
      ($0.element.start, $0.offset) < ($1.element.start, $1.offset)
    }.map(\.element)
    return .trace(part)
  }
}

/// The traces whose local root runs on, with the sum of their bytes and the oldest at hand: both are asked for at each
/// record, however many requests are open.
struct HeldTraces: Sendable {
  // lookup: by the local root's span id
  private var traces: [String: HeldTrace] = [:]
  // lookup: the root of each trace held, by its number
  private var roots: [Int: String] = [:]
  /// No trace held has a number under it.
  private var firstNumber = 0
  private var nextNumber = 0
  private(set) var bytes = 0

  /// The root of the trace held longest, and since when.
  var oldest: (root: String, since: ContinuousClock.Instant)? {
    mutating get {
      while firstNumber < nextNumber {
        if let root = roots[firstNumber], let trace = traces[root] { return (root, trace.since) }
        firstNumber += 1
      }
      return nil
    }
  }

  /// Adds to the trace of `place`'s root, held from `now` on where none is, and answers whether it is full.
  mutating func add(
    to place: LocalSpan, at now: ContinuousClock.Instant, _ add: (inout HeldTrace) -> Void
  ) -> Bool {
    var trace: HeldTrace
    if let held = remove(place.root) {
      trace = held
    } else {
      trace = HeldTrace(of: place, number: nextNumber, since: now)
      nextNumber += 1
    }
    add(&trace)
    bytes += trace.bytes
    roots[trace.number] = place.root
    traces[place.root] = trace
    return trace.isFull
  }

  mutating func remove(_ root: String) -> HeldTrace? {
    guard let trace = traces.removeValue(forKey: root) else { return nil }
    roots[trace.number] = nil
    bytes -= trace.bytes
    return trace
  }
}
