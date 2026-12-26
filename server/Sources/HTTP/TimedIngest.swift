import Domain
import Ingest
import Journal
import Service
import VigilWire

/// The route of `SendBatch`, which an app sends all that it has to.
let sendBatchPath = "/" + API.SendBatch.path

extension IngestHandler {
  func sendBatch(_ input: API.SendBatch.Input, as project: Project) async throws(BatchFailure)
    -> API.SendBatch.Output
  {
    let batch: TimedBatch
    do throws(IngestRefusal) {
      batch = try await routes.service.plan(input, arrival: time)
    } catch {
      throw .refused(APIError(error))
    }
    let outcome: TimedOutcome
    do throws(IngestFailure) {
      outcome = try await routes.service.ingest(batch, project: project.id, now: time)
    } catch {
      switch error {
      case .refused(let refusal): throw .refused(APIError(refusal))
      case .tooManyNewReleases: throw .refused(tooManyNewReleases(at: time))
      case .unexpected(let error): throw .unexpected(error)
      }
    }
    if case .stored(let stored) = outcome, stored.reports > 0 {
      routes.reportsStored()
    }
    await routes.callersLines.say(outcome, of: batch, project: project)
    return API.SendBatch.Output(batchID: batch.batchID)
  }
}

extension CallersLines {
  /// Says what became of a timed batch, an app's or a server's.
  func say(_ outcome: TimedOutcome, of batch: TimedBatch, project: Project) {
    guard case .stored(let stored) = outcome else {
      say(
        IngestAlreadyStored(project: project.slug, batch: batch.batchID),
        of: .ofProject(project.slug))
      return
    }
    say(TimedBatchStored(stored, of: batch, project: project.slug), of: .ofProject(project.slug))
    let others = stored.others
    if let first = others.first {
      say(
        CountedAsOther(
          project: project.slug, service: batch.service, names: others.names, parts: others.parts,
          words: others.words, first: CallersText(first)), of: .ofProject(project.slug))
    }
    let sender = batch.sender.kind
    for room in stored.dayReached {
      journal(
        SenderDayFull(
          project: project.slug, sender: sender.rawValue, service: batch.service,
          batch: batch.batchID, stores: room, detail: whatADayStores(from: sender, room)))
    }
    if stored.isFirstPastTheCounts {
      journal(
        SenderCountsFull(
          project: project.slug, sender: sender.rawValue, service: batch.service,
          batch: batch.batchID))
    }
  }
}

/// A batch of `SendBatch` or `SendServerBatch` stored: what of it has a row, and what has none, by why.
struct TimedBatchStored: JournalEvent, CallersLine {
  var level: JournalLevel { .info }
  var msg = "ingest: batch stored"
  var project: String
  var service: String
  var batch: String
  var runs: Int
  var reports: Int
  /// The launches that began with them.
  var launches: Int
  var duplicateReports: Int
  /// Runs and reports that the day had no room for.
  var pastDay: Int
  var pastDayUnread: Int
  /// Why, each reason once; nil of none.
  var pastDayUnreadWhy: [String]?
  var inNoGroup: Int
  /// Runs counted as `otherRuns` as the day had made its rows of counts.
  var pastCounts: Int
  var unreadable: Int
  var tooOld: Int
  var keptLinesLeftOut: Int
  var linesBeforeLeftOut: Int
  var attributesLeftOut: Int
  var rulesLeftOut: Int
  var debugIDsLeftOut: Int
  /// As `IngestStored` has the three.
  var releasesUnread: Int
  var appBinariesLeftOut: Int
  var deviceTextsCut: Int
  /// What the SDK had thrown away before.
  var droppedBatches: Int
  var droppedRecords: Int
  var droppedLines: Int
  /// How many calls the line stands for (`CallersLines`); nil of a call's own.
  var calls: Int?

  init(_ stored: StoredTimedBatch, of batch: TimedBatch, project: String) {
    self.project = project
    service = batch.service
    self.batch = batch.batchID
    runs = stored.runs
    reports = stored.reports
    launches = stored.isLaunchCounted ? 1 : 0
    duplicateReports = stored.duplicateReports
    pastDay = stored.pastDay
    pastDayUnread = stored.pastDayUnread.count
    pastDayUnreadWhy =
      stored.pastDayUnread.isEmpty ? nil : Set(stored.pastDayUnread.map(\.rawValue)).sorted()
    inNoGroup = stored.inNoGroup
    pastCounts = stored.runsPastTheCounts
    unreadable = batch.leftOut.unreadable + stored.newReleasesLeftOut
    tooOld = batch.leftOut.tooOld
    keptLinesLeftOut = stored.keptLinesLeftOut
    linesBeforeLeftOut = batch.leftOut.linesBefore
    attributesLeftOut = batch.leftOut.attributes
    rulesLeftOut = batch.leftOut.rules
    debugIDsLeftOut = stored.debugIDsLeftOut
    releasesUnread = batch.leftOut.releasesUnread
    appBinariesLeftOut = batch.leftOut.appBinaries
    deviceTextsCut = batch.leftOut.deviceTextsCut
    droppedBatches = batch.leftOut.droppedBatches
    droppedRecords = batch.leftOut.droppedRecords
    droppedLines = batch.leftOut.droppedLines
  }

  mutating func takeIn(_ earlier: Self) {
    calls = together(calls, earlier.calls)
    runs += earlier.runs
    reports += earlier.reports
    launches += earlier.launches
    duplicateReports += earlier.duplicateReports
    pastDay += earlier.pastDay
    pastDayUnread += earlier.pastDayUnread
    let whys = (pastDayUnreadWhy ?? []) + (earlier.pastDayUnreadWhy ?? [])
    pastDayUnreadWhy = whys.isEmpty ? nil : Set(whys).sorted()
    inNoGroup += earlier.inNoGroup
    pastCounts += earlier.pastCounts
    unreadable += earlier.unreadable
    tooOld += earlier.tooOld
    keptLinesLeftOut += earlier.keptLinesLeftOut
    linesBeforeLeftOut += earlier.linesBeforeLeftOut
    attributesLeftOut += earlier.attributesLeftOut
    rulesLeftOut += earlier.rulesLeftOut
    debugIDsLeftOut += earlier.debugIDsLeftOut
    releasesUnread += earlier.releasesUnread
    appBinariesLeftOut += earlier.appBinariesLeftOut
    deviceTextsCut += earlier.deviceTextsCut
    droppedBatches += earlier.droppedBatches
    droppedRecords += earlier.droppedRecords
    droppedLines += earlier.droppedLines
  }

  enum CodingKeys: String, CodingKey {
    case msg, project, service, batch, runs, reports, launches, unreadable, calls
    case duplicateReports = "duplicate_reports"
    case pastDay = "past_day"
    case pastDayUnread = "past_day_unread"
    case pastDayUnreadWhy = "past_day_unread_why"
    case inNoGroup = "in_no_group"
    case pastCounts = "past_counts"
    case tooOld = "too_old"
    case keptLinesLeftOut = "kept_lines_left_out"
    case linesBeforeLeftOut = "lines_before_left_out"
    case attributesLeftOut = "attributes_left_out"
    case rulesLeftOut = "rules_left_out"
    case debugIDsLeftOut = "debug_ids_left_out"
    case releasesUnread = "releases_unread"
    case appBinariesLeftOut = "app_binaries_left_out"
    case deviceTextsCut = "device_texts_cut"
    case droppedBatches = "dropped_batches"
    case droppedRecords = "dropped_records"
    case droppedLines = "dropped_lines"
  }
}

/// Names of operations, their parts or their words past what a service or a name may have: each run of them is counted as
/// `otherRuns`.
struct CountedAsOther: JournalEvent, CallersLine {
  var level: JournalLevel { .notice }
  var msg = "ingest: counted as other"
  var project: String
  var service: String
  var names: Int
  var parts: Int
  var words: Int
  /// The first of them.
  var first: CallersText
  var detail =
    "a service has \(maxRunNames) names of operations, and a name \(maxPartsPerName) parts and \(maxWordsPerName) words: the "
    + "runs of the others are counted together as \(otherRuns). Take what differs from run to run, as an id or a path, out of "
    + "the name, the part or the word"
  /// How many calls the line stands for (`CallersLines`); nil of a call's own.
  var calls: Int?

  mutating func takeIn(_ earlier: Self) {
    calls = together(calls, earlier.calls)
    names += earlier.names
    parts += earlier.parts
    words += earlier.words
  }
}

/// A batch reached a bound of what a project's apps, or its servers, store in a day: one line for each bound a day.
struct SenderDayFull: JournalEvent {
  var level: JournalLevel { .notice }
  var msg = "ingest: sender's day full"
  var project: String
  /// Whose day it is: the project's apps' (`app`) or its servers' (`server`).
  var sender: String
  /// The batch that reached it, with its service, which need not be the one that sent the most.
  var service: String
  var batch: String
  /// What the day stores from the next batch on, until it is over (UTC).
  var stores: DayRoom
  /// `whatADayStores`.
  var detail: String
}

/// What becomes of what a project's apps, or its servers, send on a day that stores `room`, and what to look at.
func whatADayStores(from sender: IngestKeyKind, _ room: DayRoom) -> String {
  let what =
    switch (room, sender) {
    case (.everything, _): "all that comes is stored and counted"
    case (.problemsAlone, _):
      "a run that ended ok is counted and gets no row; all else is stored and counted as before"
    case (.countsAlone, .app):
      "what comes is counted all the same, but for two: of an app's error whose group a symbol file would tell, the launch that "
        + "it ended is counted alone, and a phone's kept lines are left out"
    case (.countsAlone, .server): "everything that comes is counted, and nothing of it is stored"
    }
  let whose =
    switch sender {
    case .app: "app"
    case .server: "server"
    }
  return what
    + ". The day ends at midnight UTC. Look at which \(whose) sends the most, and what: `runs` and `reports` of the lines "
    + "`ingest: batch stored`, by their `service`"
}

/// The day of a project's apps, or of its servers, has made the new rows of counts that its runs may: one line a day.
struct SenderCountsFull: JournalEvent {
  var level: JournalLevel { .notice }
  var msg = "ingest: sender's counts full"
  var project: String
  /// As of `SenderDayFull`, and so are the next two.
  var sender: String
  var service: String
  var batch: String
  var detail =
    "today's batches made \(maxNewRunCountsPerDay) new rows of counts, one for each name, part, outcome and word of a run in a "
    + "release and an hour. Until midnight UTC a run that would want one more is counted as \(otherRuns), by its outcome, in its "
    + "release and hour, and one of an error, past \(maxNewCountsPerDay) of all, is counted in no group. No run and no launch is left "
    + "out of the counts. Look for an id or a path in a name, a part or a word, of which `ingest: counted as other` names the "
    + "first that was past its bound, and for versions that nobody released"
}
