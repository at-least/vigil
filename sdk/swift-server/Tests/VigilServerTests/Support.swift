import Foundation
import Synchronization
import Tracing
import VigilServerWire

@testable import VigilServer

/// The trace a caller names, where a test needs one.
let callersTrace = "4bf92f3577b34da6a3ce929d0e0e4736"

/// The service every test's process is of.
let shop = "shop-api"

/// A key as vigil-admin prints one.
let aKey = String(repeating: "0f1e2d3c", count: 8)

func settings(
  rate: Double = 0.5, threshold: API.ServerSeverity = .error, budgets: [API.ServerBudget] = [],
  origins: [API.OriginRates]? = nil
) -> API.ServerSettings {
  API.ServerSettings(
    rate: rate, threshold: threshold, budgets: budgets,
    origins: origins ?? [API.OriginRates(service: shop, rates: [rate])])
}

/// A clock a test moves.
final class Clock: Sendable {
  private let time = Mutex(ContinuousClock.now)

  var now: ContinuousClock.Instant { time.withLock { $0 } }

  func advance(by duration: Duration) {
    time.withLock { $0 += duration }
  }
}

/// The numbers a recorder draws, in their order and then from the first again.
final class Draws: Sendable {
  private let numbers: [Double]
  private let drawn = Mutex(0)

  init(_ numbers: [Double]) {
    self.numbers = numbers
  }

  /// How many were drawn.
  var count: Int { drawn.withLock { $0 } }

  func next() -> Double {
    drawn.withLock {
      defer { $0 += 1 }
      return numbers[$0 % numbers.count]
    }
  }
}

/// A recorder on `clock` that holds `answer`, each root and each line written in no span drawn `draw`.
func makeRecorder(
  _ answer: API.ServerSettings? = settings(), clock: Clock = Clock(), draw: Double = 0.999,
  limit: Int = maxRecorderBytes
) -> Recorder {
  makeRecorder(answer, clock: clock, draws: Draws([draw]), limit: limit)
}

func makeRecorder(
  _ answer: API.ServerSettings?, clock: Clock = Clock(), draws: Draws, limit: Int = maxRecorderBytes
) -> Recorder {
  let recorder = Recorder(
    service: shop, limit: limit, now: { clock.now }, draw: { draws.next() })
  if let answer {
    recorder.with { $0.take(answer, at: $1) }
  }
  return recorder
}

extension Recorder {
  /// What a batch would hold now, taken from the queue as sent.
  func sent() -> [API.ServerRecord] {
    with { recording, _ in
      let records = recording.takeBatch(at: Date(timeIntervalSince1970: 1_765_400_000))
      recording.finishBatch()
      return records
    }.map(\.asSent)
  }

  /// A request's trace, from the headers that brought it to its end: a root span of `name`, `inside` run in it.
  func request(
    _ name: String = "GET /cart", traceparent: String? = nil, tracestate: String? = nil,
    failed: Bool = false, _ inside: (ServiceContext) -> Void = { _ in }
  ) {
    let tracer = VigilTracer(recorder: self)
    let span = tracer.startSpan(name, context: context(traceparent, tracestate))
    inside(span.context)
    if failed {
      span.setStatus(SpanStatus(code: .error, message: "no stock"))
    }
    span.end()
  }

  private func context(_ traceparent: String?, _ tracestate: String?) -> ServiceContext {
    var headers: [String: String] = [:]
    headers["traceparent"] = traceparent
    headers["tracestate"] = tracestate
    return extracted(headers, by: VigilTracer(recorder: self))
  }
}

/// The context a request with `headers` is answered in.
func extracted(_ headers: [String: String], by tracer: VigilTracer) -> ServiceContext {
  var context = ServiceContext.topLevel
  tracer.extract(headers, into: &context, using: HeaderExtractor())
  return context
}

/// The headers a request made in `context` leaves with.
func injected(_ context: ServiceContext, by tracer: VigilTracer) -> [String: String] {
  var headers: [String: String] = [:]
  tracer.inject(context, into: &headers, using: HeaderInjector())
  return headers
}

private struct HeaderExtractor: Extractor {
  func extract(key: String, from carrier: [String: String]) -> String? { carrier[key] }
}

private struct HeaderInjector: Injector {
  func inject(_ value: String, forKey key: String, into carrier: inout [String: String]) {
    carrier[key] = value
  }
}

/// A logger call as the handler reads it.
func logged(
  _ message: String, _ severity: API.ServerSeverity = .info, line: Int = 1,
  in context: ServiceContext? = nil
) -> LoggedLine {
  LoggedLine(
    line: API.ServerLine(
      at: Date(timeIntervalSince1970: 1_765_400_000), severity: severity, message: message,
      attributes: []),
    site: API.ServerSite(fileID: "Shop/Cart.swift", function: "pay()", line: line),
    span: context?.localSpan)
}

extension Recorder {
  func log(
    _ message: String, _ severity: API.ServerSeverity = .info, line: Int = 1,
    in context: ServiceContext? = nil
  ) {
    log(logged(message, severity, line: line, in: context))
  }
}

extension [API.ServerRecord] {
  var parts: [API.TracePart] {
    compactMap { if case .trace(let part) = $0 { part } else { nil } }
  }
  var loose: [API.LooseLine] {
    compactMap { if case .line(let line) = $0 { line } else { nil } }
  }
  var counted: [API.CountedProblems] {
    compactMap { if case .counted(let problems) = $0 { problems } else { nil } }
  }
  /// The messages of the SDK's own lines.
  var own: [String] {
    compactMap { if case .own(let line) = $0 { line.message } else { nil } }
  }
}

/// The processor's time of this thread that `work` takes: none of the time another process has the processor in.
func processorTime(_ work: () -> Void) -> Duration {
  func now() -> Duration {
    var time = timespec()
    unsafe clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
    return .seconds(Int64(time.tv_sec)) + .nanoseconds(Int64(time.tv_nsec))
  }
  let began = now()
  work()
  return now() - began
}

/// `text` and `count` marks that combine with its last letter, of two kinds in turn: one Character, of two bytes a mark,
/// which Swift's `==`, `hasPrefix` and hash of a String take the square of its length for.
func marked(_ text: String, count: Int = 60_000) -> String {
  text + String(repeating: "\u{301}\u{316}", count: count / 2)
}
