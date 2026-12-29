import Foundation
import Synchronization
import VigilServerWire

/// A logger call, read into what vigil takes.
struct LoggedLine: Sendable {
  var line: API.LineBefore
  /// Nil below `warning`, and of the line that a flow's end writes, whose row says it all: the line is held for an error
  /// that may come after it, and is none itself.
  var severity: API.ErrorSeverity?
  /// Where the call is in the source.
  var site: API.ServerSite
  var place: LinePlace?
}

/// Where in the server's work a line was written: the operation, and the request that it is of.
struct LinePlace: Sendable {
  var traceID: String
  var spanID: String
  var request: (number: Int, names: RequestNames)?

  init(_ span: LocalSpan) {
    traceID = span.traceID
    spanID = span.spanID
    request = span.request.map { ($0.number, $0.names) }
  }
}

/// What a process records and holds until it is sent. It decides alone: every method is given the time, by the process's
/// own clock, which never steps back, and by the machine's where a record says when.
struct Recording: Sendable {
  private(set) var queue: Queue
  /// The last lines of each request that runs.
  private(set) var held: HeldLines
  /// Those of the process, whatever they are of.
  private var last = LastLines()
  private var minuteBegan: ContinuousClock.Instant
  private var errors = ErrorMinute()
  /// Whether a line or a span was recorded since the start, sent or not.
  private(set) var hasRecorded = false
  /// What the server asked its `Vigil` for, by the call it is for.
  // lookup: each call is asked for by itself
  private(set) var given: Set<Bootstrap> = []
  /// The flows whose rule waits, is on its way or was stored.
  // lookup: each is asked for by its name
  private var saidRules: Set<String> = []
  /// The flow that ran first under each name, and whether another that ran under it was said: as many as the server's code has.
  // lookup: each is asked for by its name
  private var flows: [String: (first: any Flow.Type, isAnotherSaid: Bool)] = [:]
  private var hasMetLongCaller = false
  private var nextRequest = 0
  /// Nothing is recorded any more: the last send is over, as `Vigil.run` is about to return, or none ever comes, as of
  /// `Vigil.sendingNothing`. A record would else wait for a send that never comes.
  private var isClosed = false

  init(queueLimit: Int, heldLineLimit: Int, now: ContinuousClock.Instant) {
    queue = Queue(limit: queueLimit)
    held = HeldLines(limit: heldLineLimit)
    minuteBegan = now
  }

  // MARK: What the server does

  mutating func give(for bootstrap: Bootstrap) {
    given.insert(bootstrap)
  }

  /// The number by which the lines of a request that begins are held, until `forget`.
  mutating func beginRequest() -> Int {
    defer { nextRequest += 1 }
    return nextRequest
  }

  mutating func forget(request: Int) {
    held.forget(request)
  }

  /// A flow is about to run: whether it is to say its rule first, and, where another flow ran under the name before it and
  /// that is not said yet, that one. The rule of the first alone is sent, or the two would take turns at it.
  mutating func meet(_ flow: any Flow.Type, named name: String) -> (
    lacksRule: Bool, firstOfTheName: (any Flow.Type)?
  ) {
    guard let known = flows[name] else {
      flows[name] = (flow, false)
      return (lacksRule(of: name), nil)
    }
    if known.first == flow { return (lacksRule(of: name), nil) }
    flows[name]?.isAnotherSaid = true
    return (false, known.isAnotherSaid ? nil : known.first)
  }

  private func lacksRule(of flow: String) -> Bool { !isClosed && !saidRules.contains(flow) }

  /// A caller's id was too long: whether it is the first.
  mutating func meetLongCaller() -> Bool {
    defer { hasMetLongCaller = true }
    return !hasMetLongCaller
  }

  /// Before the run that is about to begin: once, however many runs of the flow begin at a time.
  mutating func say(_ rule: API.FlowRule) {
    guard lacksRule(of: rule.name) else { return }
    saidRules.insert(rule.name)
    append(SizedRecord(.flow(rule)))
  }

  /// An operation ended. That a span did is `hasRecorded`'s.
  mutating func end(_ operation: SizedRecord, ofASpan: Bool, of request: RequestNames?) {
    if ofASpan { hasRecorded = true }
    append(operation, of: request)
  }

  /// `error` is what the line is as an error, with no lines before it, nil where it is none.
  mutating func log(
    _ logged: LoggedLine, bytes: Int, as error: SizedRecord?, at now: ContinuousClock.Instant
  ) {
    hasRecorded = true
    if isClosed { return }
    let request = logged.place?.request
    if let severity = logged.severity, var error {
      beginMinute(at: now)
      if errors.admit(logged.line, severity, at: logged.site) {
        error.put(before: request.map { held.lines(of: $0.number) } ?? last)
        append(error, of: request?.names)
      }
    }
    last.add(logged.line, bytes: bytes)
    if let request { held.add(logged.line, bytes: bytes, to: request.number) }
  }

  /// Puts the record behind those that wait, of which the oldest go where they are too many.
  private mutating func append(_ record: SizedRecord, of request: RequestNames? = nil) {
    if isClosed { return }
    queue.append(record, of: request)
    while queue.bytes > queue.limit, let dropped = queue.dropOldest() {
      forgetRules(in: [dropped])
    }
  }

  /// What was thrown away was not stored: the flow's next run says its rule again.
  private mutating func forgetRules(in records: [API.ServerSent]) {
    for case .flow(let rule) in records {
      saidRules.remove(rule.name)
    }
  }

  // MARK: The sender's calls

  /// Ends the minute that is over: its counts are sent.
  mutating func beginMinute(at now: ContinuousClock.Instant) {
    guard now - minuteBegan >= .seconds(60) else { return }
    minuteBegan = now
    sendCounts()
  }

  /// The minute's counts go into the queue, whether it is over or not, as a stop has them.
  mutating func sendCounts() {
    for further in errors.end() {
      append(SizedRecord(.moreErrors(further)))
    }
  }

  /// What a batch is made for.
  enum Occasion: Equatable {
    /// What waits; where nothing does, a sign of life where one `isDue`.
    case round(signOfLifeIsDue: Bool)
    /// What waits as the process stops, with that it does behind the last record where it was asked to.
    case stop(isAskedFor: Bool)
  }

  /// The next batch's records, nil where there is nothing to say, and whether they are all that waited. What was thrown
  /// away since the last batch stands first, and is no reason for a batch: a vigil that refuses every one would else be
  /// sent the next at once, to be told of it.
  mutating func takeBatch(_ occasion: Occasion, at now: Date) -> (
    records: [API.ServerSent], tookAll: Bool
  )? {
    let waited = queue.takeBatch(bytesAtMost: batchLimitBytes - batchFieldsBytes)
    let tookAll = queue.count == 0
    var end: [API.ServerSent] = []
    switch occasion {
    case .round(let signOfLifeIsDue):
      if waited.isEmpty, !signOfLifeIsDue { return nil }
    case .stop(let isAskedFor):
      if isAskedFor, tookAll {
        end = [.stopped(API.Stopped(at: now))]
      } else if waited.isEmpty, queue.dropped == DroppedCounts() {
        return nil
      }
    }
    return (queue.takeDropped(at: now) + waited + end, tookAll)
  }

  mutating func finishBatch() {
    queue.finishBatch()
  }

  mutating func throwAwayBatch(_ records: [API.ServerSent]) {
    queue.throwAwayBatch(records)
    forgetRules(in: records)
  }

  /// Lets go of all it holds, and answers what of it would have been sent, and what was dropped that no batch says.
  mutating func close() -> (unsent: [API.ServerSent], dropped: DroppedCounts) {
    sendCounts()
    let left = (queue.unsent, queue.dropped)
    queue = Queue(limit: queue.limit)
    held = HeldLines(limit: held.limit)
    last = LastLines()
    isClosed = true
    return left
  }
}

/// The one `Recording` of a process, behind a lock that is held while a record is handed over and never across a send: a
/// logger call and a span's end wait for no network.
final class Recorder: Sendable {
  private let recording: Mutex<Recording>
  let now: @Sendable () -> ContinuousClock.Instant
  /// The machine's clock, which a record says its time by.
  let date: @Sendable () -> Date
  /// Writes a line where the server's operator reads it, of a mistake in the server's own code that vigil cannot see.
  let say: @Sendable (String) -> Void

  init(
    queueLimit: Int = maxQueueBytes, heldLineLimit: Int = maxHeldLineBytes,
    now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
    date: @escaping @Sendable () -> Date = { Date() },
    say: @escaping @Sendable (String) -> Void
  ) {
    self.say = say
    self.now = now
    self.date = date
    recording = Mutex(Recording(queueLimit: queueLimit, heldLineLimit: heldLineLimit, now: now()))
  }

  func log(_ logged: LoggedLine) {
    let bytes = logged.line.wireBytes
    let error = logged.severity.map {
      SizedRecord(
        .loggedError(
          API.ServerError(
            at: logged.line.at, severity: $0, message: logged.line.message,
            attributes: logged.line.attributes, site: logged.site, traceID: logged.place?.traceID,
            spanID: logged.place?.spanID, before: [])))
    }
    with { $0.log(logged, bytes: bytes, as: error, at: $1) }
  }

  func end(_ operation: API.ServerOperation, of request: RequestNames?) {
    let sized = SizedRecord(.operation(operation))
    with { recording, _ in recording.end(sized, ofASpan: operation.kind != .flow, of: request) }
  }

  func with<Answer: Sendable>(
    _ work: (inout Recording, ContinuousClock.Instant) -> Answer
  ) -> Answer {
    // read inside the lock, so each work's time is at or after the one's before it
    recording.withLock { work(&$0, now()) }
  }
}

/// A request that the server answers: what its records and its lines are held by, for as long as any work of it has it in
/// its context.
final class ServedRequest: Sendable {
  let names = RequestNames()
  let number: Int
  private let recorder: Recorder

  init(recorder: Recorder) {
    self.recorder = recorder
    number = recorder.with { recording, _ in recording.beginRequest() }
  }

  /// Never while the recorder's lock is held, which `LinePlace` sees to: a line takes no `ServedRequest` with it there.
  deinit {
    recorder.with { recording, _ in recording.forget(request: number) }
  }
}
