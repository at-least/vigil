import Foundation
import Synchronization
import Tracing
import VigilServerWire

/// Records each span the server's framework and libraries make: `Vigil.tracer`, given to
/// `InstrumentationSystem.bootstrap`. As an `Instrument` it reads a request's `traceparent` and `tracestate` and writes
/// them on the requests the server makes.
struct VigilTracer: Tracer {
  let recorder: Recorder

  func startSpan<Instant: TracerInstant>(
    _ operationName: String, context: @autoclosure () -> ServiceContext, ofKind kind: SpanKind,
    at instant: @autoclosure () -> Instant, function: String, file fileID: String, line: UInt
  ) -> VigilSpan {
    var context = context()
    let spanID = randomID(words: 1)
    let place: LocalSpan
    let parent: API.SpanParent?
    switch context.trace {
    case .local(let above):
      place = above.child(spanID: spanID)
      parent = .local(API.ParentSpan(spanID: above.spanID))
    case .remote(let caller):
      let trace = caller.traceparent
      place = LocalSpan(
        traceID: trace.traceID, spanID: spanID, root: spanID,
        sampling: recorder.begin(
          traceID: trace.traceID, carried: caller.entry, isFlagged: trace.isSampled),
        otherEntries: caller.otherEntries)
      parent = .remote(API.ParentSpan(spanID: trace.spanID))
    case nil:
      let traceID = randomID(words: 2)
      place = LocalSpan(
        traceID: traceID, spanID: spanID, root: spanID,
        sampling: recorder.begin(traceID: traceID, carried: nil, isFlagged: false),
        otherEntries: [])
      parent = nil
    }
    context.trace = .local(place)
    return VigilSpan(
      operationName, kind: kind, context: context, place: place, parent: parent, recorder: recorder,
      startedAt: instant().nanosecondsSinceEpoch)
  }

  /// Nothing to do: the spans that ended are in the queue, which `Vigil.run` sends.
  func forceFlush() {}

  func extract<Carrier, Extract: Extractor>(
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

  func inject<Carrier, Inject: Injector>(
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
final class VigilSpan: Tracing.Span {
  private struct State {
    var name: String
    var attributes = SpanAttributes()
    var status: SpanStatus?
    var error: String?
    var isEnded = false
  }

  let context: ServiceContext
  private let kind: SpanKind
  private let place: LocalSpan
  private let parent: API.SpanParent?
  private let recorder: Recorder
  private let startedAt: UInt64
  /// How long before `begun` the span began by the instant it was given: next to nothing, but for a span made of work
  /// that ran before it.
  private let lead: Duration
  private let begun: ContinuousClock.Instant
  private let state: Mutex<State>

  init(
    _ name: String, kind: SpanKind, context: ServiceContext, place: LocalSpan,
    parent: API.SpanParent?, recorder: Recorder, startedAt: UInt64
  ) {
    self.context = context
    self.kind = kind
    self.place = place
    self.parent = parent
    self.recorder = recorder
    self.startedAt = startedAt
    begun = recorder.now()
    lead = duration(from: startedAt, to: DefaultTracerClock.now.nanosecondsSinceEpoch)
    state = Mutex(State(name: name))
  }

  /// One never ended runs no more once the server has let go of it.
  deinit {
    if !state.withLock({ $0.isEnded }) {
      recorder.with { recording, _ in recording.leave(place) }
    }
  }

  var operationName: String {
    get { state.withLock { $0.name } }
    set { state.withLock { $0.name = newValue } }
  }

  var attributes: SpanAttributes {
    get { state.withLock { $0.attributes } }
    set { state.withLock { $0.attributes = newValue } }
  }

  var isRecording: Bool { state.withLock { !$0.isEnded } }

  func setStatus(_ status: SpanStatus) {
    state.withLock { $0.status = status }
  }

  /// Kept as the reason of a span that ends as failed with no words of its status: `withSpan` sets an error status
  /// without any, after the error its body threw.
  func recordError<Instant: TracerInstant>(
    _ error: any Error, attributes: SpanAttributes, at instant: @autoclosure () -> Instant
  ) {
    let words = String(describing: error)
    state.withLock { $0.error = words }
  }

  func addEvent(_ event: SpanEvent) {}

  func addLink(_ link: SpanLink) {}

  /// The duration is read off a clock that never steps back; the instants given move its ends by what they are before the
  /// machine's time at each call, which is next to nothing but for a span made of work that ran before.
  func end<Instant: TracerInstant>(at instant: @autoclosure () -> Instant) {
    let endedAt = instant().nanosecondsSinceEpoch
    let lag = VigilServer.duration(from: endedAt, to: DefaultTracerClock.now.nanosecondsSinceEpoch)
    let ran = recorder.now() - begun
    let ended: State? = state.withLock {
      guard !$0.isEnded else { return nil }
      $0.isEnded = true
      return $0
    }
    guard let ended else { return }
    let duration = ran + lead - lag
    let failure = failure(ended)
    let span = API.Span(
      spanID: place.spanID, parent: parent,
      // from here on the span's one name: the budget's, the cap's, the counts' and the stored one
      name: VigilServer.operationName(ended.name, ofKind: kind, ended.attributes),
      start: date(nanoseconds: startedAt), durationMicroseconds: max(0, duration.wholeMicroseconds),
      outcome: failure == nil ? .ok : .failed,
      reason: failure.map { bounded($0, to: maxValueBytes) },
      // the recorder's to say, as it holds the budgets
      isPastBudget: false,
      attributes: VigilServer.attributes(of: ended.attributes.sentPairs(ofKind: kind)))
    recorder.with { $0.end(span, place, at: $1) }
  }
}

extension VigilSpan {
  /// Why the span failed, nil when it did not: its status is an error, or it answered a 5xx, as a handler that returns one
  /// sets no status. The status's words, else those of the error recorded, else the answer's status; empty words are none.
  private func failure(_ ended: State) -> String? {
    let answer = httpStatus(ended.attributes).flatMap { $0 >= 500 ? "http \($0)" : nil }
    guard ended.status?.code == .error || answer != nil else { return nil }
    return [ended.status?.message, ended.error, answer].compactMap(\.self).first { !$0.isEmpty }
      ?? "no reason given"
  }
}

private func httpStatus(_ attributes: SpanAttributes) -> Int64? {
  switch attributes.get("http.response.status_code") {
  case .int64(let status): status
  case .int32(let status): Int64(status)
  default: nil
  }
}

/// From one instant to another, however far apart, as a library gives any: a `Duration` holds thousands of millions of
/// times the furthest, so no sum of a few overflows, as one of `Int64` nanoseconds may, which ends the server.
private func duration(from start: UInt64, to end: UInt64) -> Duration {
  .nanoseconds(end) - .nanoseconds(start)
}

extension Duration {
  fileprivate var wholeMicroseconds: Int64 {
    components.seconds * 1_000_000 + components.attoseconds / 1_000_000_000_000
  }
}

func words(of attribute: SpanAttribute) -> String {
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
