public import Domain
public import Foundation
import OneSQLite

/// A run of a named operation as its row holds it.
public struct RunInput: Equatable, Sendable {
  public var end: RunEndID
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
    end: RunEndID, at: Timestamp, durationMicroseconds: Int64, databaseMicroseconds: Int64,
    outsideMicroseconds: Int64, calls: Listed<CallsMade>, detail: String?, caller: String?,
    subject: String?, requestID: String?, traceID: Data, spanID: Data, parentSpanID: Data?,
    before: [LineBefore], counts: Bool
  ) {
    self.end = end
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

/// A row of a table of names, and whether it is `otherRuns`' in place of the one asked for, which was past its bound.
public struct Named<ID: Equatable & Sendable>: Equatable, Sendable {
  public var id: ID
  public var isOther: Bool
}

extension WriteTx {
  /// The service's name of its operations, made while it has fewer than `maxRunNames` others, else `otherRuns`.
  public func runName(_ name: String, kind: RunKind, of service: ServiceID) throws
    -> Named<RunNameID>
  {
    let held = try db.row(
      "SELECT id, kind FROM run_names WHERE service_id = \(service.rawValue) AND name = \(name)")
    if let held {
      let id: RunNameID = try held.raw("id")
      let was: RunKind = try held.raw("kind")
      if kind == .flow, was != .flow {
        try db.execute(
          "UPDATE run_names SET kind = \(kind.rawValue) WHERE id = \(id.rawValue)")
      }
      return Named(id: id, isOther: false)
    }
    let others: Int =
      try db.value(
        """
        SELECT COUNT(*) FROM run_names WHERE service_id = \(service.rawValue) AND name <> \(otherRuns)
        """) ?? 0
    guard name == otherRuns || others < maxRunNames else {
      return Named(id: try runName(otherRuns, kind: kind, of: service).id, isOther: true)
    }
    return Named(
      id: RunNameID(
        rawValue: try db.insert(
          """
          INSERT INTO run_names (service_id, name, kind)
          VALUES (\(service.rawValue), \(name), \(kind.rawValue))
          """)), isOther: false)
  }

  /// The name's end, made where it has none so. A part or a word that is one more than the name may have is `otherRuns`.
  public func runEnd(
    of name: RunNameID, part: String, outcome: RunOutcome, word: String
  ) throws -> (id: RunEndID, isOtherPart: Bool, isOtherWord: Bool) {
    if let held = try heldEnd(of: name, part: part, outcome: outcome, word: word) {
      return (held, false, false)
    }
    let takesPart = try hasRoom(for: part, in: "part", of: name, most: maxPartsPerName)
    let takesWord = try hasRoom(for: word, in: "word", of: name, most: maxWordsPerName)
    let (part, word) = (takesPart ? part : otherRuns, takesWord ? word : otherRuns)
    let end =
      try heldEnd(of: name, part: part, outcome: outcome, word: word)
      ?? RunEndID(
        rawValue: try db.insert(
          """
          INSERT INTO run_ends (name_id, part, outcome, word)
          VALUES (\(name.rawValue), \(part), \(outcome.rawValue), \(word))
          """))
    return (end, !takesPart, !takesWord)
  }

  private func heldEnd(of name: RunNameID, part: String, outcome: RunOutcome, word: String) throws
    -> RunEndID?
  {
    try db.row(
      """
      SELECT id FROM run_ends WHERE name_id = \(name.rawValue) AND part = \(part)
      AND outcome = \(outcome.rawValue) AND word = \(word)
      """)?.raw("id")
  }

  /// Whether the name has the part or the word, or may have one more: one with none, and `otherRuns`, take no place.
  private func hasRoom(for text: String, in column: SQL, of name: RunNameID, most: Int) throws
    -> Bool
  {
    guard text != "", text != otherRuns else { return true }
    return try db.value(
      """
      SELECT MAX(\(sql: column) = \(text)) OR COUNT(DISTINCT \(sql: column)) < \(most) FROM run_ends
      WHERE name_id = \(name.rawValue) AND \(sql: column) NOT IN ('', \(otherRuns))
      """) ?? true
  }

  /// Stores a run, and answers the bytes of its texts (`bytesPerSenderDay`).
  public func insertRun(_ run: RunInput, release: ReleaseID, instance: String) throws -> Int {
    let calls = run.calls.count > 0 ? try storedJSON(run.calls) : nil
    let before = run.before.isEmpty ? nil : try storedJSON(run.before)
    try db.execute(
      """
      INSERT INTO runs (end_id, release_id, instance, at, duration_us, database_us, outside_us, calls, detail, caller,
      subject, request_id, trace_id, span_id, parent_span_id, before, counts)
      VALUES (\(run.end.rawValue), \(release.rawValue), \(instance), \(run.at.rawValue),
      \(run.durationMicroseconds), \(run.databaseMicroseconds), \(run.outsideMicroseconds), \(calls),
      \(run.detail), \(run.caller), \(run.subject), \(run.requestID), \(run.traceID), \(run.spanID),
      \(run.parentSpanID), \(before), \(run.counts))
      """)
    return [calls, run.detail, run.caller, run.subject, run.requestID, before].reduce(0) {
      $0 + ($1?.utf8.count ?? 0)
    }
  }

  /// Adds runs of the end to their hour's.
  public func addRuns(_ durations: RunDurations, of end: RunEndID, release: ReleaseID, hour: Int64)
    throws
  {
    try keepForItsHours(release)
    var sum: RunDurations =
      try db.row(
        """
        SELECT durations FROM run_hours WHERE end_id = \(end.rawValue) AND release_id = \(release.rawValue)
        AND hour = \(hour)
        """)?.json("durations") ?? RunDurations()
    sum += durations
    try db.execute(
      """
      INSERT INTO run_hours (end_id, release_id, hour, runs, durations)
      VALUES (\(end.rawValue), \(release.rawValue), \(hour), \(sum.runs), \(try storedJSON(sum)))
      ON CONFLICT DO UPDATE SET runs = excluded.runs, durations = excluded.durations
      """)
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
  public func setRule(_ rule: FlowRule, of flow: RunNameID, saidByAProcessFrom start: Timestamp)
    throws
  {
    try db.execute(
      """
      UPDATE run_names SET rule = \(try storedJSON(rule)), rule_from = \(start.rawValue)
      WHERE id = \(flow.rawValue) AND (rule_from IS NULL OR rule_from <= \(start.rawValue))
      """)
  }

  /// Counts a launch in its hour, or one that crashed.
  public func countLaunch(of release: ReleaseID, at time: Timestamp, isCrashed: Bool) throws {
    try keepForItsHours(release)
    try db.execute(
      """
      INSERT INTO launch_hours (release_id, hour, launches, crashed)
      VALUES (\(release.rawValue), \(time.hour), \(isCrashed ? 0 : 1), \(isCrashed ? 1 : 0))
      ON CONFLICT DO UPDATE SET launches = launches + excluded.launches, crashed = crashed + excluded.crashed
      """)
  }

  /// Counts `count` errors of a group in the hour in which they happened, which came at `now`.
  public func countEvents(
    _ count: Int, in group: GroupID, release: ReleaseID, at time: Timestamp, now: Timestamp
  ) throws {
    try keepForItsHours(release)
    try db.execute(
      """
      UPDATE groups SET has_hours = 1, seen_day = MAX(seen_day, \(now.day)) WHERE id = \(group.rawValue)
      AND (NOT has_hours OR seen_day < \(now.day))
      """)
    try db.execute(
      """
      INSERT INTO group_hours (group_id, release_id, hour, events)
      VALUES (\(group.rawValue), \(release.rawValue), \(time.hour), \(count))
      ON CONFLICT DO UPDATE SET \(sql: added(to: "events"))
      """)
  }

  /// Marks a release that counts by the hour name, which keeps it as long as those.
  private func keepForItsHours(_ release: ReleaseID) throws {
    try db.execute(
      "UPDATE releases SET has_hours = 1 WHERE id = \(release.rawValue) AND NOT has_hours")
  }

  /// A sign of life of a server's process at `now`, with what its batch said of it. That it stopped stands, whatever comes
  /// after it.
  public func sawInstance(
    _ instance: String, host: String, of service: ServiceID, release: ReleaseID,
    startedAt: Timestamp, stoppedAt: Timestamp?, counts: Bool, at now: Timestamp
  ) throws {
    try db.execute(
      """
      INSERT INTO instances (service_id, instance, host, first_seen, release_id, started_at, last_at, stopped_at, counts)
      VALUES (\(service.rawValue), \(instance), \(host), \(now.rawValue), \(release.rawValue),
      \(startedAt.rawValue), \(now.rawValue), \(stoppedAt?.rawValue), \(counts))
      ON CONFLICT DO UPDATE SET release_id = excluded.release_id, started_at = excluded.started_at,
      last_at = MAX(COALESCE(last_at, 0), excluded.last_at), stopped_at = COALESCE(excluded.stopped_at, stopped_at),
      counts = excluded.counts
      """)
  }
}

/// What a report of a timed batch is read from by the worker, or was by ingest.
public enum TimedReportContent: Equatable, Sendable {
  /// A file, of an exit or a diagnostic that waits for the worker.
  case waitingFile(blobKey: String)
  /// An app's logged error, which waits for the worker, as JSON.
  case waitingError(String)
  /// A server's logged error, which ingest read.
  case read(Resolved)
  /// A file of a phone's kept lines, in which nothing is to be read.
  case lines(blobKey: String)
}

public struct TimedReportInput: Equatable, Sendable {
  public var kind: ReportKind
  public var dedupeKey: String
  public var at: Timestamp
  public var content: TimedReportContent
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
    kind: ReportKind, dedupeKey: String, at: Timestamp, content: TimedReportContent,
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
  /// Stores a report of a timed batch, and answers the bytes of its row's texts, without its file's; nil where the service has
  /// one of the key.
  public func insertTimedReport(
    _ report: TimedReportInput, service: ServiceID, release: ReleaseID, instance: String,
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
    return [logged, read, attributes, before, report.requestID].reduce(0) {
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

  /// The group of the fingerprint, as `group(service:fingerprint:title:outcome:release:at:)`, but that one that is added takes
  /// its place among those which the project's apps, or its servers, make in a day.
  public func group(
    service: ServiceID, fingerprint: String, title: String, outcome: Outcome, release: ReleaseID,
    sender: IngestKeyKind, at now: Timestamp
  ) throws -> GroupID? {
    try group(
      service: service, fingerprint: fingerprint, title: title, outcome: outcome, release: release,
      at: now
    ) {
      try db.execute(
        """
        INSERT INTO sender_days (project_id, day, sender, rows, bytes, new_groups)
        SELECT project_id, \(now.day), \(sender.rawValue), 0, 0, 1 FROM services WHERE id = \(service.rawValue)
        ON CONFLICT DO UPDATE SET new_groups = new_groups + 1 WHERE new_groups < \(maxNewGroupsPerDay)
        """) == 1
    }
  }
}
