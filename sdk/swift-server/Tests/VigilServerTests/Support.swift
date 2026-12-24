import Foundation
import Synchronization
import Tracing
import VigilServerWire

@testable import VigilServer

/// A trace whose first 8 bytes are a half of 2^64: sampled at a rate above 0.5, and not at 0.5.
let halfTrace = "80000000000000000000000000000001"

/// The service every test's process is of.
let shop = "shop-api"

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

/// A recorder on `clock` that holds `answer`, every line it samples by itself drawn `draw`.
func makeRecorder(
  _ answer: API.ServerSettings? = settings(), clock: Clock = Clock(), draw: Double = 0.999,
  queueBytes: Int = serverQueueBytes
) -> Recorder {
  let recorder = Recorder(
    service: shop, queueBytes: queueBytes, now: { clock.now }, draw: { draw })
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
    }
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
    let call = logged(message, severity, line: line, in: context)
    with { $0.log(call, at: $1) }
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
