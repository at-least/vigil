public import Domain
import Foundation
import OneSQLite
import VigilWire

/// The JSON that a column holds, of a type of Domain's: a text that a caller sent is a value in it, and never a key.
func storedJSON<T: Encodable>(_ value: T) throws -> String {
  String(decoding: try OneRPCWire.json(of: value, nameOfTheWhole: "the \(T.self)"), as: UTF8.self)
}

extension WriteTx {
  /// Stores the id of a batch of `service`, whose newest it then is, or answers false when the project's batch is stored
  /// already. The id of a timed one is kept for `timedBatchDays`, and any other for `keptDays`.
  public func insertBatch(
    project: ProjectID, service: ServiceID, batchID: String, isTimed: Bool = false,
    at now: Timestamp
  ) throws -> Bool {
    let inserted = try db.execute(
      """
      INSERT INTO batches (project_id, batch_id, received_at, is_timed)
      VALUES (\(project.rawValue), \(batchID), \(now.rawValue), \(isTimed))
      ON CONFLICT DO NOTHING
      """)
    guard inserted > 0 else { return false }
    try db.execute(
      "UPDATE services SET last_batch_at = \(now.rawValue) WHERE id = \(service.rawValue)")
    return true
  }

  /// The project's service of the name, with its settings, adding it with the initial ones: a service is made by the
  /// first batch, settings call or registration that names it, its kind told by its name (`ServiceKind(named:)`).
  public func ensureService(project: ProjectID, name: String) throws -> StoredService {
    try db.execute(
      """
      INSERT INTO services (project_id, name, kind, settings)
      VALUES (\(project.rawValue), \(name), \(ServiceKind(named: name).rawValue),
      \(try storedJSON(ServiceSettings.initial)))
      ON CONFLICT DO NOTHING
      """)
    guard let held = try read.service(project: project, name: name) else {
      fatalError(
        "the project \(project.rawValue) has no service \(name), which this transaction inserted or "
          + "found held")
    }
    return held
  }

  /// The release's id, made where the service has none of the name, and said to be named on the day of `now`: written once
  /// a day, as every batch and settings call names its own.
  public func ensureRelease(
    service: ServiceID, version: String, build: String, at now: Timestamp
  ) throws -> ReleaseID {
    let held = try db.row(
      """
      SELECT id, seen_day FROM releases
      WHERE service_id = \(service.rawValue) AND version = \(version) AND build = \(build)
      """)
    guard let held else {
      return ReleaseID(
        rawValue: try db.insert(
          """
          INSERT INTO releases (service_id, version, build, made_day, seen_day)
          VALUES (\(service.rawValue), \(version), \(build), \(now.day), \(now.day))
          """))
    }
    let id: ReleaseID = try held.raw("id")
    let seen: Int64 = try held["seen_day"]
    if seen < now.day {
      try db.execute("UPDATE releases SET seen_day = \(now.day) WHERE id = \(id.rawValue)")
    }
    return id
  }

  /// Records the binaries a launch of the release listed as the app's own, once: every launch of a build lists the
  /// same.
  public func setAppBinaries(_ binaries: [String], of release: ReleaseID) throws {
    try db.execute(
      """
      UPDATE releases SET app_binaries = \(try storedJSON(binaries)) WHERE id = \(release.rawValue)
      AND app_binaries IS NULL
      """)
  }

  /// Keeps the host a server's process named, once.
  public func addInstance(
    _ instance: String, host: String, of service: ServiceID, at now: Timestamp
  ) throws {
    try db.execute(
      """
      INSERT INTO instances (service_id, instance, host, first_seen)
      VALUES (\(service.rawValue), \(instance), \(host), \(now.rawValue)) ON CONFLICT DO NOTHING
      """)
  }

  /// Adds a production install of the release at `now`, by its digest (`installDigest`), while it has fewer than
  /// `liveInstalls`, the rule's whole need, the last of which makes it live: answers whether that was this one.
  public func addInstall(_ digest: Int64, to release: ReleaseID, at now: Timestamp) throws -> Bool {
    let added = try db.execute(
      """
      INSERT INTO release_installs (release_id, install) SELECT \(release.rawValue), \(digest)
      WHERE (SELECT COUNT(*) FROM release_installs WHERE release_id = \(release.rawValue)) < \(liveInstalls)
      ON CONFLICT DO NOTHING
      """)
    guard added > 0 else { return false }
    return try db.execute(
      """
      UPDATE releases SET live_at = \(now.rawValue) WHERE id = \(release.rawValue)
      AND (SELECT COUNT(*) FROM release_installs WHERE release_id = releases.id) = \(liveInstalls)
      """) > 0
  }

  /// Makes the release a deploy at `now`, after the one of its service made last, whatever a clock set back since says
  /// of their times. A server's, still watching, is looked at
  /// now: the next deploy ends its window.
  public func insertDeploy(
    of release: ReleaseID, at now: Timestamp, range: CommitRange, verification: Verification
  ) throws -> DeployID {
    let previous = try db.row(
      """
      SELECT deploys.id, services.kind FROM deploys JOIN releases ON releases.id = deploys.release_id
      JOIN services ON services.id = releases.service_id
      WHERE services.id = (SELECT service_id FROM releases WHERE id = \(release.rawValue))
      ORDER BY deploys.id DESC LIMIT 1
      """
    ).map { (id: try $0.raw("id") as DeployID, kind: try $0.raw("kind") as ServiceKind) }
    let id = try db.insert(
      """
      INSERT INTO deploys (release_id, at, previous_id, range, verification)
      VALUES (\(release.rawValue), \(now.rawValue), \(previous?.id.rawValue), \(try storedJSON(range)),
      \(try storedJSON(verification)))
      """)
    if let previous, previous.kind == .server {
      try setNextLook(now, of: previous.id)
    }
    return DeployID(rawValue: id)
  }

  /// Counts a unit of the release's exposure, an app's session or a server's root operation, in the minute `now` falls in:
  /// one sampled, and what it stands for.
  public func countUnit(
    service: ServiceID, release: ReleaseID, at now: Timestamp, weight: Estimated
  ) throws {
    try db.execute(
      """
      INSERT INTO exposure_minutes (service_id, release_id, minute, units_sampled, units_estimated,
      crashed_sampled, crashed_estimated)
      VALUES (\(service.rawValue), \(release.rawValue), \(now.minute), 1, \(weight.weight), 0, 0) ON CONFLICT
      DO UPDATE SET units_sampled = units_sampled + 1,
      units_estimated = units_estimated + excluded.units_estimated
      """)
  }

  /// Stores a line as a row at its own time by the instance's clock, with its weight: 0 for one sent as a
  /// problem's context, which counts nothing. `contextOf` names an app's problem; a server's trace finds its own. Answers the
  /// row's bytes (`bytesPerProjectDay`).
  public func insertLine(
    _ line: Line, weight: Estimated, contextOf: StoredContext?, service: ServiceID,
    release: ReleaseID, instance: String, counts: Bool, receivedAt: Timestamp
  ) throws -> Int {
    let (report, operation): (ReportID?, OperationID?) =
      switch contextOf {
      case .report(let id)?: (id, nil)
      case .operation(let id)?: (nil, id)
      case nil: (nil, nil)
      }
    let attributes = try storedJSON(line.attributes)
    try db.execute(
      """
      INSERT INTO lines (service_id, release_id, instance, at, received_at, severity, message, attributes,
      trace_id, span_id, weight, counts, context_of_report, context_of_operation)
      VALUES (\(service.rawValue), \(release.rawValue), \(instance), \(line.at.rawValue), \(receivedAt.rawValue),
      \(line.severity.rawValue), \(line.message), \(attributes), \(line.span?.traceID),
      \(line.span?.spanID), \(weight.weight), \(counts), \(report?.rawValue), \(operation?.rawValue))
      """)
    return line.message.utf8.count + attributes.utf8.count
  }

  /// Stores an operation with its weight and whether its install was sampled, answering its id and its row's bytes, or nil
  /// when its trace's span is stored already.
  public func insertOperation(
    _ operation: StoredOperationInput, service: ServiceID, release: ReleaseID, instance: String,
    receivedAt: Timestamp
  ) throws -> (id: OperationID, bytes: Int)? {
    let attributes = try storedJSON(operation.attributes)
    let id: Int64? = try db.value(
      """
      INSERT INTO operations (service_id, release_id, instance, trace_id, span_id, parent_span_id, name,
      started_at, received_at, duration_us, outcome, reason, attributes, count, weight, sampled,
      origin_service_id, is_root, counts, problem)
      VALUES (\(service.rawValue), \(release.rawValue), \(instance), \(operation.span.traceID),
      \(operation.span.spanID), \(operation.parentSpanID), \(operation.name), \(operation.startedAt.rawValue),
      \(receivedAt.rawValue), \(operation.durationMicroseconds), \(operation.outcome.rawValue),
      \(operation.reason), \(attributes), \(operation.count), \(operation.weight.weight),
      \(operation.sampled), \(operation.origin.rawValue), \(operation.isRoot), \(operation.counts),
      \(operation.isProblem))
      ON CONFLICT (service_id, trace_id, span_id) DO NOTHING RETURNING id
      """)
    return id.map {
      (
        OperationID(rawValue: $0),
        operation.name.utf8.count + (operation.reason?.utf8.count ?? 0) + attributes.utf8.count
      )
    }
  }

  /// Stores the launch of a batch of the release that sends reports, which each of them names, and answers its id with its
  /// row's bytes.
  public func insertLaunch(
    _ launch: ReportLaunch, service: ServiceID, release: ReleaseID, at now: Timestamp
  ) throws -> (id: BatchLaunchID, bytes: Int) {
    let launch = try storedJSON(launch)
    let id = try db.insert(
      """
      INSERT INTO batch_launches (service_id, release_id, received_at, launch)
      VALUES (\(service.rawValue), \(release.rawValue), \(now.rawValue), \(launch))
      """)
    return (BatchLaunchID(rawValue: id), launch.utf8.count)
  }

  /// Stores a report waiting for the worker, answering its id, or nil when its dedupe key is stored already of its service.
  /// `loggedAt` is a logged error's own time, the client's. `counts` is `WaitingReport.counts`.
  public func insertReport(
    service: ServiceID, release: ReleaseID, instance: String, at now: Timestamp, kind: ReportKind,
    dedupeKey: String, loggedAt: Timestamp?, blobKey: String, counts: Bool,
    launch: BatchLaunchID
  ) throws -> ReportID? {
    let id: Int64? = try db.value(
      """
      INSERT INTO reports (service_id, release_id, instance, received_at, kind, dedupe_key,
      logged_at, blob_key, symbolication, counts, launch_id)
      VALUES (\(service.rawValue), \(release.rawValue), \(instance), \(now.rawValue), \(kind.rawValue),
      \(dedupeKey), \(loggedAt?.rawValue), \(blobKey), \(sql: waitingLiteral), \(counts),
      \(launch.rawValue))
      ON CONFLICT (service_id, dedupe_key) DO NOTHING RETURNING id
      """)
    return id.map(ReportID.init(rawValue:))
  }
}

extension WriteTx {
  /// Stores a server's logged error, read and grouped by ingest itself, as it lacks no symbol file: the worker never sees
  /// it. `traceID` is nil of one logged in no span, `blobKey` of one whose body the keep rule does not keep, `group` of one that counts toward nothing. Answers its id and its row's bytes, without its body's.
  public func insertReadError(
    _ read: Resolved, group: GroupID?, service: ServiceID, release: ReleaseID,
    instance: String, at now: Timestamp, dedupeKey: String, loggedAt: Timestamp, traceID: String?,
    blobKey: String?, counts: Bool
  ) throws -> (id: ReportID, bytes: Int) {
    let symbolication = try storedJSON(Symbolication.done(read))
    let id: Int64? = try db.value(
      """
      INSERT INTO reports (service_id, release_id, instance, received_at, kind, dedupe_key,
      logged_at, trace_id, blob_key, symbolication, counts, group_id)
      VALUES (\(service.rawValue), \(release.rawValue), \(instance), \(now.rawValue),
      \(ReportKind.loggedError.rawValue), \(dedupeKey), \(loggedAt.rawValue), \(traceID), \(blobKey),
      \(symbolication), \(counts), \(group?.rawValue))
      ON CONFLICT (service_id, dedupe_key) DO NOTHING RETURNING id
      """)
    guard let id else { throw StoreError.storedTwice(dedupeKey: dedupeKey) }
    return (ReportID(rawValue: id), symbolication.utf8.count)
  }
}

/// The stored problem a line was sent as the context of.
public enum StoredContext: Equatable, Sendable {
  case report(ReportID)
  case operation(OperationID)
}

/// An operation as it is stored: what the batch said of it, with what ingest decided of its weight.
public struct StoredOperationInput: Equatable, Sendable {
  public var name: String
  public var span: SpanRef
  public var parentSpanID: String?
  public var startedAt: Timestamp
  public var durationMicroseconds: Int64
  public var outcome: OperationOutcome
  public var reason: String?
  public var attributes: [Attribute]
  public var count: Int
  public var weight: Estimated
  public var sampled: Bool
  public var origin: ServiceID
  public var isRoot: Bool
  /// Only a production launch's operation counts toward rules and is shown as a sample.
  public var counts: Bool
  /// It failed or passed its budget, or an app's install outside the sample sent it, which sends problems alone.
  public var isProblem: Bool

  public init(
    name: String, span: SpanRef, parentSpanID: String?, startedAt: Timestamp,
    durationMicroseconds: Int64, outcome: OperationOutcome, reason: String?,
    attributes: [Attribute], count: Int, weight: Estimated, sampled: Bool, origin: ServiceID,
    isRoot: Bool, counts: Bool, isProblem: Bool
  ) {
    self.name = name
    self.span = span
    self.parentSpanID = parentSpanID
    self.startedAt = startedAt
    self.durationMicroseconds = durationMicroseconds
    self.outcome = outcome
    self.reason = reason
    self.attributes = attributes
    self.count = count
    self.weight = weight
    self.sampled = sampled
    self.origin = origin
    self.isRoot = isRoot
    self.counts = counts
    self.isProblem = isProblem
  }
}

extension ReadTx {
  /// Whether the release was deployed.
  public func isDeployed(_ release: ReleaseID) throws -> Bool {
    try db.value("SELECT EXISTS (SELECT 1 FROM deploys WHERE release_id = \(release.rawValue))")
      ?? false
  }

  /// Whether an app's release is live and registered, and no deploy yet. A server's has no installs, and is a deploy by its
  /// first production process alone.
  public func isReadyToDeploy(_ release: ReleaseID) throws -> Bool {
    try db.value(
      """
      SELECT registered_at IS NOT NULL AND live_at IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM deploys WHERE release_id = releases.id)
      FROM releases WHERE id = \(release.rawValue)
      """) ?? false
  }

  /// The reports the worker has not read.
  public func waitingReports() throws -> Int {
    try db.value(
      """
      SELECT COUNT(*) FROM reports WHERE symbolication = \(sql: waitingLiteral)
      """) ?? 0
  }

  /// The reports whose read failed, each read again when due.
  public func failedReports() throws -> Int {
    try db.value("SELECT COUNT(*) FROM reports WHERE next_try_at IS NOT NULL") ?? 0
  }

  /// The release's reports received in the minutes that are still to be read (waiting, or their read failed and is due
  /// again), none of a timed batch's (`at`), of production: a debug launch's report counts toward no rule, so its read holds no verdict back.
  public func pendingReports(release: ReleaseID, minutes: ClosedRange<Int64>) throws -> Int {
    try db.value(
      """
      SELECT COUNT(*) FROM reports WHERE release_id = \(release.rawValue)
      AND received_at >= \(minutes.lowerBound * 60_000_000)
      AND received_at < \((minutes.upperBound + 1) * 60_000_000)
      AND (symbolication = \(sql: waitingLiteral) OR next_try_at IS NOT NULL)
      AND counts AND at IS NULL
      """) ?? 0
  }
}
