import Foundation
import Synchronization
import VigilWire

/// One launch's items, kept on the device and sent in batches. `log` returns at once; the one serial queue writes and
/// seals, in the order it was asked. A send never holds that queue: a Task beside it awaits vigil's answer, one call at
/// a time, and gives each answer to the queue, so what the app logs, begins or ends and what MetricKit hands over while
/// a send is under way is on the disk before the answer.
///
/// A disk failure (iOS reports "No space left on device" from the field) stops the recorder for the rest of the
/// launch and is said once through `say` (the system log): the app it runs in must not fail over its logging.
///
/// `kept` is the settings kept on the device, read once by `Vigil.open`, which the launch samples by where
/// `Sampling.of` takes them: nil where none were kept or none could be read, and the launch asks for them. `budgets` is each operation's time budget by name from those settings, nil
/// where the launch samples by none (`Sampling.budgets`). `elapsedMs` is a monotonic clock an operation's duration
/// and the wait after a failed send are read by, as the wall clock `now` can step back meanwhile.
final class Recorder: Sendable {
  static let tickInterval: TimeInterval = 30
  /// The most operations running at once: a guess, measured on no app. It bounds `operations.running`, which each end
  /// writes again; the next launch sends each one never ended in a batch of its own, which `maxAttributes` attributes
  /// of `maxNameBytes` and `maxValueBytes` keep under a batch's limit however JSON escapes them.
  static let maxRunningOperations = 100
  /// The most bytes of the app's calls that wait for the disk: a guess, measured on no app.
  static let maxWaitingBytes = 4 << 20
  /// What a call that waits holds beside its texts, so that empty ones are bounded too: a guess.
  static let callBytes = 256

  let installID: String
  private let launch: API.Launch
  private let budgets: [String: Int64]?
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
  /// `maxWaitingBytes`: an app that logs faster than the disk writes would else hold its lines in memory until the
  /// system ends it.
  private struct Waiting {
    var bytes = 0
    var dropped = 0
  }

  init(
    dir: URL, launch: API.Launch, sender: any Sender, now: @escaping @Sendable () -> Date,
    elapsedMs: @escaping @Sendable () -> Int64, say: @escaping @Sendable (String) -> Void,
    kept: KeptSettings?, budgets: [String: Int64]?,
    limits: LogQueue.Limits = .app, tickInterval: TimeInterval = Recorder.tickInterval,
    whenTimerIsCancelled: (@Sendable () -> Void)? = nil
  ) {
    installID = launch.installID
    self.launch = launch
    self.sender = sender
    self.budgets = budgets
    self.tickInterval = tickInterval
    self.whenTimerIsCancelled = whenTimerIsCancelled
    self.now = now
    self.elapsedMs = elapsedMs
    queue = DispatchSerialQueue(label: "vigil")
    recording = Recording(
      queue: queue, dir: dir, limits: limits, launch: launch, now: now, elapsedMs: elapsedMs,
      say: say, budgets: budgets,
      settingsDue: kept?.due(version: launch.version, build: launch.build, now: now()) ?? true)
  }

  /// Opens the queue and, for a sampled launch, seals its first batch, `launchStart` true, whatever else the launch
  /// does (vigil counts a session by it), and ticks at once: an app that dies before the first timer tick still sends,
  /// and a queue that launches dying young left past its limit is trimmed, whatever vigil answers. A launch outside the
  /// sample counts no session.
  func start() {
    let at = now()
    queue.async {
      self.run {
        let timer = DispatchSource.makeTimerSource(queue: self.queue)
        timer.schedule(
          deadline: .now() + self.tickInterval, repeating: self.tickInterval)
        timer.setEventHandler { self.run { try self.tick($0) } }
        timer.setCancelHandler(handler: self.whenTimerIsCancelled)
        timer.resume()
        $0.timer = timer
        let before = try $0.items.open(launch: $0.launch)
        $0.opened = true
        if before.isBatchIDUnreadable {
          $0.say(
            "vigil read no batch id in current.batch: what the launch before left is sealed under a new one"
          )
        }
        try $0.sayTooLarge(before.tooLarge)
        if $0.launch.sampled {
          try $0.items.sealStart()
        }
        if before.unreadable > 0 {
          try $0.append(
            .warn, "vigil.queue status=unreadable dropped_lines=\(before.unreadable)", at: at)
        }
        try self.tick($0)
      }
    }
  }

  /// Stops recording for the launch and says `diskFailure` once: called in place of `start` when the disk failed
  /// before the recorder could.
  func stop(_ diskFailure: any Error) {
    queue.async { self.run { _ in throw diskFailure } }
  }

  /// Appends the line, in the operation begun last and not yet ended. With a `site` (the app's lines; the SDK's own
  /// have none, nil), a line at or above the launch's threshold is also a logged error: the launch's first at that
  /// site is written as a report of its own, held until the next tick, which sends it with the times the site came
  /// meanwhile, so a loop that logs one error a hundred times sends one report with its count. The site sends no more
  /// in the launch.
  func log(
    _ severity: Vigil.Severity, _ message: String, attributes: [String: String] = [:],
    site: API.SwiftSite?
  ) {
    let at = now()
    let attributes = VigilSDK.attributes(of: attributes)
    let message = bounded(message, to: maxMessageBytes)
    give(message.utf8.count + bytes(of: attributes)) {
      try $0.append(severity, message, at: at, attributes: attributes, inside: $0.running.last)
      guard let site, severity.wire.rank >= $0.launch.threshold.rank else { return }
      if let index = $0.held.firstIndex(where: { $0.problem == .site(site) }) {
        $0.held[index].count += 1
        return
      }
      guard $0.reportedSites.insert(site).inserted else { return }
      // the times the site comes until the tick are counted into it there
      let logged = API.LoggedError(
        at: at, severity: severity.wire, message: message, count: 1, site: .swift(site))
      if let file = try $0.items.hold(.loggedError(logged)) {
        $0.held.append(Held(problem: .site(site), file: file, count: 1))
      } else {
        try $0.append(
          .warn,
          "vigil.queue status=too_large "
            + "dropped_logged_error_message_bytes=\(message.utf8.count)", at: $0.now())
      }
    }
  }

  /// Gives `queue` the `work` of a call of the app's whose texts take `bytes`, and answers whether it did: past what may
  /// wait the call is dropped, which the next tick says.
  @discardableResult
  private func give(_ bytes: Int, _ work: @escaping @Sendable (isolated Recording) throws -> Void)
    -> Bool
  {
    let size = bytes + Self.callBytes
    let hasRoom = waiting.withLock {
      let hasRoom = $0.bytes + size <= Self.maxWaitingBytes
      if hasRoom { $0.bytes += size } else { $0.dropped += 1 }
      return hasRoom
    }
    if hasRoom {
      queue.async {
        self.run(work)
        self.waiting.withLock { $0.bytes -= size }
      }
    }
    return hasRoom
  }

  /// Begins the operation `name` (`Vigil.operation`): its ids now, its record on the recorder's queue, which keeps it
  /// in `operations.running` until it ends. One named "" is not recorded, said in a line, as vigil refuses it; nor one
  /// begun while `maxRunningOperations` run, as an app that never ends one would grow what is kept of them past any
  /// bound.
  func begin(_ name: String, attributes: [String: String]) -> Vigil.Operation {
    let start = now()
    let startElapsedMs = elapsedMs()
    let ids = SpanIDs.random()
    let begun = Begun(
      name: cutBytes(name, to: maxNameBytes), traceID: ids.traceID, spanID: ids.spanID,
      startMs: milliseconds(start), attributes: VigilSDK.attributes(of: attributes))
    let isGiven = give(begun.name.utf8.count + bytes(of: begun.attributes)) {
      if begun.name.isEmpty {
        try $0.append(.warn, "vigil.operation status=refused reason=empty_name", at: start)
      } else if $0.running.count >= Self.maxRunningOperations {
        try $0.append(
          .warn,
          "vigil.operation status=refused reason=too_many_running running=\($0.running.count)",
          at: start)
      } else {
        $0.running.append(begun)
        try $0.items.begin(begun)
      }
    }
    return Vigil.Operation(
      traceparent: ids.traceparent(sampled: launch.sampled),
      // a launch sampled by no settings has no budgets, and its rate is no rate vigil set
      tracestate: budgets.map { _ in tracestate(rate: launch.rate) }
    ) { outcome in
      // the end of one that waits or runs is dropped by no bound: it would stay running, and there are no more of them
      // than of those, as each ends once
      guard isGiven else { return }
      let record = begun.record(outcome, durationMs: self.elapsedMs() - startElapsedMs, count: 1)
      self.queue.async { self.run { try $0.ended(begun, record) } }
    }
  }

  /// Queues each MetricKit diagnostic payload, as Apple wrote it, as a batch of its own (a hang's call stack tree
  /// alone runs to megabytes, and `trim` drops whole batches), with its context outside the sample, and ticks: a crash
  /// is sent without waiting for the timer. None is dropped for what waits: they are few, and Apple hands each over once.
  func report(diagnostics: [Data]) {
    queue.async {
      self.run {
        for payload in diagnostics
        where
          !(try $0.items.seal(
            .metricKitDiagnostic(
              API.MetricKitDiagnostic(payloadJSON: String(decoding: payload, as: UTF8.self)))))
        {
          try $0.append(
            .warn, "vigil.queue status=too_large dropped_payload_bytes=\(payload.count)",
            at: $0.now())
        }
        try self.tick($0)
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

  /// Makes what is pending batches, holds the queue to its limit, whether a send is under way, a failure's backoff waits
  /// or neither, and sends what is queued. While a send is under way the tick leaves the sending to it: it sends what
  /// this tick sealed once it is answered.
  private func tick(_ recording: isolated Recording) throws {
    try recording.sealPending()
    try recording.trim(
      droppedCalls: waiting.withLock {
        defer { $0.dropped = 0 }
        return $0.dropped
      })
    guard recording.sending == nil else { return }
    guard let first = try recording.nextCall() else { return }
    recording.sending = Task {
      var next: Call? = first
      while let call = next {
        let answer = await call.answer(of: self.sender)
        next = recording.takeAnswerThenNextCall(answer, to: call)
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

/// A call of the API, which the recorder makes one at a time.
private enum Call: Sendable {
  case ask(API.GetSettings.Input)
  /// The batch `file` holds: its answer alone deletes the file.
  case send(API.SendRecords.Input, file: URL)

  func answer(of sender: any Sender) async -> Sent {
    switch self {
    case .ask(let call): await sender.ask(call)
    case .send(let batch, _): await sender.send(batch)
    }
  }
}

/// A problem written but held until the tick, by its site or its operation's name, with the times it came since.
private struct Held {
  enum Problem: Equatable {
    case site(API.SwiftSite)
    case operation(String)
  }

  let problem: Problem
  let file: URL
  var count: Int
}

/// What the recorder writes and seals, and how its sending goes: `queue`'s alone, so no caller of the app's waits for it.
private actor Recording {
  private static let maxBackoff: TimeInterval = 30 * 60
  private static let backoffSteps = 6

  private let queue: DispatchSerialQueue
  let dir: URL
  let items: LogQueue
  let launch: API.Launch
  let now: @Sendable () -> Date
  let elapsedMs: @Sendable () -> Int64
  let say: @Sendable (String) -> Void
  let budgets: [String: Int64]?
  /// Whether the launch asks vigil for its settings before it sends.
  var settingsDue: Bool
  /// Held, as a timer no one holds is cancelled.
  var timer: (any DispatchSourceTimer)?
  /// Whether the queue opened: from then on `operations.running` holds this launch's operations alone.
  var opened = false
  /// The send under way, nil while there is none. One the recorder stopped under stays, and ends with its answer.
  var sending: Task<Void, Never>?
  /// The batch of the call `nextCall` answered last, which no trim deletes: nil for a settings call, and from a call's
  /// answer to the next call.
  var beingSent: URL?
  var failures = 0
  /// When a failure's backoff ends, by `elapsedMs`: waited out by `now`, a device's date set back a day would hold every
  /// send up for that day. nil before the launch's first failure.
  var nextSendAtMs: Int64?
  var stopped = false
  /// The sites the launch reported a logged error of.
  var reportedSites: Set<API.SwiftSite> = []
  /// The names a launch outside the sample sent an operation's problem of.
  var reportedOperations: Set<String> = []
  /// The reasons vigil refused a batch for, said once a launch each: a launch whose every batch vigil refuses (one
  /// naming no release) would send its refusal's line, refused in turn, at every tick.
  var refusalsSaid: Set<String> = []
  /// The problems written but held, oldest first: the next tick makes them batches.
  var held: [Held] = []
  /// The operations begun and not yet ended, oldest first: a line takes the last one's trace and span.
  var running: [Begun] = []

  nonisolated var unownedExecutor: UnownedSerialExecutor {
    // unsafe: names queue without holding it, which the actor itself holds for as long as it is
    unsafe queue.asUnownedSerialExecutor()
  }

  init(
    queue: DispatchSerialQueue, dir: URL, limits: LogQueue.Limits, launch: API.Launch,
    now: @escaping @Sendable () -> Date, elapsedMs: @escaping @Sendable () -> Int64,
    say: @escaping @Sendable (String) -> Void, budgets: [String: Int64]?, settingsDue: Bool
  ) {
    self.queue = queue
    self.dir = dir
    items = LogQueue(dir: dir, limits: limits)
    self.launch = launch
    self.now = now
    self.elapsedMs = elapsedMs
    self.say = say
    self.budgets = budgets
    self.settingsDue = settingsDue
  }

  /// Does the work, and answers what it did, unless a failure stopped the launch's recording, which the work's own
  /// failure does: nil then.
  @discardableResult
  func run<Done>(_ work: (isolated Recording) throws -> Done) -> Done? {
    guard !stopped else { return nil }
    do {
      return try work(self)
    } catch {
      stopped = true
      say("vigil stopped recording: \(error)")
      // the operations this launch began will end unrecorded: left on disk, the next launch would send those the app
      // ended as not ended; a disk that refuses this too leaves them. Before the queue opened, the file is the launch
      // before's, which the next launch records
      if opened {
        try? items.forgetRunning()
      }
      // nothing runs after a stop: left, the timer would wake the queue every tick for the life of the process, and
      // its handler keep the recorder
      timer?.cancel()
      timer = nil
      return nil
    }
  }

  func append(
    _ severity: Vigil.Severity, _ message: String, at: Date, attributes: [API.Attribute] = [],
    inside: Begun? = nil
  ) throws {
    let tooLarge = try items.append(
      API.LogLine(
        at: at, severity: severity.wire, message: message, attributes: attributes,
        traceID: inside?.traceID, spanID: inside?.spanID))
    try sayTooLarge(tooLarge)
  }

  func sayTooLarge(_ records: Int) throws {
    if records > 0 {
      try append(.warn, "vigil.queue status=too_large dropped_lines=\(records)", at: now())
    }
  }

  /// Records `begun`'s end, `record`: a sampled launch's every operation goes with its lines; one outside the sample sends its
  /// problems alone, the first of each name a launch, held until the tick with the times its name was a problem
  /// meanwhile, as a logged error is.
  func ended(_ begun: Begun, _ record: API.Operation) throws {
    // one refused never ran
    guard let index = running.firstIndex(where: { $0.spanID == begun.spanID }) else { return }
    running.remove(at: index)
    if launch.sampled {
      // the record first: a kill between the two leaves it ended and still running, and vigil keeps the first of one
      // span it is sent, the ended one sealed before
      let tooLarge = try items.append(record)
      try items.ended(stillRunning: running)
      try sayTooLarge(tooLarge)
      return
    }
    try items.ended(stillRunning: running)
    guard isProblem(record, budgets: budgets) else { return }
    if let index = held.firstIndex(where: { $0.problem == .operation(record.name) }) {
      held[index].count += 1
      return
    }
    guard reportedOperations.insert(record.name).inserted else { return }
    if let file = try items.hold(.operation(record)) {
      held.append(Held(problem: .operation(record.name), file: file, count: 1))
    } else {
      try append(.warn, "vigil.queue status=too_large dropped_operations=1", at: now())
    }
  }

  /// Makes each held problem a batch, with the times its site or name came in the launch so far, and the pending lines
  /// and operations one.
  func sealPending() throws {
    for problem in held {
      try items.release(problem.file, count: problem.count)
    }
    held = []
    if items.pendingRecords > 0 {
      try sayTooLarge(try items.seal())
    }
  }

  /// Whether a failure's backoff waits: nothing is sent until it ends.
  var backsOff: Bool { nextSendAtMs.map { elapsedMs() < $0 } ?? false }

  /// Deletes the oldest batches past the queue's limit, but for the one being sent, and says what went, the
  /// `droppedCalls` of the app's, of which too much waited, among the lines.
  func trim(droppedCalls: Int) throws {
    let dropped = try items.trim(beingSent: beingSent) + LogQueue.Dropped(lines: droppedCalls)
    if !dropped.isEmpty {
      try append(
        .warn,
        "vigil.queue status=full dropped_lines=\(dropped.lines) dropped_payloads=\(dropped.payloads) "
          + "dropped_starts=\(dropped.starts)", at: now())
    }
  }

  /// The call to make now: for the settings where the launch is due to ask for them, then of the oldest batch queued, one
  /// sealed while a send was under way among them. nil while a failure's backoff waits, and once nothing is left, which
  /// ends the streak of failures.
  func nextCall() throws -> Call? {
    guard !backsOff else { return nil }
    if settingsDue {
      return .ask(
        API.GetSettings.Input(
          installID: launch.installID, version: launch.version, build: launch.build,
          environment: launch.environment, platform: launch.platform))
    }
    while let file = try items.takeOldest() {
      if let batch = try items.read(file) {
        beingSent = file
        return .send(batch, file: file)
      }
      // a file that holds no batch this SDK reads is deleted as vigil would refuse it, said each time: it is no batch
      // of this launch, so its line is never refused in turn
      try FileManager.default.removeItem(at: file)
      try append(
        .warn, "vigil.send status=refused reason=the file holds no batch this SDK reads", at: now())
    }
    failures = 0
    return nil
  }

  /// Takes vigil's `answer` to `call`, and answers the call to make after it: nil after a failure, once nothing is left to
  /// send, and where the recorder stopped.
  func takeAnswerThenNextCall(_ answer: Sent, to call: Call) -> Call? {
    let next = run { recording -> Call? in
      try recording.take(answer, to: call)
      // after a failure the next call is the next tick's, which lists the queue anew: read again here, the clock of a
      // device that slept may be past the wait, and the batch that failed is no longer among those listed
      let isFailed = if case .later = answer { true } else { false }
      let next = isFailed ? nil : try recording.nextCall()
      if next == nil {
        recording.sending = nil
      }
      return next
    }
    return next ?? nil
  }

  /// Takes vigil's `answer` to `call`. Its settings are kept for the next launch when the batch answered is of the
  /// running launch's release: kept under an older release (a batch a launch before left), they would have the next
  /// launch ask again. A batch vigil refuses is said once a launch for each reason.
  func take(_ answer: Sent, to call: Call) throws {
    beingSent = nil
    switch (call, answer) {
    case (.ask, .stored(let settings)):
      try keep(settings)
      settingsDue = false
    case (.ask, .refused(let reason)):
      // asked again at the next launch: this one's batches still go
      settingsDue = false
      try append(.warn, "vigil.settings status=refused reason=\(reason)", at: now())
    case (.send(let batch, let file), .stored(let settings)):
      try FileManager.default.removeItem(at: file)
      if batch.launch.version == launch.version && batch.launch.build == launch.build {
        try keep(settings)
      }
    case (.send(_, let file), .refused(let reason)):
      try FileManager.default.removeItem(at: file)
      if refusalsSaid.insert(reason).inserted {
        try append(.warn, "vigil.send status=refused reason=\(reason)", at: now())
      }
    case (_, .later(let reason)):
      try later(reason)
    }
  }

  /// vigil could not be reached: said once a streak, and sent again after a backoff.
  private func later(_ reason: String) throws {
    if failures == 0 {
      say("vigil could not send, will retry: \(reason)")
    }
    failures += 1
    let backoff = Recorder.tickInterval * Double(1 << min(failures - 1, Self.backoffSteps))
    nextSendAtMs = elapsedMs() + Int64(min(Self.maxBackoff, backoff) * 1000)
  }

  /// Keeps `settings` for the next launch, answered now to the running launch's release.
  private func keep(_ settings: API.Settings) throws {
    try KeptSettings.write(
      KeptSettings(
        settings: settings, answeredAtMs: milliseconds(now()), version: launch.version,
        build: launch.build), in: dir)
  }
}
