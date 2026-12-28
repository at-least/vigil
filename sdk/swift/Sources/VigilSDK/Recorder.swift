import Foundation
import Synchronization
import VigilWire

/// One launch's lines, kept on the device, and its records, sent in batches. `log` returns at once; the one serial queue
/// writes and seals, in the order it was asked. A send never holds that queue: a Task beside it awaits vigil's answer, one
/// call at a time, and gives each answer to the queue, so what the app logs, begins or ends and what MetricKit hands over
/// while a send is under way is on the disk before the answer.
///
/// A disk failure (iOS reports "No space left on device" from the field) stops the recorder for the rest of the
/// launch and is said once through `say` (the system log): the app it runs in must not fail over its logging.
///
/// `elapsedMs` is a monotonic clock an operation's duration and the wait after a failed send are read by, as the wall clock
/// `now` can step back meanwhile.
final class Recorder: Sendable {
  static let tickInterval: TimeInterval = 30
  /// The most operations running at once: a guess, measured on no app. It bounds `operations.running`, which each end
  /// writes again.
  static let maxRunningOperations = 100
  /// The most bytes of the app's calls that wait for the disk: a guess, measured on no app.
  static let maxWaitingBytes = 4 << 20
  /// What a call that waits holds beside its texts, so that empty ones are bounded too: a guess.
  static let callBytes = 256

  let installID: String
  private let tickInterval: TimeInterval
  /// Called once the timer is cancelled and holds its handler, and by that this recorder, no more, for tests: libdispatch
  /// lets a handler go some time after `cancel()` returned, by when the queue may have done other work.
  private let whenTimerIsCancelled: (@Sendable () -> Void)?
  private let now: @Sendable () -> Date
  private let elapsedMs: @Sendable () -> Int64
  /// `recording`'s executor, given the app's calls itself: tasks begun one for each would reach the actor in any order.
  private let queue: DispatchSerialQueue
  private let sender: any Sender
  private let recording: Recording
  /// The app's threads count here as the queue does: a call of the app's returns at once, so it can wait for no task and
  /// no actor to say whether there is room, and a stream bounds how many wait and not their bytes.
  private let waiting = Mutex(Waiting())

  /// What the app's calls gave `queue` and it has not written yet, in bytes, and how many calls were dropped as past
  /// `maxWaitingBytes`, by what they were: an app that logs faster than the disk writes would else hold its lines in memory
  /// until the system ends it.
  private struct Waiting {
    var bytes = 0
    var dropped: ThrownAway = [:]
  }

  init(
    dir: URL, launch: API.AppLaunch, sender: any Sender, now: @escaping @Sendable () -> Date,
    elapsedMs: @escaping @Sendable () -> Int64, say: @escaping @Sendable (String) -> Void,
    limits: BatchQueue.Limits = .app, tickInterval: TimeInterval = Recorder.tickInterval,
    whenTimerIsCancelled: (@Sendable () -> Void)? = nil
  ) {
    installID = launch.installID
    self.sender = sender
    self.tickInterval = tickInterval
    self.whenTimerIsCancelled = whenTimerIsCancelled
    self.now = now
    self.elapsedMs = elapsedMs
    queue = DispatchSerialQueue(label: "vigil")
    recording = Recording(
      queue: queue, dir: dir, limits: limits, launch: launch, now: now, elapsedMs: elapsedMs,
      say: say)
  }

  /// Opens the ring and the queue, whose first batch of the launch is its start (vigil counts a launch by it), and sends at
  /// once: an app that dies before the first timer tick still sends, and a queue that launches dying young left past its
  /// limit is trimmed, whatever vigil answers.
  func start() {
    queue.async {
      self.run {
        $0.timer = self.makeTimer(after: self.tickInterval, repeating: self.tickInterval) {
          try self.tick($0)
        }
        try $0.open()
        try self.send($0)
      }
    }
  }

  /// A timer on `queue` that does `work`.
  private func makeTimer(
    after interval: TimeInterval, repeating: TimeInterval = .infinity,
    _ work: @escaping @Sendable (isolated Recording) throws -> Void
  ) -> any DispatchSourceTimer {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + interval, repeating: repeating)
    timer.setEventHandler { self.run(work) }
    timer.setCancelHandler(handler: whenTimerIsCancelled)
    timer.resume()
    return timer
  }

  /// Stops recording for the launch and says `diskFailure` once: called in place of `start` when the disk failed
  /// before the recorder could.
  func stop(_ diskFailure: any Error) {
    queue.async { self.run { _ in throw diskFailure } }
  }

  /// Appends the line to the ring. With a `site` (the app's lines; the SDK's own have none, nil), a line at `error` or above
  /// is also an error: the launch's first at that site is sent at the next tick with the times that the site came until it
  /// was sealed, so a loop that logs one error a hundred times sends one record with its count. The site sends no more in
  /// the launch.
  func log(
    _ severity: Vigil.Severity, _ message: String, attributes: [String: String] = [:],
    site: API.SwiftSite?
  ) {
    let at = now()
    // cut here: what waits for the queue is held to a bound too
    let attributes = VigilSDK.attributes(of: attributes)
    let message = bounded(message, to: maxMessageBytes)
    let error = site.flatMap { site in
      severity.ofAnError.map {
        // the times the site comes until it is sealed are counted into it there, and the rest is of when it is written
        API.AppError(
          at: at, severity: $0, message: message, attributes: attributes, count: 1,
          site: .swift(site), before: [])
      }
    }
    give(message.utf8.count + bytes(of: attributes), error == nil ? .lines : .records) {
      // the error first, so that the lines before it are without its own
      if let error, let site { try $0.report(error, at: site) }
      try $0.append(severity, message, at: at, attributes: attributes)
    }
  }

  /// Gives `queue` the `work` of a call of the app's whose texts take `bytes`, and answers whether it did: past what may
  /// wait the call is dropped, which the next tick counts as the `kind` it was, unless it is one to take `always`.
  @discardableResult
  private func give(
    _ bytes: Int, _ kind: API.DroppedKind, always: Bool = false,
    _ work: @escaping @Sendable (isolated Recording) throws -> Void
  ) -> Bool {
    let size = bytes + Self.callBytes
    let isTaken = waiting.withLock {
      let isTaken = always || $0.bytes + size <= Self.maxWaitingBytes
      if isTaken { $0.bytes += size } else { $0.dropped[kind, default: 0] += 1 }
      return isTaken
    }
    if isTaken {
      queue.async {
        self.run(work)
        self.waiting.withLock { $0.bytes -= size }
      }
    }
    return isTaken
  }

  /// Seals the whole ring as a batch of its own and sends what is queued (`Vigil.sendLines`). An empty ring sends nothing.
  func sendLines() {
    // a person asked for it once, so it is dropped by no bound
    give(0, .lines, always: true) {
      guard try $0.sealLines() else { return }
      try self.send($0)
    }
  }

  /// Begins the operation `name` (`Vigil.operation`): its ids now, its record on the recorder's queue, which keeps it
  /// in `operations.running` until it ends. One named "" is not recorded, said in a line, as vigil refuses it; nor one
  /// begun while `maxRunningOperations` run, as an app that never ends one would grow what is kept of them past any
  /// bound.
  func begin(_ name: String) -> Vigil.Operation {
    let start = now()
    let startElapsedMs = elapsedMs()
    let ids = SpanIDs.random()
    let begun = Begun(
      name: cutBytes(name, to: maxNameBytes), traceID: ids.traceID, spanID: ids.spanID,
      startMs: milliseconds(start))
    let isGiven = give(begun.name.utf8.count, .records) {
      if begun.name.isEmpty {
        try $0.append(.warn, "vigil.operation status=refused reason=empty_name", at: start)
      } else if $0.running.count >= Self.maxRunningOperations {
        try $0.append(
          .warn,
          "vigil.operation status=refused reason=too_many_running running=\($0.running.count)",
          at: start)
        $0.threwAway([.records: 1])
      } else {
        $0.running.append(begun)
        try $0.batches.begin(begun)
      }
    }
    return Vigil.Operation(traceparent: ids.traceparent) { outcome in
      // the end of one that waits or runs is dropped by no bound: it would stay running, and there are no more of them
      // than of those, as each ends once
      guard isGiven else { return }
      let durationMs = self.elapsedMs() - startElapsedMs
      let end = End(outcome)
      self.queue.async { self.run { try $0.ended(begun, end, durationMs: durationMs) } }
    }
  }

  /// Queues each MetricKit diagnostic payload, as Apple wrote it, and sends: a crash is sent without waiting for the
  /// timer. None is dropped for what waits: they are few, and Apple hands each over once.
  func report(diagnostics: [DiagnosticPayload]) {
    let at = now()
    queue.async {
      self.run {
        for payload in diagnostics { try $0.report(payload, at: at) }
        try self.send($0)
      }
    }
  }

  /// Holds the recorder's queue while `calls` runs, for tests of what waits for it.
  func whileHeld(_ calls: () -> Void) {
    queue.suspend()
    calls()
    queue.resume()
  }

  /// Waits until the recorder's queue has done what was asked of it before, for tests: a send may still be under way.
  func settleWrites() async {
    await withCheckedContinuation { settled in queue.async { settled.resume() } }
  }

  /// Waits until the recorder's queue has done what was asked of it before and no send is under way, for tests.
  func settle() async {
    await recording.sending?.value
    // the queue's work that took the last answer has ended too, and holds the recorder no more
    await settleWrites()
  }

  /// The id of the batch that was picked, is in memory and is not given to who sends it yet, for tests.
  var idOfTheBatchPicked: String? { get async { await recording.next?.head.batchID } }

  /// Asks for a tick, as the timer does, and waits for its writes alone, for tests that hold a send.
  func tickWrites() async {
    queue.async { self.run { try self.tick($0) } }
    await settleWrites()
  }

  /// Runs a tick and waits until what it sends is answered, for tests.
  func tickNow() async {
    await tickWrites()
    await settle()
  }

  /// Seals the launch's records and sends what is queued.
  private func tick(_ recording: isolated Recording) throws {
    try recording.sealUnlessCountsWait()
    try send(recording)
  }

  /// Deletes the oldest batches past the queue's limit, whether vigil answers, fails or has not answered yet, as launches
  /// that each end before their first answer fail no send; then sends what is queued. While a call is under way the sending
  /// is left to it: its answer brings the next, of what was sealed meanwhile too.
  private func send(_ recording: isolated Recording) throws {
    recording.threwAway(try recording.batches.trim(beingSent: recording.beingSent))
    recording.threwAway(
      waiting.withLock {
        defer { $0.dropped = [:] }
        return $0.dropped
      })
    // before the answer that may be awaited: a kill until then would lose the count of what is deleted already
    try recording.recordThrownAway()
    guard recording.sending == nil else { return }
    try recording.pickNext()
    guard recording.next != nil else { return }
    // of the actor, as this function is, whose queue is free while an answer is awaited; it takes each batch as it comes to
    // it, and so holds one alone
    recording.sending = Task {
      while let batch = recording.takeNext() {
        // the clock is read as the call is made, as vigil sets each time in the batch right by it
        let answer = await self.sender.send(batch.sent(at: self.now()))
        self.take(answer, recording)
      }
    }
  }

  /// Takes vigil's `answer` to the batch being sent, and picks the next.
  private func take(_ answer: Sent, _ recording: isolated Recording) {
    recording.run {
      guard let wait = try $0.take(answer) else {
        try $0.pickNext()
        if $0.next == nil { $0.sending = nil }
        return
      }
      // after a failure the next call is the next `send`'s, which lists the queue anew: picked here, the clock of a device
      // that slept may be past the wait, and the batch that failed is no longer among those listed
      $0.sending = nil
      $0.retry?.cancel()
      // a time that is named may be a second, which is not left to the tick
      $0.retry = self.makeTimer(after: wait) {
        // the timer measured the wait, by a clock that stands still as the device sleeps: `elapsedMs` may read a moment less
        $0.nextSendAtMs = nil
        try self.send($0)
      }
    }
  }

  /// Does `work` on what `queue`, which runs this, records: nothing once the recorder has stopped.
  private func run(_ work: @Sendable (isolated Recording) throws -> Void) {
    recording.assumeIsolated { $0.run(work) }
  }
}

private func bytes(of attributes: [API.Attribute]) -> Int {
  attributes.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
}

/// What the recorder writes and seals, and how its sending goes: `queue`'s alone, so no caller of the app's waits for it.
private actor Recording {
  private static let maxBackoff: TimeInterval = 30 * 60
  private static let backoffSteps = 6

  private let queue: DispatchSerialQueue
  private let dir: URL
  private let launch: API.AppLaunch
  private let now: @Sendable () -> Date
  private let elapsedMs: @Sendable () -> Int64
  private let say: @Sendable (String) -> Void
  private let ring: Ring
  let batches: BatchQueue
  /// Held, as a timer no one holds is cancelled.
  var timer: (any DispatchSourceTimer)?
  /// The timer that sends once the wait after a failed send has passed.
  var retry: (any DispatchSourceTimer)?
  /// Whether the queue opened: from then on `operations.running` holds this launch's operations alone.
  private var opened = false
  private var stopped = false
  /// The sending under way, nil while there is none. One the recorder stopped under stays, and ends with its
  /// answer, or with no call where none was made yet.
  var sending: Task<Void, Never>?
  /// The batch to send next, until `sending` takes it or the recorder stops.
  private(set) var next: SealedBatch?
  /// The file of the batch that `next` is or that was sent and is not answered yet, which no trim deletes.
  private(set) var beingSent: URL?
  private var failures = 0
  /// When the wait after a failure ends, by `elapsedMs`: waited out by `now`, a device's date set back a day would hold every
  /// send up for that day. nil where the last call did not fail.
  var nextSendAtMs: Int64?
  /// The sites the launch reported a logged error of.
  private var reportedSites: Set<API.SwiftSite> = []
  /// The reasons vigil refused a batch for, said once a launch each.
  private var refusalsSaid: Set<String> = []
  /// The operations begun and not yet ended, oldest first: an error takes the last one's trace and span.
  var running: [Begun] = []
  /// How much the SDK threw away and has not written yet.
  private var thrownAway: ThrownAway = [:]

  nonisolated var unownedExecutor: UnownedSerialExecutor {
    // unsafe: names queue without holding it, which the actor itself holds for as long as it is
    unsafe queue.asUnownedSerialExecutor()
  }

  init(
    queue: DispatchSerialQueue, dir: URL, limits: BatchQueue.Limits, launch: API.AppLaunch,
    now: @escaping @Sendable () -> Date, elapsedMs: @escaping @Sendable () -> Int64,
    say: @escaping @Sendable (String) -> Void
  ) {
    self.queue = queue
    self.dir = dir
    self.launch = launch
    self.now = now
    self.elapsedMs = elapsedMs
    self.say = say
    ring = Ring(file: dir.appendingPathComponent("ring.lines"), say: say)
    batches = BatchQueue(dir: dir, limits: limits, say: say)
  }

  /// Does the work, unless a failure stopped the launch's recording, which the work's own failure does.
  func run(_ work: (isolated Recording) throws -> Void) {
    guard !stopped else { return }
    do {
      try work(self)
    } catch {
      stopped = true
      say("vigil stopped recording: \(error)")
      // the operations this launch began will end unrecorded: left on disk, the next launch would send those the app
      // ended as not ended; a disk that refuses this too leaves them. Before the queue opened, the file is the launch
      // before's, which the next launch records
      if opened {
        try? batches.forgetRunning()
      }
      // nothing runs after a stop: left, a timer would wake the queue for the life of the process, and its handler keep
      // the recorder
      for timer in [timer, retry] { timer?.cancel() }
      timer = nil
      retry = nil
      // a batch that was picked and not taken yet is not sent, and stays on the disk for the next launch: left here, its up
      // to some MB would be held for the life of the process
      next = nil
    }
  }

  /// Opens the ring and then the queue, which records what the launch before never ended with the lines of it that the ring
  /// holds.
  func open() throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if try ring.open() { threwAway([.lines: 1]) }
    let unread = try batches.open(
      launch: launch, at: now(), previousLines: try ring.lastOfTheLastLaunch())
    threwAway([.records: unread])
    opened = true
    try ring.beginLaunch()
  }

  /// Keeps the line in the ring.
  func append(
    _ severity: Vigil.Severity, _ message: String, at: Date, attributes: [API.Attribute] = []
  ) throws {
    try ring.append(
      API.LineBefore(at: at, severity: severity.wire, message: message, attributes: attributes))
  }

  /// Records `error`, the launch's first at `site`, with the trace of the operation that runs and the lines before it, or
  /// counts it.
  func report(_ error: API.AppError, at site: API.SwiftSite) throws {
    guard !batches.countAgain(site), reportedSites.insert(site).inserted else { return }
    var error = error
    error.traceID = running.last?.traceID
    error.spanID = running.last?.spanID
    error.before = try ring.last()
    try batches.append(.loggedError(error), at: error.at, now: now())
    try batches.sealIfFull()
  }

  /// Seals `payload`, which MetricKit gave the app at `at`, with the lines before the time that it tells of ends, or counts
  /// it as thrown away where it is past what a batch holds.
  ///
  /// MetricKit gives a payload some time after the launch it tells of, and names no launch, so which lines are that launch's
  /// is known by the time alone: both the payload's `timeStampEnd` and a line's `at` are the device's clock. What was logged
  /// after that end, by this launch among others, came after what the payload holds. The end may be hours after a crash, and
  /// the last lines before it then of a launch between: nothing in the payload tells. Where the ring has let go of every line
  /// before it, there is none.
  func report(_ payload: DiagnosticPayload, at: Date) throws {
    let diagnostic = API.AppDiagnostic(
      at: at,
      diagnostic: API.MetricKitDiagnostic(
        payloadJSON: String(decoding: payload.json, as: UTF8.self)),
      before: try ring.last(before: payload.end))
    if try !batches.seal(diagnostic) { threwAway([.records: 1]) }
  }

  /// Seals the whole ring for support, and answers whether it held a line.
  func sealLines() throws -> Bool {
    let kept = try ring.all()
    guard !kept.lines.isEmpty else { return false }
    // the whole ring has room in a batch: what is left out are the lines that do not read
    try batches.seal(
      API.KeptLines(at: now(), lines: kept.lines, leftOut: kept.unreadable), beingSent: beingSent)
    return true
  }

  /// Records that `begun` ended, a failed one with the lines before its end. One whose word is "" is not recorded, said in
  /// a line, as one named "" is.
  func ended(_ begun: Begun, _ end: End, durationMs: Int64) throws {
    // one refused never ran
    guard let index = running.firstIndex(where: { $0.spanID == begun.spanID }) else { return }
    running.remove(at: index)
    if end.word == "" {
      try append(.warn, "vigil.operation status=refused reason=empty_word", at: now())
    } else {
      // the record first: a kill between the two leaves it ended and still running, and the next launch records none that
      // is recorded
      try batches.append(
        .operation(
          begun.record(
            end, durationMs: durationMs, before: end.outcome == .failed ? try ring.last() : [])),
        at: date(ofMilliseconds: begun.startMs + durationMs), now: now())
    }
    try batches.ended(stillRunning: running)
    try batches.sealIfFull()
  }

  /// Seals the launch's records, counts alone as of now (`BatchQueue.sealAsOf`). Counts of what was thrown away are no
  /// reason alone to seal a batch while the last call failed or the queue has no room for it: each would push out a batch,
  /// which is counted in turn, and an app that does nothing offline would lose them all. Only a tick comes here:
  /// `BatchQueue.open` leaves counts alone waiting, and, unlike the Android SDK's drain at a crash, nothing seals as the
  /// process ends, as this SDK sets no handler for a crash (MetricKit reports one at a later launch) and stops for a disk
  /// failure alone, after which nothing is written.
  func sealUnlessCountsWait() throws {
    let waits = try batches.holdsCountsAlone && (failures > 0 || !batches.hasRoomForPending())
    if !waits { try batches.sealAsOf(now()) }
  }

  /// Counts what was thrown away, until `recordThrownAway`.
  func threwAway(_ gone: ThrownAway) { thrownAway.merge(gone, uniquingKeysWith: together) }

  /// Records what was thrown away since the last, which the next tick seals.
  func recordThrownAway() throws {
    let at = now()
    for what in API.DroppedKind.known {
      guard let count = thrownAway[what], count > 0 else { continue }
      try batches.append(.dropped(API.Dropped(at: at, what: what, count: count)), at: at, now: at)
      try batches.sealIfFull()
    }
    thrownAway = [:]
  }

  /// Picks the oldest batch queued as the next to send, one sealed while a call was under way among them: none while a
  /// failure's wait lasts, and once nothing is left. A file that is not to be sent (`BatchQueue.read`) is thrown away.
  func pickNext() throws {
    if nextSendAtMs.map({ elapsedMs() < $0 }) != true {
      while next == nil, let file = try batches.takeOldest() {
        if let batch = try batches.read(file, at: now()) {
          next = batch
          beingSent = file
        } else {
          threwAway(try batches.throwAway(file))
        }
      }
    }
    try recordThrownAway()
  }

  /// Gives the batch that was picked to who sends it: none once the recorder stopped, which it may have since the pick, as
  /// `run` lets go of it then.
  func takeNext() -> SealedBatch? {
    defer { next = nil }
    return next
  }

  /// Takes vigil's `answer` to the batch being sent, and answers how many seconds the next call waits after a failure, nil
  /// after none.
  func take(_ answer: Sent) throws -> TimeInterval? {
    guard let file = beingSent else { return nil }
    beingSent = nil
    if case .later(let reason, let after) = answer {
      try batches.giveWayToNewerLines(file)
      return later(reason, after)
    }
    // vigil had its say of the batch, and the next failure is the first of its streak
    try FileManager.default.removeItem(at: file)
    failures = 0
    nextSendAtMs = nil
    if case .refused(let reason) = answer, refusalsSaid.insert(reason).inserted {
      try append(.warn, "vigil.send status=refused reason=\(reason)", at: now())
    }
    return nil
  }

  /// vigil could not be reached: said once a streak, and sent again after the time that it named, at most the longest
  /// backoff, or after a backoff where it named none.
  private func later(_ reason: String, _ after: Duration?) -> TimeInterval {
    if failures == 0 {
      say("vigil could not send, will retry: \(reason)")
    }
    failures += 1
    let backoff = Recorder.tickInterval * Double(1 << min(failures - 1, Self.backoffSteps))
    let wait = min(Self.maxBackoff, after.map { $0 / .seconds(1) } ?? backoff)
    nextSendAtMs = elapsedMs() + Int64(wait * 1_000)
    return wait
  }
}
