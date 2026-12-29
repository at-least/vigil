import Dispatch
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

/// The process's clock and the machine's, both of which a test moves.
final class Clock: Sendable {
  private let time = Mutex(
    (now: ContinuousClock.now, date: Date(timeIntervalSince1970: 1_765_400_000)))
  private let besideTheNextReading = Mutex<(@Sendable () -> Void)?>(nil)
  /// The work beside a reading that has not ended.
  private let beside = DispatchGroup()

  var now: ContinuousClock.Instant {
    let read = time.withLock { $0.now }
    if let work = besideTheNextReading.withLock({ $0.take() }) {
      // a thread of its own: the reader, and whoever waits for `work`, block a thread of Swift's cooperative pool, and on
      // a machine of few cores the global queue may have no thread while they do. A wait for a thread that needs nothing
      // of the pool ends
      beside.enter()
      Thread.detachNewThread { [beside] in
        work()
        beside.leave()
      }
      // work that waits for a lock that the reader holds goes on once the reader is done with it: that it waits cannot be
      // seen, so it is given the time that any other takes many times over
      _ = beside.wait(timeout: .now() + .milliseconds(500))
    }
    return read
  }
  var date: Date { time.withLock { $0.date } }

  /// Has `work` run on another thread between the next reading of the clock and what its reader does with it, as a thread
  /// that waits for the processor there has it: `work` ends before that, or waits for the reader.
  func besideTheNextReading(_ work: @escaping @Sendable () -> Void) {
    besideTheNextReading.withLock { $0 = work }
  }

  /// Returns once that work is done.
  func waitForWhatRanBeside() { beside.wait() }

  func advance(by duration: Duration) {
    time.withLock {
      $0.now += duration
      $0.date += Double(duration.wholeMicroseconds) / 1_000_000
    }
  }
}

func makeRecorder(
  clock: Clock = Clock(), queueLimit: Int = maxQueueBytes, heldLineLimit: Int = maxHeldLineBytes,
  _ said: Said = Said()
) -> Recorder {
  Recorder(
    queueLimit: queueLimit, heldLineLimit: heldLineLimit, now: { clock.now }, date: { clock.date },
    say: { said.say($0) })
}

/// What the SDK says to the server's operator.
final class Said: Sendable {
  private let lines = Mutex<[String]>([])
  var all: [String] { lines.withLock { $0 } }
  func say(_ line: String) { lines.withLock { $0.append(line) } }
}

extension Recorder {
  /// All that waits, as a vigil that stores each batch has it.
  func sent() -> [API.ServerSent] {
    let date = date()
    return with { recording, _ in
      var records: [API.ServerSent] = []
      while let batch = recording.takeBatch(.round(signOfLifeIsDue: false), at: date) {
        records += batch.records
        recording.finishBatch()
      }
      return records
    }
  }

  /// Ends the minute that runs, and answers what waits then.
  func sentAtTheMinutesEnd() -> [API.ServerSent] {
    with { recording, _ in recording.sendCounts() }
    return sent()
  }

  /// A request, from the headers that brought it to its end: `inside` runs in it.
  func request(
    _ name: String = "GET /cart", traceparent: String? = nil, tracestate: String? = nil,
    failed: Bool = false, _ inside: (ServiceContext) -> Void = { _ in }
  ) {
    let tracer = VigilTracer(recorder: self)
    let span = tracer.startSpan(
      name, context: context(traceparent, tracestate), ofKind: .server)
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
  _ message: String, _ severity: API.ErrorSeverity? = nil, line: Int = 1,
  in context: ServiceContext? = nil
) -> LoggedLine {
  LoggedLine(
    line: API.LineBefore(
      at: Date(timeIntervalSince1970: 1_765_400_000),
      severity: severity.map { API.ServerSeverity(rawValue: $0.rawValue) } ?? .info,
      message: message, attributes: []),
    severity: severity,
    site: API.ServerSite(fileID: "Shop/Cart.swift", function: "pay()", line: line),
    place: context?.localSpan.map(LinePlace.init))
}

extension Recorder {
  func log(
    _ message: String, _ severity: API.ErrorSeverity? = nil, line: Int = 1,
    in context: ServiceContext? = nil
  ) {
    log(logged(message, severity, line: line, in: context))
  }
}

extension [API.ServerSent] {
  var operations: [API.ServerOperation] {
    compactMap { if case .operation(let operation) = $0 { operation } else { nil } }
  }
  var errors: [API.ServerError] {
    compactMap { if case .loggedError(let error) = $0 { error } else { nil } }
  }
  var furtherErrors: [API.MoreErrors] {
    compactMap { if case .moreErrors(let more) = $0 { more } else { nil } }
  }
  var dropped: [API.Dropped] {
    compactMap { if case .dropped(let dropped) = $0 { dropped } else { nil } }
  }
  var stops: [API.Stopped] {
    compactMap { if case .stopped(let stopped) = $0 { stopped } else { nil } }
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
