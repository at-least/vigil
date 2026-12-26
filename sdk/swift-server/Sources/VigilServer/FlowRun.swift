import Foundation
public import Logging
import Tracing
import VigilServerWire

/// The file whose log lines are a flow's own. Its row says all that such a line does, so the SDK's log handler takes none for
/// an error.
let flowLinesFile = #fileID

extension Vigil {
  /// Runs `body`, one run of `flow`, and writes how it ended twice, of the same values: a row in vigil, with the time it took,
  /// and a line on `logger`, at `error` where it failed and at `info` else.
  ///
  /// `body` ends by returning `Ended` on every path, which the compiler holds it to, or by throwing: an error that
  /// the flow's rule knows (`thrown`) ends the run by its word, a cancelled task's `CancellationError` by `cancelled`, and any other is a
  /// failure with no word, told by its type. It is thrown on as it came. What `body` returned goes to the caller.
  ///
  /// `by` is who asked, nil where nobody did, as of a job, or nobody is known. A `detail` and a `subject` given here stand
  /// for each end that gives none of its own.
  public func flow<F: Flow, Value>(
    _ flow: F.Type, part: F.Part? = nil, by caller: Caller?, detail: String? = nil,
    subject: String? = nil, logger: Logger, isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> Ended<F, Value>
  ) async rethrows -> Value {
    say(ruleOf: flow)
    let run = FlowRun(
      name: flowName(flow), part: part.flatMap(sentWord), caller: caller?.sent(by: recorder),
      detail: detail,
      subject: subject, logger: logger, recorder: recorder)
    let ended: Ended<F, Value>
    do {
      ended = try await ServiceContext.$current.withValue(run.context) { try await body() }
    } catch {
      run.end(FlowEnd(of: error, in: flow, isCancelled: Task.isCancelled))
      throw error
    }
    run.end(FlowEnd(ended))
    return
      switch ended
    {
    case .ok(_, let value, _, _), .refused(_, let value, _, _), .failed(_, let value, _, _): value
    }
  }

  /// Puts the id that the server's own log has of the request that runs here on all that vigil has of it, what was recorded
  /// before this call too, so that whoever reads a problem finds its lines in that log. Where no request runs it does nothing.
  public func request(id: String) {
    ServiceContext.current?.localSpan?.request?.names.set(id: cutBytes(id, to: maxNameBytes))
  }

  /// Puts who asked on the row of the request that runs here. Where no request runs, or the caller's id names nobody (`Caller`),
  /// it does nothing.
  public func request(by caller: Caller) {
    guard let request = ServiceContext.current?.localSpan?.request,
      let sent = caller.sent(by: recorder)
    else { return }
    request.names.set(caller: sent)
  }

  /// A vigil that sends nothing, for a server's own tests and for a server that has none: a flow runs its body and writes its
  /// log line as with any other.
  public static let sendingNothing: Vigil = {
    let recorder = Recorder(say: sayOnStandardError)
    _ = recorder.with { recording, _ in recording.close() }
    return Vigil(recorder: recorder)
  }()

  /// Before the flow's first run, and again where the batch that held it was thrown away.
  private func say<F: Flow>(ruleOf flow: F.Type) {
    let name = flowName(flow)
    let met = recorder.with { recording, _ in recording.meet(flow, named: name) }
    if let first = met.firstOfTheName {
      let (first, second) = (codesName(of: first), codesName(of: flow))
      recorder.say(
        "two flows have the name \"\(name)\", \(first) and \(second), so vigil counts their runs as one flow's, by the rule of "
          + "\(first), which ran first: give one of them a name of its own")
    }
    // the server's own code, which makes the rule, never runs under the recorder's lock
    guard met.lacksRule else { return }
    let rule = sentRule(of: flow)
    recorder.with { recording, _ in recording.say(rule) }
  }
}

/// As the server's code finds it, `Shop.LinkPhone`: of a type private to a file Swift's own words hold an address of the build.
private func codesName(of flow: any Flow.Type) -> String {
  String(reflecting: flow).replacing(/\(unknown context at \$[0-9a-f]+\)\./, with: "")
}

/// One run of a flow, from its start to its end.
private struct FlowRun {
  let name: String
  let part: String?
  let caller: API.Caller?
  let detail: String?
  let subject: String?
  let logger: Logger
  let recorder: Recorder
  /// What `body` runs in.
  let context: ServiceContext
  private let begun: BegunOperation
  private let start: Date

  init(
    name: String, part: String?, caller: API.Caller?, detail: String?, subject: String?,
    logger: Logger, recorder: Recorder
  ) {
    self.name = name
    self.part = part
    self.caller = caller
    self.detail = detail
    self.subject = subject
    self.logger = logger
    self.recorder = recorder
    var context = ServiceContext.current ?? .topLevel
    begun = BegunOperation(.operation(.flow), in: context.trace, at: recorder.now(), by: recorder)
    context.trace = .local(begun.place)
    self.context = context
    start = recorder.date()
  }

  func end(_ end: FlowEnd) {
    let now = recorder.now()
    let request = begun.place.request?.names
    let operation = API.ServerOperation(
      kind: .flow, name: name, part: part, traceID: begun.place.traceID,
      spanID: begun.place.spanID, parentSpanID: begun.parentSpanID, start: start,
      durationMicroseconds: 0, outcome: end.outcome, word: end.word,
      detail: text(end.detail ?? detail).map(detailText), caller: caller,
      subject: text(end.subject ?? subject).map { cutBytes($0, to: maxNameBytes) },
      databaseMicroseconds: 0, outsideMicroseconds: 0, calls: [], callsLeftOut: 0
    ).taking(now - begun.began, split: begun.split(at: now))
    recorder.with { recording, _ in recording.end(operation, of: request) }
    log(operation)
  }

  /// "" says nothing.
  private func text(_ given: String?) -> String? { given.flatMap { $0.isEmpty ? nil : $0 } }

  private func log(_ operation: API.ServerOperation) {
    // lookup: a line's handler puts its keys in an order of its own
    var said: Logger.Metadata = [
      "flow": "\(operation.name)", "outcome": "\(operation.outcome.rawValue)",
      "milliseconds": "\(operation.durationMicroseconds / 1_000)",
    ]
    said["part"] = operation.part.map { "\($0)" }
    said["word"] = operation.word.map { "\($0)" }
    said["detail"] = operation.detail.map { "\($0)" }
    said["subject"] = operation.subject.map { "\($0)" }
    said["caller"] = operation.caller.map { "\($0.kind.rawValue):\($0.id)" }
    logger.log(
      level: operation.outcome == .failed ? .error : .info, "flow ended", metadata: said,
      file: flowLinesFile)
  }
}
