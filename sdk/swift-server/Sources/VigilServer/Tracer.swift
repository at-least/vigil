import Foundation
import Synchronization
public import Tracing
import VigilServerWire

/// Records each span the server's framework and libraries make: `Vigil.tracer`, given to
/// `InstrumentationSystem.bootstrap`. As an `Instrument` it reads a request's `traceparent` and `tracestate` and writes
/// them on the requests the server makes.
public struct VigilTracer: Tracer {
  let recorder: Recorder

  public func startSpan<Instant: TracerInstant>(
    _ operationName: String, context: @autoclosure () -> ServiceContext, ofKind kind: SpanKind,
    at instant: @autoclosure () -> Instant, function: String, file fileID: String, line: UInt
  ) -> VigilSpan {
    var context = context()
    let spanID = randomID(bytes: 8)
    let place: LocalSpan
    let parent: API.SpanParent?
    switch context.trace {
    case .local(let above):
      place = LocalSpan(
        traceID: above.traceID, spanID: spanID, root: above.root, sampling: above.sampling,
        otherEntries: above.otherEntries)
      parent = .local(API.ParentSpan(spanID: above.spanID))
    case .remote(let caller):
      let (entry, others) = VigilEntry.split(caller.tracestate)
      let trace = caller.traceparent
      place = LocalSpan(
        traceID: trace.traceID, spanID: spanID, root: spanID,
        sampling: recorder.with {
          $0.sampling(
            traceID: trace.traceID, carried: entry, isFlagged: trace.isSampled, at: $1)
        }, otherEntries: others)
      parent = .remote(API.ParentSpan(spanID: trace.spanID))
    case nil:
      let traceID = randomID(bytes: 16)
      place = LocalSpan(
        traceID: traceID, spanID: spanID, root: spanID,
        sampling: recorder.with {
          $0.sampling(traceID: traceID, carried: nil, isFlagged: false, at: $1)
        }, otherEntries: [])
      parent = nil
    }
    context.trace = .local(place)
    return VigilSpan(
      operationName, context: context, place: place, parent: parent, recorder: recorder,
      startedAt: instant().nanosecondsSinceEpoch)
  }

  /// Nothing to do: the spans that ended are in the queue, which `Vigil.run` sends.
  public func forceFlush() {}

  public func extract<Carrier, Extract: Extractor>(
    _ carrier: Carrier, into context: inout ServiceContext, using extractor: Extract
  ) where Extract.Carrier == Carrier {
    guard
      let traceparent = extractor.extract(key: "traceparent", from: carrier)
        .flatMap({ TraceParent($0) })
    else { return }
    context.trace = .remote(
      RemoteSpan(
        traceparent: traceparent, tracestate: extractor.extract(key: "tracestate", from: carrier)))
  }

  public func inject<Carrier, Inject: Injector>(
    _ context: ServiceContext, into carrier: inout Carrier, using injector: Inject
  ) where Inject.Carrier == Carrier {
    let traceparent: String
    let tracestate: String?
    switch context.trace {
    case .local(let span):
      (traceparent, tracestate) = (span.traceparent, span.tracestate)
    case .remote(let caller):
      // a server that began no span of its own passes the trace on under the caller's own
      (traceparent, tracestate) = (caller.traceparent.header, caller.onward)
    case nil:
      return
    }
    injector.inject(traceparent, forKey: "traceparent", into: &carrier)
    if let tracestate {
      injector.inject(tracestate, forKey: "tracestate", into: &carrier)
    }
  }
}

/// A span, an operation to vigil once it ends. One that is never ended is not recorded, and what a span is given after its
/// end is not read, nor are its events and links, which no answer of vigil's shows.
public final class VigilSpan: Tracing.Span {
  private struct State {
    var name: String
    var attributes = SpanAttributes()
    var status: SpanStatus?
    var error: String?
    var isEnded = false
  }

  public let context: ServiceContext
  private let place: LocalSpan
  private let parent: API.SpanParent?
  private let recorder: Recorder
  private let startedAt: UInt64
  /// How long before `begun` the span began by the instant it was given: next to nothing, but for a span made of work
  /// that ran before it.
  private let lead: Int64
  private let begun: ContinuousClock.Instant
  private let state: Mutex<State>

  init(
    _ name: String, context: ServiceContext, place: LocalSpan, parent: API.SpanParent?,
    recorder: Recorder, startedAt: UInt64
  ) {
    self.context = context
    self.place = place
    self.parent = parent
    self.recorder = recorder
    self.startedAt = startedAt
    begun = recorder.now()
    lead = nanoseconds(from: startedAt, to: DefaultTracerClock.now.nanosecondsSinceEpoch)
    state = Mutex(State(name: name))
  }

  public var operationName: String {
    get { state.withLock { $0.name } }
    set { state.withLock { $0.name = newValue } }
  }

  public var attributes: SpanAttributes {
    get { state.withLock { $0.attributes } }
    set { state.withLock { $0.attributes = newValue } }
  }

  public var isRecording: Bool { state.withLock { !$0.isEnded } }

  public func setStatus(_ status: SpanStatus) {
    state.withLock { $0.status = status }
  }

  /// Kept as the reason of a span that ends as failed with no words of its status: `withSpan` sets an error status
  /// without any, after the error its body threw.
  public func recordError<Instant: TracerInstant>(
    _ error: any Error, attributes: SpanAttributes, at instant: @autoclosure () -> Instant
  ) {
    let words = String(describing: error)
    state.withLock { $0.error = words }
  }

  public func addEvent(_ event: SpanEvent) {}

  public func addLink(_ link: SpanLink) {}

  /// The duration is read off a clock that never steps back; the instants given move its ends by what they are before the
  /// machine's time at each call, which is next to nothing but for a span made of work that ran before.
  public func end<Instant: TracerInstant>(at instant: @autoclosure () -> Instant) {
    let endedAt = instant().nanosecondsSinceEpoch
    let lag = nanoseconds(from: endedAt, to: DefaultTracerClock.now.nanosecondsSinceEpoch)
    let ran = recorder.now() - begun
    let ended: State? = state.withLock {
      guard !$0.isEnded else { return nil }
      $0.isEnded = true
      return $0
    }
    guard let ended else { return }
    let microseconds = ran.wholeMicroseconds + (lead - lag) / 1_000
    let failure = failure(ended)
    let span = API.Span(
      spanID: place.spanID, parent: parent,
      name: ended.name.isEmpty ? "unnamed" : cutBytes(ended.name, to: maxNameBytes),
      start: date(nanoseconds: startedAt), durationMicroseconds: max(0, microseconds),
      outcome: failure == nil ? .ok : .failed,
      reason: failure.map { cutBytes($0, to: maxValueBytes) },
      // the recorder's to say, as it holds the budgets
      isPastBudget: false, attributes: VigilServer.attributes(of: ended.attributes.pairs))
    recorder.with { $0.end(span, place, at: $1) }
  }
}

extension VigilSpan {
  /// Why the span failed, nil when it did not: its status is an error, or it answered a 5xx, as a handler that returns one
  /// sets no status. The status's words, else those of the error recorded, else the answer's status.
  private func failure(_ ended: State) -> String? {
    let answer = httpStatus(ended.attributes).flatMap { $0 >= 500 ? "http \($0)" : nil }
    guard ended.status?.code == .error || answer != nil else { return nil }
    return ended.status?.message ?? ended.error ?? answer ?? "no reason given"
  }
}

private func httpStatus(_ attributes: SpanAttributes) -> Int64? {
  switch attributes.get("http.response.status_code") {
  case .int64(let status): status
  case .int32(let status): Int64(status)
  default: nil
  }
}

private func nanoseconds(from start: UInt64, to end: UInt64) -> Int64 {
  Int64(clamping: end) - Int64(clamping: start)
}

extension Duration {
  fileprivate var wholeMicroseconds: Int64 {
    components.seconds * 1_000_000 + components.attoseconds / 1_000_000_000_000
  }
}

extension SpanAttributes {
  fileprivate var pairs: [(key: String, value: String)] {
    var pairs: [(key: String, value: String)] = []
    forEach { pairs.append(($0, words(of: $1))) }
    return pairs
  }
}

private func words(of attribute: SpanAttribute) -> String {
  switch attribute {
  case .int32(let value): "\(value)"
  case .int64(let value): "\(value)"
  case .double(let value): "\(value)"
  case .bool(let value): "\(value)"
  case .string(let value): value
  case .stringConvertible(let value): "\(value)"
  case .int32Array(let values): "\(values)"
  case .int64Array(let values): "\(values)"
  case .doubleArray(let values): "\(values)"
  case .boolArray(let values): "\(values)"
  case .stringArray(let values): "\(values)"
  case .stringConvertibleArray(let values): "\(values)"
  // the API asks for one, as it may add a kind
  default: "\(attribute)"
  }
}
