import Blobs
import Budget
public import Domain
import Foundation
import Grouping
public import Ingest
import Keep
import Reports
import Store
public import Symbolicate

/// What the worker did with one report.
public enum WorkerStep: Equatable, Sendable {
  /// What is `kept` of it is stored; the rest is the journal's alone.
  case symbolicated(ReportID, SymbolicatedReport, kept: KeptReport)
  case unresolved(ReportID, Unresolved)
  /// A file it needs could not be read: `cause` is the error, for the journal.
  case failed(ReportID, FailedRead, cause: String)
  /// The report was deleted with its project while it was read: nothing is written.
  case deleted(ReportID)
}

/// How many readings of a report may end vigil before it is given up as `neverEnded`. One may be ended by something else (a
/// kill, a power cut, uploads that took the memory), so it loses no crash; and there are fewer than the starts systemd makes
/// in a row (`StartLimitBurst` in deploy/vigil.service), so vigil gets past such a report before it is left stopped.
public let maxUnendedReadings = 3

/// A file of a report's that could not be read.
struct FileUnread: Error {
  var file: ReportFile
  var cause: String
}

extension Service {
  /// Reads the oldest report due, names its frames with the project's symbol files and stores what it read; nil when
  /// none is due. A body that is gone, or that takes more work than a body of its size needs, leaves the report raw;
  /// another file that cannot be read marks it failed, its body kept, to be read again later; a failure of the
  /// database throws, and the report stays due. That a reading begins is stored before it does; a report whose readings
  /// ended vigil `maxUnendedReadings` times is not read again and left raw.
  public func symbolicateNext(now: Timestamp) async throws -> WorkerStep? {
    guard let waiting = try await store.read({ tx in try tx.nextDueReport(now: now) }) else {
      return nil
    }
    // read for each report: a declaration is made by another process while serve runs
    let symbolless = try await store.read { tx in
      try tx.symbollessBinaries(project: waiting.projectID).map(\.name)
    }
    let appBinaries = AppBinaries(waiting.launch.appBinaries)
    let isGivenUp = waiting.unendedReadings >= maxUnendedReadings
    if !isGivenUp {
      try await store.write { tx in try tx.beginReading(of: waiting.id) }
      try await waitWhileHeld()
    }
    let step: WorkerStep
    // 0 of a body that was not read, whose bytes stay counted on its day
    var bodyBytes = 0
    do {
      guard !isGivenUp else { throw Unresolved.neverEnded }
      let body =
        switch waiting.body {
        case .file(let key): try readFile(.body, key, blobs.read)
        case .row(let logged): Data(logged.utf8)
        }
      bodyBytes = body.count
      var budget = WorkBudget(decodingJSON: body.count)
      let sent = try Reports.read(waiting.kind, body: body, budget: &budget)
      // a platform's binary is never answered by an upload: a file of its id, uploaded by mistake, names no frame, so
      // a frame of the platform's is the same in every report; so is a declared symbol-less binary's
      let ids = debugIDs(of: sent) {
        isAppOwn(binary: $0, appBinaries: appBinaries)
          && !symbolless.contains(binaryName($0))
      }
      let stored = try await store.read { tx in
        try tx.symbolFiles(project: waiting.projectID, ids: ids)
      }
      // the bytes the report's symbol files and their parsing share, and the steps, which symbolicate holds
      let sharing = WorkBudget(bytes: maxBytes, steps: maxSteps)
      let read: SymbolicatedReport
      if stored.isEmpty {
        read = try symbolicate(sent, files: [:], budget: &budget, sharing: sharing)
      } else {
        do {
          read = try await readingTurn.taking(waiting: nil) {
            try await symbolicateByItsFiles(
              sent, ids: ids, of: waiting.projectID, budget: &budget, sharing: sharing)
          }
        } catch NoTurn.stopping {
          throw CancellationError()
        }
      }
      var kept = kept(read.resolved)
      kept.debugIDsLeftOut = sent.debugIDsLeftOut
      step = .symbolicated(waiting.id, read, kept: kept)
    } catch let unresolved as Unresolved {
      step = .unresolved(waiting.id, unresolved)
    } catch let unread as FileUnread {
      if unread.file == .body, case .file(let key) = waiting.body,
        !blobs.exists(BlobKey(rawValue: key))
      {
        step = .unresolved(waiting.id, .bodyMissing)
      } else {
        step = .failed(
          waiting.id, FailedRead(file: unread.file, earlierAttempts: waiting.attempts, now: now),
          cause: unread.cause)
      }
    }
    let (read, readBytes) = (step, bodyBytes)
    let (written, bodyGone) = try await store.write { tx -> (WorkerStep, Bool) in
      guard try tx.read.hasReport(waiting.id) else { return (.deleted(waiting.id), false) }
      var written = read
      let bodyGone = try record(
        &written, of: waiting, bodyBytes: readBytes, appBinaries: appBinaries,
        symbolless: symbolless, tx: tx)
      return (written, bodyGone)
    }
    if bodyGone, case .file(let key) = waiting.body {
      // the body's day goes with the sweep, so a file left here costs nothing and stops no later report
      try? blobs.delete(BlobKey(rawValue: key))
    }
    return written
  }

  /// Names the frames of `sent` with the stored files of `ids`, which it holds whole until it returns. They are asked for here, once
  /// the report has its turn: an upload that it waited for may have taken the place of one.
  private func symbolicateByItsFiles(
    _ sent: SentReport, ids: [DebugID], of project: ProjectID, budget: inout WorkBudget,
    sharing: WorkBudget
  ) async throws -> SymbolicatedReport {
    let stored = try await store.read { tx in try tx.symbolFiles(project: project, ids: ids) }
    // asked of them all before one is read, as files that pass it together are not to be held to find that out
    var held = 0
    for file in stored {
      held += try readFile(.symbolFile(file.debugID), file.blobKey, blobs.size(of:))
    }
    guard held <= sharing.bytesLimit else { throw Unresolved.tooMuchWork }
    // lookup: a symbol file's bytes, found by its id
    var files: [DebugID: [UInt8]] = [:]
    for file in stored {
      files[file.debugID] = try readFile(
        .symbolFile(file.debugID), file.blobKey, blobs.readBytes)
    }
    return try symbolicate(sent, files: files, budget: &budget, sharing: sharing)
  }

  /// Counts the reading that the vigil before this one began and that ended it, before the worker begins one of its own;
  /// answers its report, and how many of its readings ended so.
  public func countUnendedReading() async throws -> (report: ReportID, times: Int)? {
    guard try await store.read({ tx in try tx.reportBeingRead() }) != nil else { return nil }
    return try await store.write { tx in try tx.countUnendedReading() }
  }

  /// Takes back that a reading began, where one is on as vigil stops in order: no fault of its report's ends that one.
  /// The worker is cancelled first, so no reading begins after this. It is written without asking whether one is on: a
  /// read beside the writer does not see the beginning that is being stored, and this write waits for that one.
  public func takeBackReading() async throws {
    try await store.writeAtAStop { tx in try tx.takeBackReading() }
  }

  /// Waits while the tests' lever is there, until a stop cancels the worker.
  private func waitWhileHeld() async throws {
    while let path = readingHeldWhileFileAt, FileManager.default.fileExists(atPath: path) {
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  /// Stores what was read of the report, with the debug ids that its release had no room for counted into `step`, and counts
  /// its bytes on its day, answering whether its body goes.
  private func record(
    _ step: inout WorkerStep, of waiting: WaitingReport, bodyBytes: Int, appBinaries: AppBinaries,
    symbolless: [String], tx: WriteTx
  ) throws -> Bool {
    switch step {
    case .symbolicated(let id, let read, var kept):
      let stored = try tx.setSymbolication(.done(kept.resolved), of: id)
      if waiting.counts {
        kept.debugIDsLeftOut += try tx.addDebugIDs(
          appDebugIDs(of: read.resolved, appBinaries: appBinaries, symbolless: symbolless)
            .map(\.withItsNameBounded), to: waiting.releaseID)
        step = .symbolicated(id, read, kept: kept)
      }
      let bodyGoes = try settle(waiting, read.resolved, symbolless: symbolless, tx: tx)
      try addToDay(read: stored, bodyDropped: bodyGoes ? bodyBytes : 0, of: waiting, tx: tx)
      return bodyGoes
    case .unresolved(let id, let reason):
      _ = try tx.setSymbolication(.raw(reason), of: id)
      try tx.dropBodyAndContext(of: id)
      try addToDay(read: 0, bodyDropped: bodyBytes, of: waiting, tx: tx)
      return true
    case .failed(let id, let failed, _):
      _ = try tx.setSymbolication(.failed(failed), of: id)
      return false
    case .deleted:
      return false
    }
  }

  /// Counts the bytes on the day that bounds the batch's sender.
  private func addToDay(read: Int, bodyDropped: Int, of report: WaitingReport, tx: WriteTx) throws {
    if report.timedAt == nil {
      try tx.addToDay(read: read, bodyDropped: bodyDropped, of: report)
    } else {
      try tx.addToAppsDay(read: read, bodyDropped: bodyDropped, of: report)
    }
  }

  /// Counts what was read of a report that a timed batch brought, and answers whether its body goes: that of what is no error
  /// alone, as the day of the project's apps bounds what they store. A debug build's is kept, in no group.
  private func settleTimed(
    _ report: WaitingReport, at time: Timestamp, _ resolved: Resolved, symbolless: [String],
    tx: WriteTx
  ) throws -> Bool {
    let day = ArrivalDay(service: report.serviceID, sender: .app, at: report.receivedAt)
    guard resolved.outcome.isError else {
      if report.counts {
        _ = try tx.countTimed(
          resolved, release: report.releaseID,
          appBinaries: report.launch.appBinaries, symbolless: symbolless, at: time,
          on: day)
      }
      try tx.dropBodyAndContext(of: report.id)
      return true
    }
    guard report.counts else { return false }
    let counted = try tx.countTimed(
      resolved, release: report.releaseID,
      appBinaries: report.launch.appBinaries, symbolless: symbolless, at: time,
      on: day)
    if case .group(let group) = counted { try tx.setGroup(group, of: report.id) }
    return false
  }

  /// What `read` gives of a file of a report's, an error of it said to be that file's.
  private func readFile<Answer>(
    _ file: ReportFile, _ key: String, _ read: (BlobKey) throws -> Answer
  ) throws(FileUnread) -> Answer {
    do {
      return try read(BlobKey(rawValue: key))
    } catch {
      throw FileUnread(file: file, cause: String(describing: error))
    }
  }

  /// Counts what was read of the report, and answers whether its body goes.
  private func settle(
    _ report: WaitingReport, _ resolved: Resolved, symbolless: [String], tx: WriteTx
  ) throws -> Bool {
    if let time = report.timedAt {
      return try settleTimed(report, at: time, resolved, symbolless: symbolless, tx: tx)
    }
    guard report.counts else {
      try tx.dropBodyAndContext(of: report.id)
      return true
    }
    let keeps: Bool
    switch try tx.count(resolved, of: report.sender, symbolless: symbolless) {
    case .noError:
      keeps = false
    case .unsymbolicated(let inRelease):
      keeps = keepsBody(
        reportsInRelease: inRelease,
        keptThisHour: try tx.read.keptUnsymbolicatedBodies(
          of: report.releaseID, inHourOf: report.receivedAt, besides: report.id,
          enough: keepPerHour))
    case .group(let group, let inRelease):
      try tx.setGroup(group, of: report.id)
      keeps = keepsBody(
        reportsInRelease: inRelease,
        keptThisHour: try tx.read.keptBodies(
          of: group, inHourOf: report.receivedAt, besides: report.id, enough: keepPerHour))
    }
    if !keeps {
      try tx.dropBodyAndContext(of: report.id)
    }
    return !keeps
  }
}
