public import Domain
public import Foundation
import OneSQLite

/// A run of a named operation as its row holds it.
public struct RunInput: Equatable, Sendable {
  public var end: RunEndID
  /// How it ended, as `end` has it.
  public var outcome: RunOutcome
  public var at: Timestamp
  public var durationMicroseconds: Int64
  public var databaseMicroseconds: Int64
  public var outsideMicroseconds: Int64
  public var calls: Listed<CallsMade>
  public var detail: String?
  public var caller: String?
  public var subject: String?
  public var requestID: String?
  public var traceID: Data
  public var spanID: Data
  public var parentSpanID: Data?
  public var before: [LineBefore]
  /// Whether its sender was in production.
  public var counts: Bool

  public init(
    end: RunEndID, outcome: RunOutcome, at: Timestamp, durationMicroseconds: Int64,
    databaseMicroseconds: Int64,
    outsideMicroseconds: Int64, calls: Listed<CallsMade>, detail: String?, caller: String?,
    subject: String?, requestID: String?, traceID: Data, spanID: Data, parentSpanID: Data?,
    before: [LineBefore], counts: Bool
  ) {
    self.end = end
    self.outcome = outcome
    self.at = at
    self.durationMicroseconds = durationMicroseconds
    self.databaseMicroseconds = databaseMicroseconds
    self.outsideMicroseconds = outsideMicroseconds
    self.calls = calls
    self.detail = detail
    self.caller = caller
    self.subject = subject
    self.requestID = requestID
    self.traceID = traceID
    self.spanID = spanID
    self.parentSpanID = parentSpanID
    self.before = before
    self.counts = counts
  }
}

extension WriteTx {
  /// Stores a run, and answers the bytes of its texts (`bytesPerSenderDay`).
  public func insertRun(
    _ run: RunInput, of service: ServiceID, release: ReleaseID, instance: String
  ) throws -> Int {
    let calls = run.calls.count > 0 ? try storedJSON(run.calls) : nil
    let before = run.before.isEmpty ? nil : try storedJSON(run.before)
    let bucket = run.outcome == .ok ? durationBucket(of: run.durationMicroseconds) : nil
    try db.execute(
      """
      INSERT INTO runs (end_id, service_id, release_id, instance, at, duration_us, ok_duration_bucket, database_us, outside_us, calls, detail,
      caller, subject, request_id, trace_id, span_id, parent_span_id, before, counts)
      VALUES (\(run.end.rawValue), \(service.rawValue), \(release.rawValue), \(instance), \(run.at.rawValue),
      \(run.durationMicroseconds), \(bucket), \(run.databaseMicroseconds), \(run.outsideMicroseconds), \(calls),
      \(run.detail), \(run.caller), \(run.subject), \(run.requestID), \(run.traceID), \(run.spanID),
      \(run.parentSpanID), \(before), \(run.counts))
      """)
    return [calls, run.detail, run.caller, run.subject, run.requestID, before].reduce(0) {
      $0 + ($1?.utf8.count ?? 0)
    }
  }

  /// Adds runs of the end to their hour's, which is made where there is none, whatever the day made.
  public func addRuns(_ durations: RunDurations, of end: RunEndID, release: ReleaseID, hour: Int64)
    throws
  {
    try set(
      durations, addedTo: try heldRuns(of: end, release: release, hour: hour), of: end,
      release: release, hour: hour)
  }

  /// The same, where the hour is there or the day of its sender has a place for one more: answers whether it did.
  public func countRuns(
    _ durations: RunDurations, of end: RunEndID, release: ReleaseID, hour: Int64,
    on day: ArrivalDay
  ) throws -> Bool {
    let held = try heldRuns(of: end, release: release, hour: hour)
    guard try held != nil || takesAPlace(on: day, most: maxNewRunCountsPerDay) else { return false }
    try set(durations, addedTo: held, of: end, release: release, hour: hour)
    return true
  }

  private func heldRuns(of end: RunEndID, release: ReleaseID, hour: Int64) throws -> RunDurations? {
    try db.row(
      """
      SELECT durations FROM run_hours WHERE end_id = \(end.rawValue) AND release_id = \(release.rawValue)
      AND hour = \(hour)
      """)?.json("durations")
  }

  private func set(
    _ durations: RunDurations, addedTo held: RunDurations?, of end: RunEndID, release: ReleaseID,
    hour: Int64
  ) throws {
    var sum = held ?? RunDurations()
    sum += durations
    try db.execute(
      """
      INSERT INTO run_hours (end_id, release_id, hour, runs, durations)
      VALUES (\(end.rawValue), \(release.rawValue), \(hour), \(sum.runs), \(try storedJSON(sum)))
      ON CONFLICT DO UPDATE SET runs = excluded.runs, durations = excluded.durations
      """)
  }

  /// Takes one of the places that a day has for new rows of counts by the hour, and answers whether one of the first `most` was
  /// left.
  private func takesAPlace(on day: ArrivalDay, most: Int) throws -> Bool {
    try db.execute(
      """
      INSERT INTO sender_days (project_id, day, sender, rows, bytes, new_counts)
      SELECT project_id, \(day.at.day), \(day.sender.rawValue), 0, 0, 1 FROM services WHERE id = \(day.service.rawValue)
      ON CONFLICT DO UPDATE SET new_counts = new_counts + 1 WHERE new_counts < \(most)
      """) == 1
  }

  /// Says when the name last had an `ok`.
  public func sawOK(of name: RunNameID, at time: Timestamp) throws {
    try db.execute(
      """
      UPDATE run_names SET last_ok_at = \(time.rawValue) WHERE id = \(name.rawValue)
      AND (last_ok_at IS NULL OR last_ok_at < \(time.rawValue))
      """)
  }

  /// Keeps what the code of a process that started at `start` says of a flow. A process that started earlier replaces nothing:
  /// two releases that run side by side would else turn the rule back and forth.
  /// `now` is from when on a silence counts that the rule is the first to bound.
  public func setRule(
    _ rule: FlowRule, of flow: RunNameID, saidByAProcessFrom start: Timestamp, at now: Timestamp
  ) throws {
    try db.execute(
      """
      UPDATE run_names SET rule = \(try storedJSON(rule)), rule_from = \(start.rawValue),
      silent_from = \(sql: rule.longestSilenceSeconds == nil ? "NULL" : "COALESCE(silent_from, \(now.rawValue))")
      WHERE id = \(flow.rawValue) AND (rule_from IS NULL OR rule_from <= \(start.rawValue))
      """)
  }

  /// Counts a launch in its hour, or one that crashed. The hour is made whatever the day made, as a release has one alone: it
  /// takes a place where one is left.
  public func countLaunch(
    of release: ReleaseID, at time: Timestamp, isCrashed: Bool, on day: ArrivalDay
  )
    throws
  {
    let (launches, crashed) = isCrashed ? (0, 1) : (1, 0)
    let held = try db.execute(
      """
      UPDATE launch_hours SET launches = launches + \(launches), crashed = crashed + \(crashed)
      WHERE release_id = \(release.rawValue) AND hour = \(time.hour)
      """)
    guard held == 0 else { return }
    _ = try takesAPlace(on: day, most: maxNewCountsPerDay)
    try db.execute(
      """
      INSERT INTO launch_hours (release_id, hour, launches, crashed)
      VALUES (\(release.rawValue), \(time.hour), \(launches), \(crashed))
      """)
  }

  /// Counts `count` errors of a group in the hour of `time`, in which they happened, and answers whether it did: not where the
  /// hour is a new one of the group and the release and the day has made `maxNewCountsPerDay`. An hour of all groups together
  /// would say of none that it rose, and another hour or release than theirs would say it of the wrong one.
  public func countEvents(
    _ count: Int, in group: GroupID, release: ReleaseID, at time: Timestamp, on day: ArrivalDay
  ) throws -> Bool {
    let held = try db.execute(
      """
      UPDATE group_hours SET events = MIN(events + \(count), \(maxStoredCount)) WHERE group_id = \(group.rawValue)
      AND release_id = \(release.rawValue) AND hour = \(time.hour)
      """)
    if held == 0 {
      guard try takesAPlace(on: day, most: maxNewCountsPerDay) else { return false }
      try db.execute(
        """
        INSERT INTO group_hours (group_id, release_id, hour, events)
        VALUES (\(group.rawValue), \(release.rawValue), \(time.hour), \(count))
        """)
    }
    try db.execute(
      """
      UPDATE groups SET has_hours = 1, seen_day = MAX(seen_day, \(day.at.day)) WHERE id = \(group.rawValue)
      AND (NOT has_hours OR seen_day < \(day.at.day))
      """)
    return true
  }

  /// A sign of life of a server's process at `now`, with what its batch said of it. That it stopped stands, whatever comes
  /// after it, and so does when it started, as its first batch said: each batch gives that time by how long it was on its way, so that it would
  /// differ a little with each one, and with it what a look judged by it. One of production's ends the silence of its service: as it started, or now where it had lived before.
  /// Answers when it started, as the row holds it: what else the batch says is judged by that time, not by the one that it gives.
  @discardableResult
  public func sawInstance(
    _ instance: String, host: String, of service: ServiceID, release: ReleaseID,
    startedAt: Timestamp, stoppedAt: Timestamp?, counts: Bool, at now: Timestamp
  ) throws -> Timestamp {
    let held = try db.row(
      """
      INSERT INTO instances (service_id, instance, host, release_id, started_at, last_at, stopped_at, counts, life_node)
      VALUES (\(service.rawValue), \(instance), \(host), \(release.rawValue),
      \(startedAt.rawValue), \(now.rawValue), \(stoppedAt?.rawValue), \(counts), \(startedAt.rawValue))
      ON CONFLICT DO UPDATE SET release_id = excluded.release_id,
      last_at = MAX(last_at, excluded.last_at), stopped_at = COALESCE(excluded.stopped_at, stopped_at), is_judged = 0,
      counts = excluded.counts RETURNING started_at, \(sql: livedUntil) AS ended_at, life_node
      """)
    guard let held else {
      fatalError("an upsert that takes every row returned none of `instances`")
    }
    let start: Timestamp = try held.raw("started_at")
    // a life whose end moved seldom stands under another node
    let node = lifeNode(from: start, to: try held.raw("ended_at"))
    if try node != held["life_node"] {
      try db.execute(
        """
        UPDATE instances SET life_node = \(node) WHERE service_id = \(service.rawValue) AND instance = \(instance)
        """)
    }
    guard counts else { return start }
    try db.execute(
      """
      UPDATE silences INDEXED BY silences_going_on
      SET to_at = CASE WHEN \(start.rawValue) > from_at THEN MIN(\(start.rawValue), \(now.rawValue)) ELSE \(now.rawValue) END
      WHERE service_id = \(service.rawValue) AND to_at IS NULL
      """)
    return start
  }
}

/// The day of a project's apps, or of its servers, on which something arrived `at` a time: it has the places for the new rows of
/// what is counted by the hour, whatever hour that is.
public struct ArrivalDay: Equatable, Sendable {
  public var service: ServiceID
  public var sender: IngestKeyKind
  public var at: Timestamp

  public init(service: ServiceID, sender: IngestKeyKind, at: Timestamp) {
    self.service = service
    self.sender = sender
    self.at = at
  }
}

/// What a report of a batch is read from by the worker, or was by ingest.
public enum ReportContent: Equatable, Sendable {
  /// A file, of an exit or a diagnostic that waits for the worker.
  case waitingFile(blobKey: String)
  /// An app's logged error, which waits for the worker, as JSON.
  case waitingError(String)
  /// A server's logged error, which ingest read.
  case read(Resolved)
  /// A file of a phone's kept lines, in which nothing is to be read.
  case lines(blobKey: String)
}

public struct ReportInput: Equatable, Sendable {
  public var kind: ReportKind
  public var dedupeKey: String
  public var at: Timestamp
  public var content: ReportContent
  public var traceID: String?
  public var spanID: String?
  public var requestID: String?
  public var attributes: [Attribute]
  public var before: [LineBefore]
  /// Of an app's.
  public var launch: BatchLaunchID?
  /// Of an error that ingest counted.
  public var group: GroupID?
  public var counts: Bool

  public init(
    kind: ReportKind, dedupeKey: String, at: Timestamp, content: ReportContent,
    traceID: String?, spanID: String?, requestID: String?, attributes: [Attribute],
    before: [LineBefore], launch: BatchLaunchID?, group: GroupID?, counts: Bool
  ) {
    self.kind = kind
    self.dedupeKey = dedupeKey
    self.at = at
    self.content = content
    self.traceID = traceID
    self.spanID = spanID
    self.requestID = requestID
    self.attributes = attributes
    self.before = before
    self.launch = launch
    self.group = group
    self.counts = counts
  }
}

extension WriteTx {
  /// Stores a report of a batch, and answers the bytes of its row's texts, without its file's and what the worker reads later; nil where the service has
  /// one of the key.
  public func insertReport(
    _ report: ReportInput, service: ServiceID, release: ReleaseID, instance: String,
    at now: Timestamp
  ) throws -> Int? {
    let (blobKey, logged, symbolication): (String?, String?, Symbolication) =
      switch report.content {
      case .waitingFile(let key): (key, nil, .waiting)
      case .waitingError(let error): (nil, error, .waiting)
      case .read(let read): (nil, nil, .done(read))
      case .lines(let key): (key, nil, .nothingToRead)
      }
    let read = try storedJSON(symbolication)
    let attributes = report.attributes.isEmpty ? nil : try storedJSON(report.attributes)
    let before = report.before.isEmpty ? nil : try storedJSON(report.before)
    let inserted = try db.execute(
      """
      INSERT INTO reports (service_id, release_id, instance, received_at, kind, dedupe_key, at, logged, trace_id, span_id,
      request_id, attributes, before, blob_key, symbolication, counts, launch_id, group_id)
      VALUES (\(service.rawValue), \(release.rawValue), \(instance), \(now.rawValue), \(report.kind.rawValue),
      \(report.dedupeKey), \(report.at.rawValue), \(logged), \(report.traceID), \(report.spanID),
      \(report.requestID), \(attributes), \(before), \(blobKey), \(read), \(report.counts),
      \(report.launch?.rawValue), \(report.group?.rawValue))
      ON CONFLICT (service_id, dedupe_key) DO NOTHING
      """)
    guard inserted == 1 else { return nil }
    var ofItsReading: String?
    if case .read = report.content { ofItsReading = read }
    return [logged, ofItsReading, attributes, before, report.requestID].reduce(0) {
      $0 + ($1?.utf8.count ?? 0)
    }
  }
}

extension ReadTx {
  /// Whether the install may send its kept lines now: none of its came in the last `keptLinesEvery`, and the project's apps sent
  /// fewer than `maxKeptLinesPerDay` today.
  public func hasRoomForKeptLines(
    of instance: String, service: ServiceID, project: ProjectID, at now: Timestamp
  ) throws -> Bool {
    let isTooSoon = try db.row(
      """
      SELECT 1 FROM reports INDEXED BY reports_of_kept_lines WHERE service_id = \(service.rawValue)
      AND received_at > \(now.adding(-keptLinesEvery).rawValue) AND \(sql: isOfKeptLines) AND instance = \(instance)
      """)
    guard isTooSoon == nil else { return false }
    let today: Int =
      try db.value(
        """
        SELECT COUNT(*) FROM reports INDEXED BY reports_of_kept_lines
        WHERE service_id IN (\(sql: servicesOf(project))) AND received_at >= \(now.day * 86_400_000_000)
        AND \(sql: isOfKeptLines)
        """) ?? 0
    return today < maxKeptLinesPerDay
  }

  /// What the project's apps, or its servers, stored on the day: nothing where no batch of theirs came yet.
  public func senderDay(_ day: Int64, of project: ProjectID, sender: IngestKeyKind) throws
    -> SenderDay
  {
    try db.row(
      """
      SELECT rows, bytes, problems_alone_since, counts_alone_since FROM sender_days
      WHERE project_id = \(project.rawValue) AND day = \(day) AND sender = \(sender.rawValue)
      """
    ).map {
      SenderDay(
        day: day, rows: try $0["rows"], bytes: try $0["bytes"],
        problemsAloneSince: try $0.rawIfAny("problems_alone_since"),
        countsAloneSince: try $0.rawIfAny("counts_alone_since"))
    } ?? SenderDay(day: day)
  }
}

/// A row of `reports` that holds a phone's kept lines, as the partial index over them says it.
let isOfKeptLines: SQL = "kind = 'lines'"

extension WriteTx {
  /// Counts what a batch stored at `now` on the day of the project's apps or servers, whose row before it is `day`: answers
  /// what the day stores from then on for each bound that the batch reached.
  public func addToDay(
    rows: Int, bytes: Int, of project: ProjectID, sender: IngestKeyKind, _ day: SenderDay,
    at now: Timestamp
  ) throws -> [DayRoom] {
    guard rows > 0 else { return [] }
    var day = day
    let reached = day.add(rows: rows, bytes: bytes, at: now)
    try db.execute(
      """
      INSERT INTO sender_days (project_id, day, sender, rows, bytes, problems_alone_since, counts_alone_since)
      VALUES (\(project.rawValue), \(day.day), \(sender.rawValue), \(day.rows), \(day.bytes),
      \(day.problemsAloneSince?.rawValue), \(day.countsAloneSince?.rawValue)) ON CONFLICT DO UPDATE SET
      rows = excluded.rows, bytes = excluded.bytes, problems_alone_since = excluded.problems_alone_since,
      counts_alone_since = excluded.counts_alone_since
      """)
    return reached
  }

  /// Adds the bytes of what the worker read of an app's report to the day on which it arrived, and takes off those of a file
  /// that is not kept. The next batch finds a bound that this passes.
  public func addToAppsDay(read: Int, bodyDropped: Int, of report: WaitingReport) throws {
    try db.execute(
      """
      UPDATE sender_days SET bytes = bytes + \(read - bodyDropped) WHERE project_id = \(report.projectID.rawValue)
      AND day = \(report.receivedAt.day) AND sender = \(IngestKeyKind.app.rawValue)
      """)
  }

  /// Whether the day of `now` has made the new rows of counts that its runs may, and no batch found it so before: said once.
  public func findsTheCountsFull(of project: ProjectID, sender: IngestKeyKind, at now: Timestamp)
    throws -> Bool
  {
    try db.execute(
      """
      UPDATE sender_days SET counts_full_since = \(now.rawValue) WHERE project_id = \(project.rawValue)
      AND day = \(now.day) AND sender = \(sender.rawValue) AND counts_full_since IS NULL
      AND new_counts >= \(maxNewRunCountsPerDay)
      """) == 1
  }
}
