import Blobs
import Budget
public import Domain
import Foundation
import Grouping
public import Ingest
import Reports
import Store
import Symbolicate
public import VigilWire

public enum IngestOutcome: Equatable, Sendable {
  case stored(StoredBatch)
  /// The batch was stored before: answered as stored, and nothing changes.
  case alreadyStored
}

/// What storing a batch came to.
public struct StoredBatch: Equatable, Sendable {
  /// The runs stored, and the reports.
  public var runs = 0
  public var reports = 0
  /// Reports stored before under the same dedupe key, from another batch.
  public var duplicateReports = 0
  /// Whether it counted its launch.
  public var isLaunchCounted = false
  /// The runs and reports that the day of the project's apps, or of its servers, has no room for: not stored, and counted
  /// but for what a debug build sends and a phone's kept lines, which count nowhere.
  public var pastDay = 0
  /// Why each app's report that came past the day could not be read: it is counted nowhere.
  public var pastDayUnread: [Unresolved] = []
  /// The errors counted in no group, as the day had made `maxNewGroupsPerDay` or `maxNewCountsPerDay`, or as they came past the
  /// day and lack a symbol file: they stand in no count but the launch's that one ended.
  public var inNoGroup = 0
  /// Reports of a new release past the day's `maxNewReleasesPerDay`.
  public var newReleasesLeftOut = 0
  /// The debug ids its launch and its reports named that have the form of none, or that their release has no room for.
  public var debugIDsLeftOut = 0
  /// A phone's kept lines that came too soon after its last, or past the day's.
  public var keptLinesLeftOut = 0
  /// What was past the bounds of the names, the parts and the words, and is counted as `otherRuns`: none of a batch that
  /// counts in nothing.
  public var others = PastTheBounds()
  /// The runs that are counted as `otherRuns` by their outcome alone, as their hour would have been one row of counts more
  /// than the day makes (`maxNewRunCountsPerDay`).
  public var runsPastTheCounts = 0
  /// Whether the day has made those rows, and this batch is the first to find it so.
  public var isFirstPastTheCounts = false
  /// What the day stores from this batch on, for each of its bounds that this batch reached.
  public var dayReached: [DayRoom] = []
  /// What became of problems by its errors.
  public var problems: [ProblemNews] = []
}

extension Service {
  /// The project the key is of, and the key's kind.
  public func project(ingestKey: String) async throws -> (Project, kind: IngestKeyKind)? {
    try await store.read { tx in try tx.project(ingestKey: ingestKey) }
  }

  /// The token a secret is, if any.
  public func token(secret: String) async throws -> APIToken? {
    let hash = tokenHash(secret)
    return try await store.read { tx in try tx.apiToken(hash: hash) }
  }

  /// Plans an app's batch, one that brings a payload once those before it are decoded. The others wait for none.
  public func plan(_ batch: API.SendBatch.Input, arrival: Timestamp) async throws(IngestRefusal)
    -> PlannedBatch
  {
    let bringsAPayload = batch.records.contains {
      if case .metricKitDiagnostic = $0 { true } else { false }
    }
    guard bringsAPayload else { return try Ingest.plan(batch, arrival: arrival) }
    return try await payloads.alone { () throws(IngestRefusal) in
      try Ingest.plan(batch, arrival: arrival)
    }
  }

  /// Stores a batch, an app's or a server's, in one write transaction with its id: its rows, and every count of what
  /// came in it. What is read of its reports is read, and the files that they bring are written, before the writer is held; of
  /// a day that stores counts alone no file is, and an app's error is read here with no symbol file, to be counted.
  public func ingest(_ batch: PlannedBatch, project: ProjectID, now: Timestamp)
    async throws(IngestFailure) -> IngestOutcome
  {
    let sender = batch.sender.kind
    var ready: [ReadyReport] = []
    let moreErrors: [ReadyMoreErrors]
    let roomBefore: DayRoom
    do {
      try await lookForTheDatabasesFiles()
      roomBefore = try await store.read { tx in
        try tx.senderDay(now.day, of: project, sender: sender).room
      }
      for report in batch.reports {
        ready.append(
          try await ReadyReport(
            report, of: batch, storesReports: roomBefore.stores(isOfAProblem: true),
            body: .report(project: project, at: now), decodingBy: payloads))
      }
      // a debug process's count toward nothing
      moreErrors = try (batch.counts ? batch.moreErrors : []).map {
        ReadyMoreErrors(at: $0.at, count: $0.count, key: try readServerError($0.error).key)
      }
      try await blobs.write(unnamed: ready.compactMap(\.file), by: sender)
    } catch {
      throw .unexpected(error)
    }
    let (reports, keys) = (ready, ready.compactMap(\.file?.key))
    do {
      let (outcome, named) = try await store.write { tx -> (IngestOutcome, [BlobKey]) in
        let service = try tx.ensureService(project: project, name: batch.service).id
        guard
          try tx.insertBatch(
            project: project, service: service, batchID: batch.batchID, at: now)
        else { return (.alreadyStored, []) }
        guard let release = try tx.release(of: batch, service: service, at: now) else {
          throw TooManyNewReleases()
        }
        let day = try tx.read.senderDay(now.day, of: project, sender: sender)
        var write = BatchWrite(
          tx: tx, batch: batch, project: project, service: service, release: release,
          // no file was written where there was no room for one: a project's deletion may have taken the day's row since
          room: .stricter(roomBefore, day.room), now: now)
        try write.sender()
        for run in batch.runs { try write.store(run) }
        try write.addRuns()
        for rule in batch.rules { try write.keep(rule) }
        for report in reports { try write.store(report) }
        for more in moreErrors { try write.count(more) }
        var stored = write.whatWasStored
        stored.dayReached = try tx.addToDay(
          rows: write.rows, bytes: write.bytes, of: project, sender: sender, day, at: now)
        stored.isFirstPastTheCounts = try tx.findsTheCountsFull(
          of: project, sender: sender, at: now)
        return (.stored(stored), write.named)
      }
      // lookup: asked of each file that was written
      let isNamed = Set(named)
      if store.lost == nil { blobs.discard(unnamed: keys.filter { !isNamed.contains($0) }) }
      return outcome
    } catch {
      // once the database is lost no file goes: the sweep of its day deletes what no row names
      if store.lost == nil { blobs.discard(unnamed: keys) }
      throw error is TooManyNewReleases ? .tooManyNewReleases : .unexpected(error)
    }
  }
}

/// Why `ingest` stored nothing: the batch's release is one too many, or the store failed.
public enum IngestFailure: Error {
  /// The call's own release is a new one past the day's `maxNewReleasesPerDay`: to be sent again, as nothing is wrong with it.
  case tooManyNewReleases
  case unexpected(any Error)
}

/// A call's own release is new past the day's `maxNewReleasesPerDay`, which ends the call's transaction.
struct TooManyNewReleases: Error {}

extension WriteTx {
  /// The release that an app's call or a report of it names, made where the service has none of the name and the day has room
  /// for one more, nil where it has none: one that is held, as each that was registered is, is taken whatever the day made.
  func appRelease(_ name: ReleaseName, of service: ServiceID, at now: Timestamp) throws
    -> ReleaseID?
  {
    guard
      try read.hasRelease(service: service, name)
        || read.unregisteredReleases(of: service, madeOn: now.day) < maxNewReleasesPerDay
    else { return nil }
    return try ensureRelease(service: service, version: name.version, build: name.build, at: now)
  }
}

extension WriteTx {
  /// The release of a batch: a server's is made whenever a process names it, and an app's while its day has room.
  fileprivate func release(of batch: PlannedBatch, service: ServiceID, at now: Timestamp) throws
    -> ReleaseID?
  {
    switch batch.sender {
    case .app: try appRelease(batch.release, of: service, at: now)
    case .server:
      try ensureRelease(
        service: service, version: batch.release.version, build: batch.release.build, at: now)
    }
  }
}

/// A report of a batch with what was read or written of it before the transaction.
private struct ReadyReport {
  enum Content {
    /// Its file is written: an exit's, a diagnostic's or kept lines'.
    case file(BlobKey, Data)
    /// An app's logged error, which the worker reads.
    case waiting(LoggedError)
    case serverError(Resolved, GroupKey)
    /// An app's of a day that stores counts alone, read with no symbol file: nil of a debug build's, and of kept lines.
    case counted(Result<Resolved, Unresolved>?)
  }
  var report: PlannedReport
  var content: Content

  init(
    _ report: PlannedReport, of batch: PlannedBatch, storesReports: Bool, body: BlobKey,
    decodingBy payloads: PayloadDecoder
  ) async throws {
    self.report = report
    switch (batch.sender, report.content) {
    case (.server, .logged(let error)):
      let (read, key) = try readServerError(error)
      content = .serverError(read, key)
    case (.server, .file):
      fatalError(
        "a server's batch was planned with a \(report.kind.rawValue), which its key cannot send")
    case (.app, .file(let data)) where storesReports:
      content = .file(body, data)
    case (.app, .logged(let error)) where storesReports:
      content = .waiting(error)
    case (.app, .file(let data)):
      let isRead = batch.counts && report.kind != .lines
      content = .counted(
        isRead ? await readWithNoSymbolFile(report.kind, data, decodingBy: payloads) : nil)
    case (.app, .logged(let error)):
      content = .counted(
        batch.counts
          ? await readWithNoSymbolFile(.loggedError, error.body, decodingBy: payloads) : nil)
    }
  }

  var file: (key: BlobKey, bytes: Data)? {
    if case .file(let key, let bytes) = content { (key, bytes) } else { nil }
  }
}

/// Errors that came past those which a minute sends whole, with the group that they are of, read before the transaction as that
/// of one sent whole is.
private struct ReadyMoreErrors {
  var at: Timestamp
  var count: Int
  var key: GroupKey
}

/// What a report says with no symbol file, or why nothing could be read of it.
func readWithNoSymbolFile(_ kind: ReportKind, _ body: Data, decodingBy payloads: PayloadDecoder)
  async -> Result<Resolved, Unresolved>
{
  @Sendable func reading() throws(Unresolved) -> Resolved {
    var budget = WorkBudget(decodingJSON: body.count)
    return try readWithNoSymbolFile(kind, body: body, budget: &budget)
  }
  do throws(Unresolved) {
    return .success(
      kind == .metricKitDiagnostic ? try await payloads.alone(reading) : try reading())
  } catch {
    return .failure(error)
  }
}

/// One batch being written, in its transaction.
private struct BatchWrite {
  let tx: WriteTx
  let batch: PlannedBatch
  let project: ProjectID
  let service: ServiceID
  let release: ReleaseID
  /// What the day stores of the batch.
  let room: DayRoom
  let now: Timestamp
  /// Whose places the new rows of what is counted take.
  private let day: ArrivalDay
  private var stored = StoredBatch()
  /// Asked only of the reports, which come after the runs are added.
  private var wholes: WholesReadOnce
  private(set) var rows = 0
  private(set) var bytes = 0
  /// The files that a row names.
  private(set) var named: [BlobKey] = []
  /// When the server's process started, as the store holds it: nil until `sender`, and for an app's batch.
  private var processStart: Timestamp?
  /// The batch's launch, stored with its first report.
  private var launch: BatchLaunchID?

  private struct HourOfAnEnd: Hashable {
    var end: RunEndID
    var hour: Int64
  }
  private struct HourOfOthers: Hashable {
    var outcome: RunOutcome
    var hour: Int64
  }
  private var ends: RunEnds
  // lookup: what is added to an hour's row, found by its key
  private var hours: [HourOfAnEnd: (outcome: RunOutcome, durations: RunDurations)] = [:]
  // lookup: a name's newest `ok`, found by the name
  private var newestOK: [RunNameID: Timestamp] = [:]

  init(
    tx: WriteTx, batch: PlannedBatch, project: ProjectID, service: ServiceID, release: ReleaseID,
    room: DayRoom, now: Timestamp
  ) {
    self.tx = tx
    self.batch = batch
    self.project = project
    self.service = service
    self.release = release
    self.room = room
    self.now = now
    wholes = WholesReadOnce(at: now)
    day = ArrivalDay(service: service, sender: batch.sender.kind, at: now)
    ends = RunEnds(of: service, sender: batch.sender.kind, counts: batch.counts)
  }

  /// What storing it came to so far.
  var whatWasStored: StoredBatch {
    var stored = stored
    if batch.counts { stored.others = ends.others }
    return stored
  }

  private mutating func addRow(_ bytes: Int) {
    rows += 1
    self.bytes += bytes
  }

  /// Keeps what the batch says of its launch or its process.
  mutating func sender() throws {
    switch batch.sender {
    case .app(let launch):
      stored.debugIDsLeftOut = launch.mapIDLeftOut ? 1 : 0
      // a debug build of the same version has binaries of its own no release step uploads
      guard batch.counts else { return }
      try tx.launched(release, by: batch.instance, at: now)
      if !launch.launch.appBinaries.isEmpty {
        try tx.setAppBinaries(launch.launch.appBinaries, of: release)
      }
      stored.debugIDsLeftOut += try tx.addDebugIDs(
        launch.debugIDs.map { NamedDebugID($0, binary: nil) }, to: release)
      if let began = launch.began {
        try tx.countLaunch(of: release, at: began, isCrashed: false, on: day)
        stored.isLaunchCounted = true
      }
    case .server(let process):
      processStart = try tx.sawInstance(
        batch.instance, host: process.host, of: service, release: release,
        startedAt: process.startedAt, stoppedAt: process.stoppedAt, counts: batch.counts, at: now)
    }
  }

  /// Stores a run while the day has room for it, a problem's for longer, and takes it into its hour's count whatever the day.
  mutating func store(_ run: PlannedRun) throws {
    let hasRoom = room.stores(isOfAProblem: run.outcome != .ok)
    if !hasRoom { stored.pastDay += 1 }
    // nothing of a debug build's is counted, so past the day it leaves no name either
    guard hasRoom || batch.counts else { return }
    let name = try ends.name(run.name, kind: run.kind, in: tx)
    let end = try ends.end(
      of: name, part: run.part, outcome: run.outcome, word: run.word, in: tx)
    if hasRoom {
      addRow(
        try tx.insertRun(
          RunInput(
            end: end, outcome: run.outcome, at: run.at,
            durationMicroseconds: run.durationMicroseconds,
            databaseMicroseconds: run.databaseMicroseconds,
            outsideMicroseconds: run.outsideMicroseconds, calls: run.calls, detail: run.detail,
            caller: run.caller, subject: run.subject, requestID: run.requestID,
            traceID: run.traceID, spanID: run.spanID, parentSpanID: run.parentSpanID,
            before: run.before, counts: batch.counts), of: service, release: release,
          instance: batch.instance))
      stored.runs += 1
    }
    guard batch.counts else { return }
    hours[HourOfAnEnd(end: end, hour: run.at.hour), default: (run.outcome, RunDurations())]
      .durations.add(
        microseconds: run.durationMicroseconds, databaseMicroseconds: run.databaseMicroseconds,
        outsideMicroseconds: run.outsideMicroseconds)
    if run.outcome == .ok {
      newestOK[name] = max(run.at, newestOK[name] ?? run.at)
    }
  }

  /// Adds the runs taken to their hours, a row of each once. Those of an hour that would be a row more than the day makes are
  /// added to that of `otherRuns`, by their outcome, which is made whatever the day made. The last places that the day has go to
  /// the hours with the most runs, then by the end and the hour: a dictionary's own order is another in each process.
  mutating func addRuns() throws {
    // lookup: what is added to an hour's row of `otherRuns`, found by its key
    var others: [HourOfOthers: RunDurations] = [:]
    let mostRunsFirst = hours.sorted {
      (-$0.value.durations.runs, $0.key.end.rawValue, $0.key.hour)
        < (-$1.value.durations.runs, $1.key.end.rawValue, $1.key.hour)
    }
    for (key, (outcome, durations)) in mostRunsFirst
    where
      try !tx.countRuns(durations, of: key.end, release: release, hour: key.hour, on: day)
    {
      stored.runsPastTheCounts += durations.runs
      others[HourOfOthers(outcome: outcome, hour: key.hour), default: RunDurations()] += durations
    }
    let othersInOrder = others.sorted {
      ($0.key.outcome.rawValue, $0.key.hour) < ($1.key.outcome.rawValue, $1.key.hour)
    }
    for (key, durations) in othersInOrder {
      try tx.addRuns(
        durations, of: try ends.endOfOthers(key.outcome, in: tx), release: release, hour: key.hour)
    }
    for (name, time) in newestOK.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
      try tx.sawOK(of: name, at: time)
    }
  }

  /// Keeps what the code says of a flow. A debug process's says nothing of what runs in production.
  mutating func keep(_ planned: PlannedRule) throws {
    guard batch.counts, let processStart,
      let name = try ends.flow(planned.flow, in: tx)
    else { return }
    try tx.setRule(planned.rule, of: name, saidByAProcessFrom: processStart, at: now)
  }

  mutating func store(_ ready: ReadyReport) throws {
    let report = ready.report
    guard try !tx.read.hasReport(report.dedupeKey, of: service) else {
      stored.duplicateReports += 1
      return
    }
    if report.kind == .lines,
      try !tx.read.hasRoomForKeptLines(
        of: batch.instance, service: service, project: project, at: now)
    {
      stored.keptLinesLeftOut += 1
      return
    }
    guard
      let reportRelease = report.release == batch.release
        ? release : try tx.appRelease(report.release, of: service, at: now)
    else {
      stored.newReleasesLeftOut += 1
      return
    }
    var group: GroupID?
    let content: ReportContent
    var fileBytes = 0
    switch ready.content {
    case .counted(let read):
      stored.pastDay += 1
      try count(read, of: report, release: reportRelease)
      return
    case .serverError(let read, let key):
      if batch.counts {
        group = try count(
          1, of: key, release: reportRelease, trace: report.traceID, at: report.at)
      }
      guard room.stores(isOfAProblem: true) else {
        stored.pastDay += 1
        return
      }
      content = .read(read)
    case .waiting(let error):
      content = .waitingError(String(decoding: error.body, as: UTF8.self))
    case .file(let key, let data):
      content =
        report.kind == .lines
        ? .lines(blobKey: key.rawValue) : .waitingFile(blobKey: key.rawValue)
      fileBytes = data.count
      named.append(key)
    }
    let bytes = try tx.insertReport(
      ReportInput(
        kind: report.kind, dedupeKey: report.dedupeKey, at: report.at, content: content,
        traceID: report.traceID, spanID: report.spanID, requestID: report.requestID,
        attributes: report.attributes, before: report.before, launch: try storedLaunch(),
        group: group, counts: batch.counts),
      service: service, release: reportRelease, instance: batch.instance, at: now)
    guard let bytes else { throw StoreError.storedTwice(dedupeKey: report.dedupeKey) }
    addRow(bytes + fileBytes)
    stored.reports += 1
  }

  /// The launch of an app's batch, stored once for its reports.
  private mutating func storedLaunch() throws -> BatchLaunchID? {
    if let launch { return launch }
    guard case .app(let sent) = batch.sender else { return nil }
    let (id, bytes) = try tx.insertLaunch(
      sent.launch, service: service, release: release, at: now)
    addRow(bytes)
    launch = id
    return id
  }

  /// Counts an app's report that is not stored, as the worker counts one that it read.
  private mutating func count(
    _ read: Result<Resolved, Unresolved>?, of report: PlannedReport, release: ReleaseID
  ) throws {
    guard case .app(let sent) = batch.sender, let read else { return }
    let resolved: Resolved
    switch read {
    case .failure(let unread):
      stored.pastDayUnread.append(unread)
      return
    case .success(let read): resolved = read
    }
    var launch = sent.launch
    if release != self.release, let own = try tx.read.appBinaries(of: release) {
      launch.appBinaries = own
    }
    let symbolless = try tx.read.symbollessBinaries(project: project).map(\.name)
    stored.debugIDsLeftOut += try tx.addDebugIDs(
      appDebugIDs(
        of: resolved, appBinaries: AppBinaries(launch.appBinaries), symbolless: symbolless
      ).map(\.withItsNameBounded), to: release)
    let counted = try tx.countReport(
      resolved, release: release, appBinaries: launch.appBinaries,
      symbolless: symbolless, trace: report.traceID, at: report.at, on: day,
      telling: &stored.problems, reading: &wholes)
    if case .inNoGroup = counted { stored.inNoGroup += 1 }
  }

  /// Counts the errors past those that a minute sends whole.
  mutating func count(_ more: ReadyMoreErrors) throws {
    _ = try count(more.count, of: more.key, release: release, trace: nil, at: more.at)
  }

  /// Counts a server's errors in their group, and answers it: nil where the day has no place for the group or its hour.
  private mutating func count(
    _ errors: Int, of key: GroupKey, release: ReleaseID, trace: String?, at time: Timestamp
  ) throws -> GroupID? {
    let group = try tx.group(
      fingerprint: key.fingerprint, title: key.title, outcome: key.outcome,
      isAWarning: key.isAWarning, release: release, on: day)
    guard let group, try tx.countEvents(errors, in: group, release: release, at: time, on: day)
    else {
      stored.inNoGroup += errors
      return nil
    }
    stored.problems += try tx.met(group, in: release, trace: trace, reading: &wholes)
    return group
  }
}

/// Under what an app's report of a batch was counted.
enum CountedReport {
  case noError
  /// An error whose deciding frames lack a symbol file, or whose group or hour would be one more than its day makes.
  case inNoGroup
  case group(GroupID)
}

extension WriteTx {
  /// Counts a production report of an app that a batch brought, by the hour of `time`: the launch that it ended, and its
  /// group's event, by which it may open the group's problem (`telling`). `day` is the one on which it arrived.
  func countReport(
    _ read: Resolved, release: ReleaseID, appBinaries: [String],
    symbolless: [String], trace: String?, at time: Timestamp, on day: ArrivalDay,
    telling problems: inout [ProblemNews], reading wholes: inout WholesReadOnce
  ) throws -> CountedReport {
    if read.outcome.crashesItsLaunch {
      try countLaunch(of: release, at: time, isCrashed: true, on: day)
    }
    switch grouped(read, appBinaries: AppBinaries(appBinaries), symbolless: symbolless) {
    case .noError: return .noError
    case .unsymbolicated: return .inNoGroup
    case .group(let key):
      let group = try group(
        fingerprint: key.fingerprint, title: key.title, outcome: key.outcome,
        isAWarning: key.isAWarning, release: release, on: day)
      guard let group, try countEvents(1, in: group, release: release, at: time, on: day) else {
        return .inNoGroup
      }
      problems += try met(group, in: release, trace: trace, reading: &wholes)
      return .group(group)
    }
  }
}

/// Reads a report's body by itself, with no symbol file: a frame that has one, uploaded or not, lacks it.
func readWithNoSymbolFile(_ kind: ReportKind, body: Data, budget: inout WorkBudget)
  throws(Unresolved) -> Resolved
{
  let sent = try Reports.read(kind, body: body, budget: &budget)
  return try symbolicate(
    sent, files: [:], budget: &budget, sharing: WorkBudget(bytes: 0, steps: 0)
  ).resolved
}

extension NamedDebugID {
  /// With its binary's name at `maxBinaryNameBytes` at the most, as it is stored.
  var withItsNameBounded: NamedDebugID {
    NamedDebugID(debugID, binary: binary.map { bounded($0, to: maxBinaryNameBytes) })
  }
}

extension BlobKey {
  /// A key of its own for a report's body.
  static func report(project: ProjectID, at now: Timestamp) -> BlobKey {
    .dated(.reports, project: project, at: now, name: UUID().uuidString.lowercased())
  }
}
