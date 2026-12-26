import Blobs
import Budget
public import Domain
import Foundation
import Grouping
public import Ingest
import Reports
import Store
public import VigilWire

public enum TimedOutcome: Equatable, Sendable {
  case stored(StoredTimedBatch)
  /// The batch was stored before: answered as stored, and nothing changes.
  case alreadyStored
}

/// What storing a timed batch came to.
public struct StoredTimedBatch: Equatable, Sendable {
  /// The runs stored, and the reports.
  public var runs = 0
  public var reports = 0
  /// Reports stored before under the same dedupe key, from another batch.
  public var duplicateReports = 0
  /// Whether it counted its launch.
  public var isLaunchCounted = false
  /// The runs and reports that the day of the project's apps, or of its servers, has no room for: not stored, and counted
  /// but for what a debug build sends.
  public var pastDay = 0
  /// Why each app's report that came past the day could not be read: it is counted nowhere.
  public var pastDayUnread: [Unresolved] = []
  /// The errors counted in no group, as the day had made `maxNewGroupsPerDay`, or as they came past the day and lack a symbol
  /// file: they stand in no count but the launch's that one ended.
  public var inNoGroup = 0
  /// Reports of a new release past the day's `maxNewReleasesPerDay`.
  public var newReleasesLeftOut = 0
  /// The debug ids its launch and its reports named that have the form of none, or that their release has no room for.
  public var debugIDsLeftOut = 0
  /// A phone's kept lines that came too soon after its last, or past the day's.
  public var keptLinesLeftOut = 0
  /// The names, the parts and the words past their bounds, each once, counted as `otherRuns`, and the first of them.
  public var names = 0
  public var parts = 0
  public var words = 0
  public var firstOther: String?
  /// What the day stores from this batch on, for each of its bounds that this batch reached.
  public var dayReached: [DayRoom] = []
}

extension Service {
  /// Plans an app's timed batch, one that brings a payload once those before it are decoded. The others wait for none.
  public func plan(_ batch: API.SendBatch.Input, arrival: Timestamp) async throws(IngestRefusal)
    -> TimedBatch
  {
    let bringsAPayload = batch.records.contains {
      if case .metricKitDiagnostic = $0 { true } else { false }
    }
    guard bringsAPayload else { return try Ingest.plan(batch, arrival: arrival) }
    return try await payloads.alone { () throws(IngestRefusal) in
      try Ingest.plan(batch, arrival: arrival)
    }
  }

  /// Stores a timed batch, an app's or a server's, in one write transaction with its id: its rows, and every count of what
  /// came in it. What is read of its reports is read, and the files that they bring are written, before the writer is held; of
  /// a day that stores counts alone no file is, and an app's error is read here with no symbol file, to be counted.
  public func ingest(_ batch: TimedBatch, project: ProjectID, now: Timestamp)
    async throws(IngestFailure) -> TimedOutcome
  {
    let sender = batch.sender.kind
    var ready: [ReadyReport] = []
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
      try await blobs.write(unnamed: ready.compactMap(\.file), by: sender)
    } catch {
      throw .unexpected(error)
    }
    let (reports, keys) = (ready, ready.compactMap(\.file?.key))
    do {
      let (outcome, named) = try await store.write { tx -> (TimedOutcome, [BlobKey]) in
        let service = try tx.ensureService(project: project, name: batch.service).id
        guard
          try tx.insertBatch(
            project: project, service: service, batchID: batch.batchID, isTimed: true, at: now)
        else { return (.alreadyStored, []) }
        guard let release = try tx.release(of: batch, service: service, at: now) else {
          throw TooManyNewReleases()
        }
        let day = try tx.read.senderDay(now.day, of: project, sender: sender)
        var write = TimedWrite(
          tx: tx, batch: batch, project: project, service: service, release: release,
          // no file was written where there was no room for one: a project's deletion may have taken the day's row since
          room: .stricter(roomBefore, day.room), now: now)
        try write.sender()
        for run in batch.runs { try write.store(run) }
        try write.addRuns()
        for rule in batch.rules { try write.keep(rule) }
        for report in reports { try write.store(report) }
        for more in batch.moreErrors { try write.count(more) }
        write.stored.dayReached = try tx.addToDay(
          rows: write.rows, bytes: write.bytes, of: project, sender: sender, day, at: now)
        return (.stored(write.stored), write.named)
      }
      // lookup: asked of each file that was written
      let isNamed = Set(named)
      blobs.discard(unnamed: keys.filter { !isNamed.contains($0) })
      return outcome
    } catch {
      blobs.discard(unnamed: keys)
      throw error is TooManyNewReleases ? .tooManyNewReleases : .unexpected(error)
    }
  }
}

extension WriteTx {
  /// The release of a timed batch: a server's is made whenever a process names it, and an app's while its day has room.
  fileprivate func release(of batch: TimedBatch, service: ServiceID, at now: Timestamp) throws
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

/// A report of a timed batch with what was read or written of it before the transaction.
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
  var report: TimedReport
  var content: Content

  init(
    _ report: TimedReport, of batch: TimedBatch, storesReports: Bool, body: BlobKey,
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

/// One timed batch being written, in its transaction.
private struct TimedWrite {
  let tx: WriteTx
  let batch: TimedBatch
  let project: ProjectID
  let service: ServiceID
  let release: ReleaseID
  /// What the day stores of the batch.
  let room: DayRoom
  let now: Timestamp
  var stored = StoredTimedBatch()
  private(set) var rows = 0
  private(set) var bytes = 0
  /// The files that a row names.
  private(set) var named: [BlobKey] = []
  /// The batch's launch, stored with its first report.
  private var launch: BatchLaunchID?

  private struct Name: Hashable {
    var kind: RunKind
    var name: String
  }
  private struct End: Hashable {
    var name: RunNameID
    var part: String
    var outcome: RunOutcome
    var word: String
  }
  private struct HourOfAnEnd: Hashable {
    var end: RunEndID
    var hour: Int64
  }
  // lookup: the rows of the names and of the ends met so far, found by what the runs say
  private var names: [Name: RunNameID] = [:]
  // lookup: as of the names
  private var ends: [End: RunEndID] = [:]
  // lookup: what is added to an hour's row, found by its key
  private var hours: [HourOfAnEnd: RunDurations] = [:]
  // lookup: a name's newest `ok`, found by the name
  private var newestOK: [RunNameID: Timestamp] = [:]
  // lookup: the parts and the words past their bounds, to count each once
  private var otherParts: Set<String> = []
  // lookup: as of the parts
  private var otherWords: Set<String> = []

  init(
    tx: WriteTx, batch: TimedBatch, project: ProjectID, service: ServiceID, release: ReleaseID,
    room: DayRoom, now: Timestamp
  ) {
    self.tx = tx
    self.batch = batch
    self.project = project
    self.service = service
    self.release = release
    self.room = room
    self.now = now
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
      if !launch.launch.appBinaries.isEmpty {
        try tx.setAppBinaries(launch.launch.appBinaries, of: release)
      }
      stored.debugIDsLeftOut += try tx.addDebugIDs(
        launch.debugIDs.map { NamedDebugID($0, binary: nil) }, to: release)
      if let began = launch.began {
        try tx.countLaunch(of: release, at: began, isCrashed: false)
        stored.isLaunchCounted = true
      }
    case .server(let process):
      try tx.sawInstance(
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
    let name = try name(run.kind, run.name)
    let end = try end(of: name, run)
    if hasRoom {
      addRow(
        try tx.insertRun(
          RunInput(
            end: end, at: run.at, durationMicroseconds: run.durationMicroseconds,
            databaseMicroseconds: run.databaseMicroseconds,
            outsideMicroseconds: run.outsideMicroseconds, calls: run.calls, detail: run.detail,
            caller: run.caller, subject: run.subject, requestID: run.requestID,
            traceID: run.traceID, spanID: run.spanID, parentSpanID: run.parentSpanID,
            before: run.before, counts: batch.counts), release: release, instance: batch.instance))
      stored.runs += 1
    }
    guard batch.counts else { return }
    hours[HourOfAnEnd(end: end, hour: run.at.hour), default: RunDurations()].add(
      microseconds: run.durationMicroseconds, databaseMicroseconds: run.databaseMicroseconds,
      outsideMicroseconds: run.outsideMicroseconds)
    if run.outcome == .ok {
      newestOK[name] = max(run.at, newestOK[name] ?? run.at)
    }
  }

  /// Adds the runs taken to their hours, a row of each once.
  mutating func addRuns() throws {
    for (key, durations) in hours {
      try tx.addRuns(durations, of: key.end, release: release, hour: key.hour)
    }
    for (name, time) in newestOK { try tx.sawOK(of: name, at: time) }
  }

  private mutating func name(_ kind: RunKind, _ name: String) throws -> RunNameID {
    let key = Name(kind: kind, name: name)
    if let held = names[key] { return held }
    let made = try tx.runName(name, kind: kind, of: service)
    if made.isOther {
      stored.names += 1
      stored.firstOther = stored.firstOther ?? name
    }
    names[key] = made.id
    return made.id
  }

  private mutating func end(of name: RunNameID, _ run: PlannedRun) throws -> RunEndID {
    let key = End(name: name, part: run.part, outcome: run.outcome, word: run.word)
    if let held = ends[key] { return held }
    let made = try tx.runEnd(of: name, part: run.part, outcome: run.outcome, word: run.word)
    if made.isOtherPart, otherParts.insert("\(name.rawValue):\(run.part)").inserted {
      stored.parts += 1
      stored.firstOther = stored.firstOther ?? run.part
    }
    if made.isOtherWord, otherWords.insert("\(name.rawValue):\(run.word)").inserted {
      stored.words += 1
      stored.firstOther = stored.firstOther ?? run.word
    }
    ends[key] = made.id
    return made.id
  }

  /// Keeps what the code says of a flow. A debug process's says nothing of what runs in production, and `otherRuns` is no flow
  /// that a rule could be of.
  mutating func keep(_ planned: PlannedRule) throws {
    guard batch.counts, case .server(let process) = batch.sender else { return }
    let name = try tx.runName(planned.flow, kind: .flow, of: service)
    guard !name.isOther else {
      stored.names += 1
      stored.firstOther = stored.firstOther ?? planned.flow
      return
    }
    try tx.setRule(planned.rule, of: name.id, saidByAProcessFrom: process.startedAt)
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
    let content: TimedReportContent
    var fileBytes = 0
    switch ready.content {
    case .counted(let read):
      stored.pastDay += 1
      try count(read, of: report, release: reportRelease)
      return
    case .serverError(let read, let key):
      if batch.counts {
        group = try self.group(of: key, release: reportRelease)
        try count(1, in: group, release: reportRelease, at: report.at)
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
    let bytes = try tx.insertTimedReport(
      TimedReportInput(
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
    _ read: Result<Resolved, Unresolved>?, of report: TimedReport, release: ReleaseID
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
    let counted = try tx.countTimed(
      resolved, of: service, release: release, appBinaries: launch.appBinaries,
      symbolless: symbolless, at: report.at, now: now)
    if case .inNoGroup = counted { stored.inNoGroup += 1 }
  }

  /// Counts the errors past those that a minute sends whole. A debug process's count toward nothing.
  mutating func count(_ more: MoreErrors) throws {
    guard batch.counts else { return }
    let group = try group(of: readServerError(more.error).key, release: release)
    try count(more.count, in: group, release: release, at: more.at)
  }

  private func group(of key: GroupKey, release: ReleaseID) throws -> GroupID? {
    try tx.group(
      service: service, fingerprint: key.fingerprint, title: key.title, outcome: key.outcome,
      release: release, sender: batch.sender.kind, at: now)
  }

  private mutating func count(
    _ errors: Int, in group: GroupID?, release: ReleaseID, at time: Timestamp
  ) throws {
    guard let group else {
      stored.inNoGroup += errors
      return
    }
    try tx.countEvents(errors, in: group, release: release, at: time, now: now)
  }
}

/// Under what an app's report of a timed batch was counted.
enum CountedTimed {
  case noError
  /// An error whose deciding frames lack a symbol file, or whose group would be one more than its day makes.
  case inNoGroup
  case group(GroupID)
}

extension WriteTx {
  /// Counts a production report of an app that a timed batch brought, by the hour of `time`: the launch that it ended, and its
  /// group's event.
  func countTimed(
    _ read: Resolved, of service: ServiceID, release: ReleaseID, appBinaries: [String],
    symbolless: [String], at time: Timestamp, now: Timestamp
  ) throws -> CountedTimed {
    if read.outcome.crashesItsSession {
      try countLaunch(of: release, at: time, isCrashed: true)
    }
    switch grouped(read, appBinaries: AppBinaries(appBinaries), symbolless: symbolless) {
    case .noError: return .noError
    case .unsymbolicated: return .inNoGroup
    case .group(let key):
      let group = try group(
        service: service, fingerprint: key.fingerprint, title: key.title, outcome: key.outcome,
        release: release, sender: .app, at: now)
      guard let group else { return .inNoGroup }
      try countEvents(1, in: group, release: release, at: time, now: now)
      return .group(group)
    }
  }
}
