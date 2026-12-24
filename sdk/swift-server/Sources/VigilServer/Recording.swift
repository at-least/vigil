import Foundation
import Synchronization
import VigilServerWire

/// A logger call, read into what vigil takes.
struct LoggedLine: Sendable {
  var line: API.ServerLine
  /// Where the call is in the source.
  var site: API.ServerSite
  /// The span the call was made in.
  var span: LocalSpan?
}

/// What a process records and holds until it is sent. It decides alone: every method is given the time, by the process's
/// own clock, which never steps back.
struct Recording: Sendable {
  /// What the cap on problems sent whole is of.
  private enum Subject: Hashable {
    case error(API.ServerSite, API.ServerSeverity)
    case operation(String, origin: String)
  }

  /// A subject's problems past the cap in this minute.
  private struct Counted {
    var count = 0
    /// The first one's, a logged error's.
    var message: String
  }

  let service: String
  /// A number in [0, 1), drawn for each local root that begins here and for each line written in no span.
  private let draw: @Sendable () -> Double
  private(set) var queue: Queue
  private var settings: HeldSettings?
  private var held = HeldTraces()
  private(set) var running = RunningTraces()
  /// The last `contextLines` lines of the process, oldest first, and whether each was sent as sampled.
  private var ring: [(line: API.ContextLine, isSampled: Bool)] = []
  private var minuteBegan: ContinuousClock.Instant
  // lookup: how many traces this minute sent whole for each subject
  private var sentWhole: [Subject: Int] = [:]
  // lookup: each is found by its subject, and sent in the order of `countedSubjects`
  private var counted: [Subject: Counted] = [:]
  /// The keys of `counted`, in the order each was first met.
  private var countedSubjects: [Subject] = []
  /// Whether a line or a span was recorded since the start, sent or not.
  private(set) var hasRecorded = false
  /// What the server asked its `Vigil` for, by the call it is for.
  private(set) var given: Set<Bootstrap> = []
  /// The last send is over, as `Vigil.run` is about to return: a record of a server that runs on is dropped, which else
  /// would wait for a send that never comes.
  private var isClosed = false

  /// What the held traces and the queue have together, the batch being sent among it.
  var bytes: Int { held.bytes + queue.bytes }

  init(
    service: String, limit: Int, now: ContinuousClock.Instant,
    draw: @escaping @Sendable () -> Double
  ) {
    self.service = service
    self.draw = draw
    queue = Queue(limit: limit)
    minuteBegan = now
  }

  // MARK: The settings

  mutating func take(_ answer: API.ServerSettings, at now: ContinuousClock.Instant) {
    settings = HeldSettings(answer, answeredAt: now)
  }

  /// None once vigil may have dropped the rate they hold.
  private func settings(at now: ContinuousClock.Instant) -> HeldSettings? {
    settings.flatMap { now - $0.answeredAt <= rateHeldFor ? $0 : nil }
  }

  // MARK: What the server does

  mutating func give(for bootstrap: Bootstrap) {
    given.insert(bootstrap)
  }

  /// A local root of the trace begins, whose sampling this answers: `end` or `leave` is called for it once.
  mutating func begin(
    traceID: String, carried: VigilEntry?, isFlagged: Bool, at now: ContinuousClock.Instant
  ) -> Sampling {
    let sampling = VigilServer.sampling(
      carried: carried, isFlagged: isFlagged, running: running.sampling(of: traceID),
      service: service, settings: settings(at: now), draw: draw())
    running.begin(traceID, sampling)
    return sampling
  }

  /// The span is gone, and will not end.
  mutating func leave(_ place: LocalSpan) {
    if place.spanID == place.root {
      running.end(place.traceID)
    }
  }

  /// A span's end: it is held with its trace, which goes when the span is the trace's root here.
  mutating func end(_ span: API.Span, _ place: LocalSpan, at now: ContinuousClock.Instant) {
    leave(place)
    hasRecorded = true
    if isClosed { return }
    var span = span
    span.isPastBudget =
      settings(at: now)?.isPastBudget(span.name, microseconds: span.durationMicroseconds) ?? false
    hold(place, at: now) { $0.add(span) }
    if place.spanID == place.root {
      release(place.root, at: now)
    }
    makeRoom(at: now)
  }

  mutating func log(_ logged: LoggedLine, at now: ContinuousClock.Instant) {
    hasRecorded = true
    if isClosed { return }
    record(logged, at: now)
    makeRoom(at: now)
  }

  private mutating func record(_ logged: LoggedLine, at now: ContinuousClock.Instant) {
    let settings = settings(at: now)
    let threshold = settings?.threshold ?? .error
    let errorSite = logged.line.severity.isAtOrAbove(threshold) ? logged.site : nil
    if let span = logged.span {
      let line = API.SpanLine(spanID: span.spanID, line: logged.line, errorSite: errorSite)
      hold(span, at: now) { $0.add(line) }
      remember(logged, isSampled: span.sampling.isSampled)
      return
    }
    let sampledAt = settings.flatMap { draw() < $0.rate ? $0.rate : nil }
    if let errorSite {
      send(logged.line, errorSite: errorSite, sampledAt: sampledAt, at: now)
    } else if sampledAt != nil {
      queue.append(
        .line(
          API.LooseLine(line: logged.line, errorSite: nil, sampledAt: sampledAt, before: [])))
    }
    remember(logged, isSampled: sampledAt != nil)
  }

  /// A logged error written in no span, with the process's lines before it: outside the sample, one past its site's cap
  /// is counted.
  private mutating func send(
    _ line: API.ServerLine, errorSite: API.ServerSite, sampledAt: Double?,
    at now: ContinuousClock.Instant
  ) {
    if sampledAt == nil {
      beginMinute(at: now)
      let subject = Subject.error(errorSite, line.severity)
      guard isUnderCap(subject) else {
        count(subject, message: line.message)
        return
      }
      sentWhole[subject, default: 0] += 1
    }
    var before: [API.ContextLine] = []
    var bytes = 0
    for (earlier, isSampled) in ring.reversed() where !isSampled {
      bytes += earlier.wireBytes
      if bytes > maxContextBytes { break }
      before.append(earlier)
    }
    queue.append(
      .line(
        API.LooseLine(
          line: line, errorSite: errorSite, sampledAt: sampledAt, before: before.reversed())))
  }

  private mutating func remember(_ logged: LoggedLine, isSampled: Bool) {
    if ring.count == contextLines {
      ring.removeFirst()
    }
    let place = logged.span.map { API.SpanPlace(traceID: $0.traceID, spanID: $0.spanID) }
    ring.append((API.ContextLine(line: logged.line, span: place), isSampled))
  }

  // MARK: The held traces

  private mutating func hold(
    _ place: LocalSpan, at now: ContinuousClock.Instant, _ add: (inout HeldTrace) -> Void
  ) {
    if held.add(to: place, at: now, add) {
      release(place.root, at: now)
    }
  }

  /// Keeps the held traces and the queue within their one limit. Past it, while the held traces are the larger part, those
  /// held longest are released, one after another, as one past its time is, until the two are under the limit or the held
  /// ones are no larger than the queue; and while the queue is, its oldest record goes. A trace of the sample that is
  /// released only moves to the queue and makes no room, so one record past the limit may release up to half of the limit
  /// in traces, and then drop the queue's oldest. So traces are held whole while a queue that vigil does not take is full,
  /// and what waits to be sent stays while many requests are open.
  private mutating func makeRoom(at now: ContinuousClock.Instant) {
    while bytes > queue.limit {
      if held.bytes <= queue.bytes, queue.dropOldest() { continue }
      guard let oldest = held.oldest else { return }
      release(oldest.root, at: now)
    }
  }

  /// Sends what is held of the local root's trace: whole when it is sampled, or when it holds a problem of a site or an
  /// operation the minute has sent few of; and else counts its problems. What comes of it later is held anew.
  private mutating func release(_ root: String, at now: ContinuousClock.Instant) {
    guard let trace = held.remove(root) else { return }
    if !trace.sampling.isSampled {
      let problems = problems(of: trace)
      guard !problems.isEmpty else { return }
      beginMinute(at: now)
      guard problems.contains(where: { isUnderCap($0.subject) }) else {
        for problem in problems {
          count(problem.subject, message: problem.message)
        }
        return
      }
      for subject in Set(problems.map(\.subject)) {
        sentWhole[subject, default: 0] += 1
      }
    }
    queue.append(.trace(trace.part), bytes: trace.bytes)
  }

  private func problems(of trace: HeldTrace) -> [(subject: Subject, message: String)] {
    trace.spans.filter(\.isProblem).map {
      (.operation($0.name, origin: trace.sampling.origin), "")
    }
      + trace.lines.compactMap { line in
        line.errorSite.map { (.error($0, line.line.severity), line.line.message) }
      }
  }

  // MARK: The cap on problems sent whole

  private func isUnderCap(_ subject: Subject) -> Bool {
    sentWhole[subject, default: 0] < problemTracesPerMinute
  }

  private mutating func count(_ subject: Subject, message: String) {
    if counted[subject] == nil {
      countedSubjects.append(subject)
    }
    counted[subject, default: Counted(message: message)].count += 1
  }

  /// Ends the minute that is over: one count record of each subject it counted problems of.
  private mutating func beginMinute(at now: ContinuousClock.Instant) {
    guard now - minuteBegan >= .seconds(60) else { return }
    minuteBegan = now
    sendCounts()
  }

  private mutating func sendCounts() {
    for subject in countedSubjects {
      guard let problems = counted[subject] else { continue }
      let counted: API.CountedSubject =
        switch subject {
        case .error(let site, let severity):
          .loggedError(
            API.CountedError(site: site, severity: severity, message: problems.message))
        case .operation(let name, let origin):
          .operation(API.CountedOperation(name: name, origin: origin))
        }
      queue.append(.counted(API.CountedProblems(of: counted, count: problems.count)))
    }
    counted = [:]
    countedSubjects = []
    sentWhole = [:]
  }

  // MARK: The sender's calls

  /// What no call of the server's brings: the end of a minute, and of a trace's time to be held.
  mutating func tick(at now: ContinuousClock.Instant) {
    beginMinute(at: now)
    while let oldest = held.oldest, now - oldest.since >= maxHeldTrace {
      release(oldest.root, at: now)
    }
    makeRoom(at: now)
  }

  /// At a stop: every held trace and count goes into the queue.
  mutating func finish(at now: ContinuousClock.Instant) {
    while let oldest = held.oldest {
      release(oldest.root, at: now)
    }
    sendCounts()
  }

  /// Lets go of all it holds, and answers what of it would have been sent.
  mutating func close(at now: ContinuousClock.Instant) -> Dropped {
    finish(at: now)
    let unsent = queue.unsent
    queue = Queue(limit: queue.limit)
    ring = []
    isClosed = true
    return unsent
  }

  /// Whether the settings are to be asked for: none were answered, or the last answer is a day old.
  func areSettingsDue(at now: ContinuousClock.Instant) -> Bool {
    settings.map { now - $0.answeredAt > settingsMaxAge } ?? true
  }

  mutating func takeBatch(at now: Date) -> [API.ServerRecord] {
    queue.takeBatch(bytesAtMost: batchLimitBytes - batchFieldsBytes, at: now)
  }

  mutating func finishBatch() {
    queue.finishBatch()
  }

  /// A line of the SDK's own, of some hundred bytes: the next record or `tick` makes room for it.
  mutating func say(_ message: String) {
    queue.append(.own(ownLine(message, at: Date())))
  }
}

/// The one `Recording` of a process, behind a lock that is held while a record is handed over and never across a send: a
/// logger call and a span's end wait for no network.
final class Recorder: Sendable {
  private let recording: Mutex<Recording>
  let now: @Sendable () -> ContinuousClock.Instant

  init(
    service: String, limit: Int = maxRecorderBytes,
    now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
    draw: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
  ) {
    self.now = now
    recording = Mutex(
      Recording(service: service, limit: limit, now: now(), draw: draw))
  }

  func with<Answer: Sendable>(
    _ work: (inout Recording, ContinuousClock.Instant) -> Answer
  ) -> Answer {
    // read inside the lock, so each work's time is at or after the one's before it
    recording.withLock { work(&$0, now()) }
  }
}
