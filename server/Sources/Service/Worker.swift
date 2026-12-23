import Blobs
import Budget
public import Domain
import Foundation
import Grouping
import Keep
import Reports
import Store
public import Symbolicate

/// What the worker did with one report.
public enum WorkerStep: Equatable, Sendable {
  /// Its `resolved` is stored; the rest is the journal's alone.
  case symbolicated(ReportID, SymbolicatedReport)
  case unresolved(ReportID, Unresolved)
  /// A file it needs could not be read: `cause` is the error, for the journal.
  case failed(ReportID, FailedRead, cause: String)
  /// The report was deleted with its project while it was read: nothing is written.
  case deleted(ReportID)
}

/// A file of a report's that could not be read.
struct FileUnread: Error {
  var file: ReportFile
  var cause: String
}

extension Service {
  /// Reads the oldest report due, names its frames with the project's symbol files and stores what it read; nil when
  /// none is due. A body that is gone, or that takes more work than a body of its size needs, leaves the report raw;
  /// another file that cannot be read marks it failed, its body kept, to be read again later; a failure of the
  /// database throws, and the report stays due.
  public func symbolicateNext(now: Timestamp) async throws -> WorkerStep? {
    guard let waiting = try await store.read({ tx in try tx.nextDueReport(now: now) }) else {
      return nil
    }
    // read for each report: a declaration is made by another process while serve runs
    let symbolless = try await store.read { tx in
      try tx.symbollessBinaries(project: waiting.projectID).map(\.name)
    }
    let appBinaries = AppBinaries(waiting.launch.appBinaries)
    let step: WorkerStep
    do {
      let body = try readFile(.body, waiting.blobKey, blobs.read)
      var budget = WorkBudget(reading: body.count)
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
      step = .symbolicated(
        waiting.id, try symbolicate(sent, files: files, budget: &budget, sharing: sharing))
    } catch let unresolved as Unresolved {
      step = .unresolved(waiting.id, unresolved)
    } catch let unread as FileUnread {
      if unread.file == .body, !blobs.exists(BlobKey(rawValue: waiting.blobKey)) {
        step = .unresolved(waiting.id, .bodyMissing)
      } else {
        step = .failed(
          waiting.id, FailedRead(file: unread.file, earlierAttempts: waiting.attempts, now: now),
          cause: unread.cause)
      }
    }
    let read = step
    let (written, bodyGone) = try await store.write { tx -> (WorkerStep, Bool) in
      guard try tx.read.hasReport(waiting.id) else { return (.deleted(waiting.id), false) }
      return (
        read,
        try record(read, of: waiting, appBinaries: appBinaries, symbolless: symbolless, tx: tx)
      )
    }
    if bodyGone {
      // the body's day goes with the sweep, so a file left here costs nothing and stops no later report
      try? blobs.delete(BlobKey(rawValue: waiting.blobKey))
    }
    return written
  }

  /// Stores what was read of the report, answering whether its body goes.
  private func record(
    _ step: WorkerStep, of waiting: WaitingReport, appBinaries: AppBinaries, symbolless: [String],
    tx: WriteTx
  ) throws -> Bool {
    switch step {
    case .symbolicated(let id, let read):
      try tx.setSymbolication(.done(read.resolved), of: id)
      return try settle(
        waiting, read.resolved, appBinaries: appBinaries, symbolless: symbolless, tx: tx)
    case .unresolved(let id, let reason):
      try tx.setSymbolication(.raw(reason), of: id)
      try tx.dropBodyAndContext(of: id)
      return true
    case .failed(let id, let failed, _):
      try tx.setSymbolication(.failed(failed), of: id)
      return false
    case .deleted:
      return false
    }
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

  /// Answers whether the report's body goes.
  private func settle(
    _ report: WaitingReport, _ resolved: Resolved, appBinaries: AppBinaries, symbolless: [String],
    tx: WriteTx
  ) throws -> Bool {
    guard report.counts else {
      try tx.dropBodyAndContext(of: report.id)
      return true
    }
    let ids = appDebugIDs(of: resolved, appBinaries: appBinaries, symbolless: symbolless)
    if !ids.isEmpty {
      try tx.addDebugIDs(ids, to: report.releaseID)
    }
    // an install outside the sample counted no session, so its crash ends none: crash_rate reads the sampled alone
    if resolved.outcome.crashesItsSession, let rate = report.launch.sampledAt {
      try tx.countCrashedSession(report, weight: Estimated(sampledAt: rate))
    }
    let keeps: Bool
    switch grouped(resolved, appBinaries: appBinaries, symbolless: symbolless) {
    case .noError:
      keeps = false
    case .unsymbolicated(let missing):
      keeps = keepsBody(
        reportsInRelease: try tx.countUnsymbolicated(
          report, missing: missing, enough: keepFirstPerRelease + 1),
        keptThisHour: try tx.read.keptUnsymbolicatedBodies(
          of: report.releaseID, inHourOf: report.receivedAt, besides: report.id,
          enough: keepPerHour))
    case .group(let key):
      let group = try tx.group(
        service: report.serviceID, fingerprint: key.fingerprint, title: key.title,
        outcome: key.outcome, release: report.releaseID)
      let reportsInRelease = try tx.countError(report, in: group)
      keeps = keepsBody(
        reportsInRelease: reportsInRelease,
        keptThisHour: try tx.read.keptBodies(
          of: group, inHourOf: report.receivedAt, besides: report.id, enough: keepPerHour))
    }
    if !keeps {
      try tx.dropBodyAndContext(of: report.id)
    }
    return !keeps
  }
}
