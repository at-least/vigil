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
    let role = VigilSpan.Role(of: kind)
    let begun = BegunOperation(role, in: context.trace, by: recorder)
    context.trace = .local(begun.place)
    return VigilSpan(
      operationName, kind: kind, role: role, context: context, begun: begun, recorder: recorder,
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
      (traceparent, tracestate) = (caller.traceparent.header, caller.tracestate)
    case nil:
      return
    }
    injector.inject(traceparent, forKey: "traceparent", into: &carrier)
    if let tracestate {
      injector.inject(tracestate, forKey: "tracestate", into: &carrier)
    }
  }
}

/// A span or a flow as it begins: its place in the trace, and that of what it began in.
struct BegunOperation: Sendable {
  let place: LocalSpan
  /// Of this process or, where a request brought it, of another's.
  let parentSpanID: String?

  init(_ role: VigilSpan.Role, in above: CarriedTrace?, by recorder: Recorder) {
    let request: ServedRequest?
    switch above {
    // it has no row that a parent could name, so what it brings about is of the operation it is made in
    case .local(let above) where role == .call:
      (place, parentSpanID) = (above, nil)
      return
    case .local(let above):
      request = role == .operation(.request) ? ServedRequest(recorder: recorder) : above.request
      place = LocalSpan(
        traceID: above.traceID, spanID: randomID(words: 1), tracestate: above.tracestate,
        request: request)
      parentSpanID = above.spanID
    case .remote(let caller):
      request = role == .operation(.request) ? ServedRequest(recorder: recorder) : nil
      place = LocalSpan(
        traceID: caller.traceparent.traceID, spanID: randomID(words: 1),
        tracestate: caller.tracestate, request: request)
      parentSpanID = caller.traceparent.spanID
    case nil:
      request = role == .operation(.request) ? ServedRequest(recorder: recorder) : nil
      place = LocalSpan(
        traceID: randomID(words: 2), spanID: randomID(words: 1), tracestate: nil, request: request)
      parentSpanID = nil
    }
  }
}

/// A span, an operation to vigil once it ends, but for one of a call to somewhere else, which is part of the operation it is
/// made in. One that is never ended is not recorded, and what a span is given after its end is not read. None of its
/// attributes is sent: its name, its status and the type of its error are read off it, and nothing else.
final class VigilSpan: Tracing.Span {
  enum Role: Equatable {
    case operation(API.OperationKind)
    case call

    init(of kind: SpanKind) {
      self =
        switch kind {
        case .server: .operation(.request)
        case .client, .producer: .call
        // the API asks for a default, as it may add a kind
        default: .operation(.work)
        }
    }
  }

  private struct State {
    var name: String
    var attributes = SpanAttributes()
    var status: SpanStatus?
    /// The type of the error recorded last.
    var error: String?
    var isEnded = false
  }

  let context: ServiceContext
  private let kind: SpanKind
  private let role: Role
  private let begun: BegunOperation
  private let recorder: Recorder
  private let startedAt: UInt64
  /// How long before `began` the span began by the instant it was given: next to nothing, but for a span made of work
  /// that ran before it.
  private let lead: Duration
  private let began: ContinuousClock.Instant
  private let state: Mutex<State>

  init(
    _ name: String, kind: SpanKind, role: Role, context: ServiceContext, begun: BegunOperation,
    recorder: Recorder, startedAt: UInt64
  ) {
    self.context = context
    self.kind = kind
    self.role = role
    self.begun = begun
    self.recorder = recorder
    self.startedAt = startedAt
    began = recorder.now()
    lead = duration(from: startedAt, to: DefaultTracerClock.now.nanosecondsSinceEpoch)
    state = Mutex(State(name: name))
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

  func recordError<Instant: TracerInstant>(
    _ error: any Error, attributes: SpanAttributes, at instant: @autoclosure () -> Instant
  ) {
    let type = typeName(of: error)
    state.withLock { $0.error = type }
  }

  func addEvent(_ event: SpanEvent) {}

  func addLink(_ link: SpanLink) {}

  /// The duration is read off a clock that never steps back; the instants given move its ends by what they are before the
  /// machine's time at each call, which is next to nothing but for a span made of work that ran before.
  func end<Instant: TracerInstant>(at instant: @autoclosure () -> Instant) {
    let endedAt = instant().nanosecondsSinceEpoch
    let lag = VigilServer.duration(from: endedAt, to: DefaultTracerClock.now.nanosecondsSinceEpoch)
    let ran = recorder.now() - began
    let ended: State? = state.withLock {
      guard !$0.isEnded else { return nil }
      $0.isEnded = true
      return $0
    }
    guard let ended, case .operation(let operationKind) = role else { return }
    let end = operationKind == .request ? endOfRequest(ended) : endOfWork(ended)
    let names = begun.place.request?.names
    let operation = API.ServerOperation(
      kind: operationKind,
      name: VigilServer.operationName(ended.name, ofKind: kind, ended.attributes),
      traceID: begun.place.traceID, spanID: begun.place.spanID,
      parentSpanID: begun.parentSpanID, start: date(nanoseconds: startedAt),
      durationMicroseconds: max(0, (ran + lead - lag).wholeMicroseconds),
      outcome: end.outcome, word: end.word, detail: end.detail,
      caller: operationKind == .request ? names?.caller : nil,
      databaseMicroseconds: 0, outsideMicroseconds: 0, calls: [], callsLeftOut: 0)
    recorder.with { recording, _ in recording.end(operation, of: names) }
  }

  private typealias End = (outcome: API.Outcome, word: String?, detail: String?)

  /// By the answer's status, and by the error where the span has none, as of an answer that never came to be.
  private func endOfRequest(_ ended: State) -> End {
    guard let status = httpStatus(ended.attributes) else { return endOfWork(ended) }
    return switch status {
    case ..<400: (.ok, nil, nil)
    case ..<500: (.refused, "http_\(status)", nil)
    default: (.failed, "http_\(status)", ended.error.map(detailText))
    }
  }

  private func endOfWork(_ ended: State) -> End {
    let hasFailed =
      switch ended.status?.code {
      case .error: true
      case .ok: false
      case nil: ended.error != nil
      }
    guard hasFailed else { return (.ok, nil, nil) }
    return (.failed, unnamedWord, ended.error.map(detailText))
  }
}

/// The word of a failure that no code gave one.
let unnamedWord = "unnamed"

/// The name of the error's type, without its module's: of a type private to a file the longer name holds an address, which
/// is another in each build.
func typeName(of error: any Error) -> String { String(describing: type(of: error)) }

/// A row's `detail` as it is sent.
func detailText(_ text: String) -> String { bounded(masked(text), to: maxNameBytes) }

/// The present name's, else the older one's.
private func httpStatus(_ attributes: SpanAttributes) -> Int64? {
  switch attributes.get("http.response.status_code") ?? attributes.get("http.status_code") {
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
  var wholeMicroseconds: Int64 {
    components.seconds * 1_000_000 + components.attoseconds / 1_000_000_000_000
  }
}
